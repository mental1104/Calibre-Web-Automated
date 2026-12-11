import Foundation
import Combine
import Security
import LibraryConnection

/// 使用本机钥匙串保存成功登录的凭据；表单密码在提交后清除。
private struct SavedLogin: Codable {
    let address: String
    let username: String
    let password: String
}

/// 凭据不参与 iCloud 同步或设备迁移，仅在本机解锁后可读。
private struct LoginKeychain {
    let service: String
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "saved-login"]
    }
    func load() -> SavedLogin? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(SavedLogin.self, from: data)
    }
    func save(_ login: SavedLogin) throws {
        let data = try JSONEncoder().encode(login)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

/// 在主线程管理登录、自动重连和用户主动退出。
@MainActor
final class LoginModel: ObservableObject {
    @Published var address = ""
    @Published var username = ""
    @Published var password = ""
    @Published private(set) var isSigningIn = false
    @Published private(set) var account: LibraryAccount?
    @Published private(set) var errorMessage: String?
    @Published private(set) var client: LibraryClient?

    @Published var credentialWarning: String?
    @Published private(set) var savedLoginAvailable = false
    private var didRestore = false
    private var didStart = false
    private let keychain: LoginKeychain
    private let remembersLogin: Bool
    private var connectionAddress:String?

    init() {
        #if DEBUG
        let fixture = ProcessInfo.processInfo.arguments.contains("--ui-library-fixture")
        remembersLogin = !fixture || ProcessInfo.processInfo.arguments.contains("--ui-remember-login")
        keychain = LoginKeychain(service: fixture ? "com.mental1104.LibraryPad.login.ui-tests" : "com.mental1104.LibraryPad.login")
        if fixture && ProcessInfo.processInfo.arguments.contains("--ui-reset-saved-login") { try? keychain.clear() }
        #else
        remembersLogin = true
        keychain = LoginKeychain(service: "com.mental1104.LibraryPad.login")
        #endif
        if remembersLogin, let saved = keychain.load() {
            address = saved.address
            username = saved.username
            savedLoginAvailable = true
        }
    }

    var isDeviceCheck: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--ui-device-check") || ProcessInfo.processInfo.arguments.contains("--ui-annotation-service-check")
        #else
        return false
        #endif
    }

    /// 正常启动恢复登录；Debug 真机检查使用独立钥匙串和固定虚构账号。
    func start() async {
        guard !didStart else { return }; didStart = true
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-localization-preview") {
            Task { await LocalizationDeviceCheck.run() }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-device-check") {
            await Task { await runDeviceCheck() }.value
            return
        }
        #endif
        await restoreAndSignIn()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--live-index-check"),let account {Task {await OfflineIndexDeviceCheck.verifyCurrent(account)}}
        if ProcessInfo.processInfo.arguments.contains("--ui-annotation-service-check") { await verifyAnnotationService() }
        if ProcessInfo.processInfo.arguments.contains("--live-epub-curl-check"), let client, let account {
            Task { await EPUBPageCurlDeviceCheck.run(client:client,account:account) }
        }
        if ProcessInfo.processInfo.arguments.contains("--live-epub-check"), let client, let account {
            Task { await EPUBReadingDeviceCheck.run(client:client,account:account) }
        }
        if ProcessInfo.processInfo.arguments.contains("--live-web-annotation-check"), let client, let account {
            Task { await CloudConversionDeviceCheck.run(client: client, account: account) }
        }
        if ProcessInfo.processInfo.arguments.contains("--live-conversion-check"), let client {
            Task { await verifyConversion(client) }
        }
        if ProcessInfo.processInfo.arguments.contains("--live-annotation-experience"), let client, let account {
            Task { await LiveAnnotationExperience.run(client: client, account: account) }
        }
        #endif
    }

    #if DEBUG
    /// Opt-in end-to-end check uses this device's saved session and preserves the EPUB.
    private func verifyConversion(_ client: LibraryClient) async {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("conversion-check.json")
        var report: [String: Any] = [:]
        func save() { try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: file) }
        do {
            let cap = try await client.conversionCapability(bookID: 171)
            report["capability"] = cap.sources.contains("EPUB") && cap.targets.contains("PDF") && cap.can_convert
            let request = ConversionRequest(requestID: UUID(uuidString: "3b9060f0-702b-4a7d-a937-94c095fc6370")!, source: "EPUB", target: "PDF")
            let job = try await client.convert(bookID: 171, request: request)
            let replay = try await client.convert(bookID: 171, request: request)
            report["idempotent"] = job.id == replay.id
            report["jobID"] = job.id; save()
            for _ in 0..<180 {
                let queue = try await client.conversionQueue()
                if let current = queue.jobs.first(where: { $0.id == job.id }) {
                    report["status"] = current.status.rawValue; report["progress"] = current.progress; save()
                    if current.status == .failed { throw ConversionError.invalidRequest }
                    if current.status == .completed {
                        let refreshed = try await client.conversionCapability(bookID: 171)
                        report["keptEPUB"] = refreshed.formats.contains("EPUB")
                        report["createdPDF"] = refreshed.formats.contains("PDF")
                        report["prefersPDF"] = refreshed.preferred_format == "PDF"
                        let document = try await client.annotationDocument(bookID: 171)
                        report["pdfPages"] = document.page_count
                        report["pdfVersion"] = document.file_version
                        report["passed"] = document.page_count > 0 && refreshed.preferred_format == "PDF" && refreshed.formats.contains("EPUB")
                        save(); return
                    }
                }
                try await Task.sleep(for: .seconds(2))
            }
            report["error"] = "timeout"
        } catch { report["error"] = error.localizedDescription }
        save()
    }

    /// Read-only live-service verification; emits booleans only, never account or book content.
    private func verifyAnnotationService() async {
        var checks = ["service.signedIn": account != nil]
        if let client {
            do {
                let page = try await client.books(query: "", limit: 10)
                var found = false
                for book in page.rows {
                    guard let metadata = try? await client.annotationDocument(bookID: book.id), metadata.page_count > 0 else { continue }
                    checks["service.fileIdentity"] = metadata.book_uuid.lowercased() == book.uuid.lowercased() && metadata.file_version.count == 64
                    let index = try await client.annotationIndex(bookID: book.id, version: metadata.file_version)
                    checks["service.pageIndex"] = index.pages.allSatisfy { $0.page >= 0 && $0.page < metadata.page_count }
                    let envelope = try await client.annotationPage(bookID: book.id, version: metadata.file_version, page: 0)
                    checks["service.pageContract"] = envelope.schema_version == 1 && envelope.file_version == metadata.file_version && envelope.geometry == metadata.pages[0]
                    // A deliberately impossible file digest must fail before touching any annotation row.
                    let geometry = metadata.pages[0]
                    let blank = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(geometry.width) \(geometry.height)\"></svg>"
                    let rejected = PDFAnnotationUpload(baseRevision: 0, mutationID: UUID().uuidString, geometry: geometry, drawing: Data(), svg: blank)
                    do {
                        _ = try await client.saveAnnotation(bookID: book.id, version: String(repeating: "0", count: 64), page: 0, upload: rejected)
                        checks["service.CSRFAndVersionGuard"] = false
                    } catch PDFAnnotationError.differentPDF { checks["service.CSRFAndVersionGuard"] = true }
                    let unchanged = try await client.annotationIndex(bookID: book.id, version: metadata.file_version)
                    checks["service.noAnnotationChanges"] = index.pages.map { "\($0.page):\($0.revision)" }.sorted() == unchanged.pages.map { "\($0.page):\($0.revision)" }.sorted()
                    found = true; break
                }
                checks["service.pdfAccessible"] = found
            } catch { checks["service.requestsCompleted"] = false }
        }
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("annotation-service-check.json")
        if let data = try? JSONEncoder().encode(checks) { try? data.write(to: file, options: .atomic) }
    }

    /// 不记录任何凭据或响应正文；跨真实进程重启验证保存、恢复、断网保留和清除。
    private func runDeviceCheck() async {
        if ProcessInfo.processInfo.arguments.contains("--ui-pagination-check") {await PaginationDeviceCheck.run();return}
        if ProcessInfo.processInfo.arguments.contains("--ui-real-handwriting-export-check") {await RealHandwritingExportCheck.run();return}
        if ProcessInfo.processInfo.arguments.contains("--ui-local-index-check") {await OfflineIndexDeviceCheck.run();return}
        if ProcessInfo.processInfo.arguments.contains("--ui-handwriting-latency-check") {await HandwritingLatencyDeviceCheck.run();return}
        if ProcessInfo.processInfo.arguments.contains("--ui-annotation-autosync-check") {
            await AnnotationAutosyncDeviceCheck.run();return
        }
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--ui-library-fixture"), args.contains("--ui-remember-login") else { return }
        var checks: [String: Bool] = [:]
        if args.contains("--ui-reading-progress-check") {
            let names=(0..<3).map { _ in "reading-device-"+UUID().uuidString }
            let defaults=names.map { UserDefaults(suiteName:$0)! }
            defer { for (name,settings) in zip(names,defaults) { settings.removePersistentDomain(forName:name) } }
            do {
                let client=try LibraryClient(address:"https://library.example",testProtocol:LibraryUITestProtocol.self)
                _=try await client.signIn(username:"reader",password:"fixture-password")
                let book=LibraryBook(id:1,uuid:"11111111-1111-4111-8111-111111111111",title:"Orbit Atlas",authors:"Ada",series:nil,series_index:nil)
                let context=PDFAnnotationContext(book:book,server:URL(string:"https://library.example")!,username:"reading-fixture",client:client)
                let version=String(repeating:"a",count:64)
                let a=ReadingProgressSync(context:context,format:"PDF",version:version,store:ReadingLocalStore(defaults:defaults[0]))
                let b=ReadingProgressSync(context:context,format:"PDF",version:version,store:ReadingLocalStore(defaults:defaults[1]))
                let page1=ReadingLocator(page:1,pageCount:10,x:0.5,y:0.8),page2=ReadingLocator(page:2,pageCount:10,x:0.5,y:0.8),page0=ReadingLocator(page:0,pageCount:10,x:0.5,y:1)
                _=await a.start(fallback:nil);a.record(page1,progress:0.2);await a.flush()
                checks["reading.saved"] = a.message == nil
                checks["reading.secondDeviceResumes"] = await b.start(fallback:nil) == page1
                b.record(page2,progress:0.3);await b.flush()
                a.record(page0,progress:0.1);await a.flush()
                checks["reading.staleDeviceProtected"] = a.conflict?.locator == page2
                a.useCloud();checks["reading.useCloud"] = a.locator == page2 && a.conflict == nil
                let localContext=PDFAnnotationContext(book:book,server:context.server,username:context.username,client:nil)
                let offline=ReadingProgressSync(context:localContext,format:"PDF",version:version,store:ReadingLocalStore(defaults:defaults[2]))
                _=await offline.start(fallback:page0);offline.record(page1,progress:0.2);offline.finish()
                let reconnected=ReadingProgressSync(context:context,format:"PDF",version:version,store:ReadingLocalStore(defaults:defaults[2]))
                _=await reconnected.start(fallback:nil)
                checks["reading.offlineDraftSurvives"] = reconnected.locator == page1 && reconnected.conflict != nil
                await reconnected.keepHere();checks["reading.explicitOfflineResolution"] = reconnected.conflict == nil && reconnected.message == nil
                let epub=ReadingProgressSync(context:context,format:"EPUB",version:version,store:ReadingLocalStore(defaults:defaults[2]))
                _=await epub.start(fallback:nil);epub.record(.init(cfi:"epubcfi(/6/2!/4/2:1)"),progress:0.65);await epub.flush()
                let summary=try await client.readingSummary(bookID:1)
                checks["reading.recentFormat"] = summary.latest?.format == "EPUB" && summary.formats.count == 2
                for sync in [a,b,offline,reconnected,epub] { sync.finish() }
            } catch { checks["reading.failed"] = false }
        } else if args.contains("--ui-favorite-check") {
            do {
                let client = try LibraryClient(address: "https://library.example", testProtocol: LibraryUITestProtocol.self)
                let account = try await client.signIn(username: "reader", password: "fixture-password")
                let library = LibraryModel(client: client, account: account, offline: OfflineLibraryModel(), onExpired: {})
                await library.load()
                if let book = library.books.first {
                    await library.loadFavorite(book)
                    checks["favorites.initial"] = library.favorites[book.id] == false
                    await library.toggleFavorite(book)
                    checks["favorites.saved"] = library.favorites[book.id] == true && library.favoriteError[book.id] == nil
                    library.selectFavorites()
                    await library.load()
                    checks["favorites.catalog"] = library.showingFavorites && library.books.first?.id == book.id && library.total == 1
                    library.search = "unmatched-query"
                    await library.load()
                    checks["favorites.search"] = library.books.isEmpty && library.total == 0
                    library.search = ""
                    await library.load()
                    await library.toggleFavorite(book)
                    checks["favorites.removed"] = library.favorites[book.id] == false && library.books.isEmpty && library.total == 0
                    library.selectShelf(nil)
                    await library.load()
                    checks["favorites.returnToLibrary"] = !library.showingFavorites && library.books.count == 2
                }
            } catch { checks["favorites.failed"] = false }
        } else if args.contains("--ui-navigation-check") {
            checks = await PDFNavigationDeviceCheck.run()
            if args.contains("--ui-reading-check") { checks.merge(await PDFReadingDeviceCheck.run()) { _,new in new } }
            if args.contains("--ui-annotation-check") { checks.merge(await HandwritingDeviceCheck.run()) { _,new in new } }
            if args.contains("--ui-pdf-reader-check") { checks.merge(await PDFReaderDeviceCheck.run()) { _,new in new } }
        } else if args.contains("--ui-reading-check") {
            checks = await PDFReadingDeviceCheck.run()
            if args.contains("--ui-annotation-check") { checks.merge(await HandwritingDeviceCheck.run()) { _, new in new } }
            if args.contains("--ui-pdf-reader-check") { checks.merge(await PDFReaderDeviceCheck.run()) { _, new in new } }
        } else if args.contains("--ui-annotation-check") {
            checks = await HandwritingDeviceCheck.run()
        } else if args.contains("--ui-pdf-reader-check") {
            checks = await PDFReaderDeviceCheck.run()
        } else if args.contains("--ui-check-seed") {
            address = "https://library.example"; username = "reader"; password = "fixture-password"
            await signIn()
            checks["seed.signedIn"] = account != nil
            checks["seed.saved"] = keychain.load()?.password == "fixture-password"
            checks["seed.formPasswordCleared"] = password.isEmpty
        } else if args.contains("--ui-check-clear") {
            disconnect()
            checks["clear.deleted"] = keychain.load() == nil
            checks["clear.disconnected"] = account == nil && client == nil
        } else if args.contains("--ui-check-empty") {
            await restoreAndSignIn()
            checks["empty.noAutoLogin"] = account == nil && keychain.load() == nil
        } else {
            await restoreAndSignIn()
            if args.contains("--ui-offline-only") {
                checks["network.retained"] = keychain.load() != nil
                checks["network.retryAvailable"] = savedLoginAvailable && !isSigningIn && errorMessage != nil
            } else {
                checks["restore.autoLogin"] = account != nil
                if let account, let client {
                    let library = LibraryModel(client: client, account: account, offline: OfflineLibraryModel(), onExpired: {})
                    await library.loadShelves()
                    checks["shelves.catalog"] = library.shelves.count == 1 && library.smartLists.count == 1 && library.shelfError == nil
                    library.selectShelf(library.smartLists.first)
                    await library.load()
                    checks["shelves.smartBooks"] = library.books.first?.title == "Orbit Atlas" && library.errorMessage == nil
                    if let book = library.books.first {
                        let detail = try? await library.detail(for: book)
                        checks["shelves.detail"] = detail?.formats.count == 2
                    }
                    library.selectShelf(library.shelves.first)
                    await library.load()
                    checks["shelves.regularBooks"] = library.books.count == 1 && library.errorMessage == nil
                }
            }
        }
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("library-device-check.json")
        if let data = try? JSONEncoder().encode(checks) { try? data.write(to: file, options: .atomic) }
    }
    #endif

    /// 启动时只尝试一次；网络失败保留凭据，用户可稍后重试。
    func restoreAndSignIn() async {
        guard !didRestore else { return }
        didRestore = true
        guard remembersLogin, let saved = keychain.load() else { return }
        address = saved.address
        username = saved.username
        password = saved.password
        if let url=URL(string:saved.address),
           let index=try? LocalLibraryStore(file:LocalLibraryStore.location(server:url,username:saved.username)),
           let state=try? await index.state(),let connection=try? makeConnection(saved.address) {
            client=connection;connectionAddress=saved.address
            account=LibraryAccount(server:url,username:saved.username,bookCount:state.count)
        }
        await signIn()
    }

    private func makeConnection(_ address:String) throws -> LibraryClient {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-library-fixture") {return try LibraryClient(address:address,testProtocol:LibraryUITestProtocol.self)}
        #endif
        return try LibraryClient(address:address)
    }

    /// 网络恢复后无需重输密码；明确选择已保存账号再重新连接。
    func retrySavedSignIn() async {
        guard !isSigningIn, let saved = keychain.load() else { return }
        address = saved.address; username = saved.username; password = saved.password
        await signIn()
    }

    /// 返回是否具备最基本的提交条件；完整地址校验交给适配层。
    var canSignIn: Bool {
        !isSigningIn && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    /// 发起登录，阻止重复提交，并将认证或网络错误转换为界面状态。
    func signIn() async {
        guard canSignIn else { return }
        isSigningIn = true
        errorMessage = nil
        let submittedPassword = password
        defer { isSigningIn = false; password = "" }
        do {
            let connection: LibraryClient
            if let existing=client,connectionAddress==address {connection=existing}
            else {
                connection=try makeConnection(address)
            }
            let result = try await connection.signIn(username: username, password: password)
            try Task.checkCancellation()
            if remembersLogin {
                do {
                    try keychain.save(SavedLogin(address: result.server.absoluteString, username: result.username, password: submittedPassword))
                    savedLoginAvailable = true
                }
                catch { credentialWarning = L10n.text("Signed in, but login information could not be saved. Please sign in again next time.") }
            }
            client = connection
            account = result
            connectionAddress=result.server.absoluteString
            NotificationCenter.default.post(name:.libraryConnectionReady,object:nil)
        } catch is CancellationError {
            // 关闭或取消页面时不将取消显示为账号错误。
        } catch {
            if remembersLogin, (error as? LoginError) == .rejected {
                do { try keychain.clear(); savedLoginAvailable = false }
                catch { credentialWarning = L10n.text("Saved login information could not be removed.") }
                clearSession()
            }
            errorMessage = (error as? LoginError)?.errorDescription ?? L10n.text("Could not connect. Check the server address and your network.")
        }
    }

    /// 主动断开时删除已保存凭据，避免下次启动自动重新登录。
    func disconnect() {
        if remembersLogin {
            do { try keychain.clear(); savedLoginAvailable = false }
            catch { credentialWarning = L10n.text("Saved login information could not be removed. Please try disconnecting again.") }
        }
        clearSession()
    }

    private func clearSession() {
        client?.disconnect()
        client = nil
        connectionAddress=nil
        account = nil
        password = ""
        errorMessage = nil
    }

    /// 清理失效会话并在登录页说明返回原因；不将权限不足误判为过期。
    func sessionExpired() {
        clearSession()
        errorMessage = LibraryReadError.sessionExpired.errorDescription
    }
}
