import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LibraryConnection

/// 用可控 HTTP 响应验证完整登录顺序，覆盖错误凭据、代理登录页和异常接口响应。
final class LibraryClientTests: XCTestCase {
    /// 每个场景结束后释放处理器，避免不同测试共享凭据或断言。
    override func tearDown() {
        StubProtocol.handler = nil
        super.tearDown()
    }

    /// 创建不访问网络的客户端；address 可用于验证反向代理子路径。
    /// - Returns: 使用独立临时配置和 StubProtocol 的客户端。
    private func client(_ address: String = "https://library.example/books/") throws -> LibraryClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return try LibraryClient(address: address, configuration: config)
    }

    /// 空书库也应登录成功；检查子路径、CSRF 属性顺序及密码中保留字符的编码。
    func testSignInVerifiesProtectedLibraryAndEncodesForm() async throws {
        var paths: [String] = []
        StubProtocol.handler = { request in
            paths.append(request.url!.path)
            if request.httpMethod == "POST" {
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                XCTAssertTrue(body.contains("password=%20p%2B%26%3D%E4%B9%A6%20"))
                XCTAssertTrue(body.contains("csrf_token=fixture-token"))
                XCTAssertFalse(body.contains("remember_me"))
                return .init(url: URL(string: "https://library.example/books/")!, body: "", type: "text/html")
            }
            if request.url!.path.hasSuffix("listbooks") {
                XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "1")
                return .init(url: request.url!, body: "{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}")
            }
            return .init(url: request.url!, body: "<input value='fixture-token' type='hidden' name='csrf_token'>", type: "text/html")
        }
        let account = try await client().signIn(username: " reader ", password: " p+&=书 ")
        XCTAssertEqual(account.username, "reader")
        XCTAssertEqual(account.bookCount, 0)
        XCTAssertEqual(paths, ["/books/login", "/books/login", "/books/ajax/listbooks"])
    }

    /// 错误密码通常返回 200 登录页，不能因此进入已连接状态。
    func testLoginHTMLWithStatus200IsRejected() async throws {
        StubProtocol.handler = { request in
            .init(url: request.url!, body: "<input name=\"csrf_token\" value=\"fixture-token\">", type: "text/html")
        }
        await assertFailure(.rejected)
    }

    /// 缺少 CSRF 时不得提交密码，适用于 SSO 门户及上游表单改变。
    func testMissingCSRFNeverPostsCredentials() async throws {
        StubProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return .init(url: request.url!, body: "<html>Sign in through SSO</html>", type: "text/html")
        }
        await assertFailure(.unsupportedLogin)
    }

    /// 书库探测返回登录 HTML，即使状态码为 200 也必须拒绝。
    func testProtectedProbeRejectsHTML() async throws {
        installSuccessfulForm(probe: "<html>Login</html>", type: "text/html")
        await assertFailure(.invalidResponse)
    }

    /// JSON 必须符合受保护书库接口结构，不能把代理 JSON 或其他服务当作书库。
    func testProtectedProbeRejectsUnrelatedJSON() async throws {
        installSuccessfulForm(probe: "{\"ok\":true}")
        await assertFailure(.invalidResponse)
    }

    /// 401 应提示认证失败，而不是网络故障。
    func testUnauthorizedIsRejected() async throws {
        StubProtocol.handler = { .init(url: $0.url!, status: 401, body: "") }
        await assertFailure(.rejected)
    }

    /// 限流不自动重试，避免耗尽服务端账号登录额度。
    func testRateLimitIsReported() async throws {
        StubProtocol.handler = { .init(url: $0.url!, status: 429, body: "") }
        await assertFailure(.rateLimited)
    }

    /// 服务端错误与错误密码必须区分。
    func testServerFailureIsReported() async throws {
        StubProtocol.handler = { .init(url: $0.url!, status: 503, body: "") }
        await assertFailure(.serverFailure)
    }

    /// 拒绝明文地址、内嵌凭据及包含查询或片段的地址，且不发送请求。
    func testInvalidAddressesAreRejectedBeforeNetworkAccess() {
        for address in ["http://library.example", "https://reader:secret@library.example", "https://library.example/?x=1", "https://library.example/#login", ""] {
            XCTAssertThrowsError(try client(address)) { error in
                XCTAssertEqual(error as? LoginError, .invalidServer)
            }
        }
    }

    /// 空密码和 Guest 不得被当作账号登录。
    func testMissingCredentialsAndGuestAreRejectedLocally() async throws {
        let connection = try client()
        for (username, password) in [("", "password"), ("reader", ""), ("Guest", "password")] {
            do {
                _ = try await connection.signIn(username: username, password: password)
                XCTFail("Expected credentials to be rejected")
            } catch { XCTAssertEqual(error as? LoginError, .missingCredentials) }
        }
    }

    /// HTTPS 同 origin 跳转可跟随；换域名、端口或降级协议时必须拒绝。
    func testRedirectPolicyProtectsCredentials() {
        let policy = LoginRedirectPolicy(server: URL(string: "https://library.example/books")!)
        XCTAssertTrue(policy.allows(URL(string: "https://library.example:443/books/")!))
        XCTAssertFalse(policy.allows(URL(string: "http://library.example/books")!))
        XCTAssertFalse(policy.allows(URL(string: "https://other.example/login")!))
        XCTAssertFalse(policy.allows(URL(string: "https://library.example:8443/login")!))
    }

    /// 分页与搜索按现有列表协议发送，作者必须保留服务端字符串而非假设为数组。
    func testLibraryPagePreservesQueryAndFlattenedMetadata() async throws {
        StubProtocol.handler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first(where: { $0.name == "search" })?.value, "Ada & 星")
            XCTAssertEqual(query.first(where: { $0.name == "offset" })?.value, "30")
            return .init(url: request.url!, body: "{\"total\":31,\"totalNotFiltered\":80,\"rows\":[{\"id\":1,\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"title\":\"Orbit\",\"authors\":\"Ada & Lin\",\"series\":\"Space\",\"series_index\":\"2.0\"}]}")
        }
        let page = try await client().books(query: "Ada & 星", offset: 30)
        XCTAssertEqual(page.total, 31)
        XCTAssertEqual(page.rows.first?.authors, "Ada & Lin")
        XCTAssertEqual(page.rows.first?.series, "Space")
    }

    /// 真实列表编码器保留数值类型；同时兼容旧缓存中的字符串和空值。
    func testLibraryPageAcceptsNumericSeriesIndex() async throws {
        for (value, expected) in [("1.0", "1"), ("2.5", "2.5"), ("\"2.0\"", "2.0"), ("null", nil)] {
            StubProtocol.handler = { request in
                .init(url: request.url!, body: "{\"total\":1,\"totalNotFiltered\":1,\"rows\":[{\"id\":336,\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"title\":\"Book\",\"authors\":\"Author\",\"series\":\"\",\"series_index\":\(value)}]}")
            }
            let page = try await client().books(query: "")
            XCTAssertEqual(page.rows.first?.series_index, expected)
        }
    }

    /// 详情必须使用独立 Basic 认证，且大小来自 Companion 的格式元数据。
    func testDetailUsesCompanionAuthenticationAndActualSizes() async throws {
        let connection = try client()
        installSuccessfulForm(probe: "{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}")
        _ = try await connection.signIn(username: "reader", password: "fixture-password")
        let book = LibraryBook(id: 1, uuid: "11111111-1111-4111-8111-111111111111", title: "Orbit", authors: "Ada", series: "Space", series_index: "1")
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/books/ajax/book/\(book.uuid)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("reader:fixture-password".utf8).base64EncodedString())
            return .init(url: request.url!, body: "{\"application_id\":1,\"uuid\":\"\(book.uuid)\",\"comments\":\"<p>Stars &amp; sky.</p>\",\"formats\":[\"EPUB\",\"PDF\"],\"format_metadata\":{\"EPUB\":{\"size\":2048},\"PDF\":{\"size\":4096}}}")
        }
        let detail = try await connection.detail(for: book)
        XCTAssertEqual(detail.formats.map(\.bytes), [2048, 4096])
        XCTAssertEqual(detail.description, "Stars & sky.")
        XCTAssertEqual(detail.book.series, "Space")
        connection.disconnect()
        do {
            _ = try await connection.detail(for: book)
            XCTFail("Disconnected credentials must not be reused")
        } catch { XCTAssertEqual(error as? LibraryReadError, .sessionExpired) }
    }

    /// 会话过期和权限不足必须区分，避免权限错误导致用户被强制退出。
    func testLibraryReadDistinguishesExpiredAndForbidden() async throws {
        for (status, expected) in [(401, LibraryReadError.sessionExpired), (403, .forbidden), (429, .rateLimited)] {
            StubProtocol.handler = { .init(url: $0.url!, status: status, body: "{}") }
            do {
                _ = try await client().books(query: "")
                XCTFail("Expected protected request to fail")
            } catch { XCTAssertEqual(error as? LibraryReadError, expected) }
        }
    }

    /// 登录页的 HTML 不得作为书库封面展示。
    func testCoverRejectsHTMLAndDetectsLoginRedirect() async throws {
        StubProtocol.handler = { .init(url: $0.url!, body: "<html>Login</html>", type: "text/html") }
        do {
            _ = try await client().cover(bookID: 1)
            XCTFail("Expected HTML image to fail")
        } catch { XCTAssertEqual(error as? LibraryReadError, .invalidResponse) }
        StubProtocol.handler = { _ in .init(url: URL(string: "https://library.example/books/login")!, body: "Login", type: "text/html") }
        do {
            _ = try await client().books(query: "")
            XCTFail("Expected login redirect to fail")
        } catch { XCTAssertEqual(error as? LibraryReadError, .sessionExpired) }
    }

    /// 简介必须保持可读文本，但不能留下脚本或执行 HTML。
    func testDescriptionExtractsTextWithoutScripts() {
        let text = BookDescription.plainText("<style>bad</style><script>alert(1)</script><p>Stars &amp; &#x661F;</p><p>Next</p>")
        XCTAssertEqual(text, "Stars & 星\nNext")
    }

    /// 安装成功的表单阶段，让单个场景专注于最终探测响应。
    /// - Parameters:
    ///   - probe: 书库探测返回的正文。
    ///   - type: 探测响应的 Content-Type，默认 JSON。
    func testAnnotationSaveUsesSessionCSRFAndExpectedRevision() async throws {
        let connection = try await authenticatedClient()
        let geometry = PDFPageGeometry(width: 500, height: 700, crop_box: [30,40,530,740], rotation: 90)
        StubProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-CSRFToken"), "fixture-token")
            XCTAssertEqual(request.url!.path, "/books/api/annotations/v1/books/1/pdf/version/pages/0")
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual(body["base_revision"] as? Int, 4)
            XCTAssertEqual(body["drawing"] as? String, Data("drawing".utf8).base64EncodedString())
            return .init(url: request.url!, body: "{\"schema_version\":1,\"revision\":5,\"file_version\":\"version\",\"page\":0,\"geometry\":{\"width\":500,\"height\":700,\"crop_box\":[30,40,530,740],\"rotation\":90,\"coordinate_system\":\"crop-top-left-unrotated-v1\"},\"drawing\":\"\(Data("drawing".utf8).base64EncodedString())\",\"svg\":\"svg\"}")
        }
        let upload = PDFAnnotationUpload(baseRevision: 4, mutationID: UUID().uuidString, geometry: geometry, drawing: Data("drawing".utf8), svg: "svg")
        let saved = try await connection.saveAnnotation(bookID: 1, version: "version", page: 0, upload: upload)
        XCTAssertEqual(saved.revision, 5)
    }

    func testNegotiatedGzipRetryKeepsOriginalMutationAndJSON() async throws {
        let connection=try await authenticatedClient()
        let geometry=PDFPageGeometry(width:500,height:700,crop_box:[30,40,530,740],rotation:90)
        let svg=String(repeating:"M0 0h1v1Z ",count:10_000)
        let upload=PDFAnnotationUpload(baseRevision:4,mutationID:UUID().uuidString,geometry:geometry,drawing:Data("archive".utf8),svg:svg)
        var uploads:[Data]=[]
        StubProtocol.handler = { request in
            if request.httpMethod != "PUT" {
                return .init(url:request.url!,body:#"{"book_uuid":"book","file_version":"version","page_count":0,"pages":[],"request_encodings":["gzip"],"csrf_token":"fresh-token"}"#)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField:"Content-Encoding"),"gzip")
            let decoded=try! AnnotationCompression.gunzip(request.httpBody!)
            uploads.append(decoded)
            let value=try! JSONSerialization.jsonObject(with:decoded) as! [String:Any]
            XCTAssertEqual(value["mutation_id"] as? String,upload.mutation_id)
            XCTAssertEqual(value["svg"] as? String,svg)
            if uploads.count == 1 {return .init(url:request.url!,status:400,body:"{}")}
            let result:[String:Any] = ["schema_version":1,"revision":5,"file_version":"version","page":0,
                "geometry":["width":500,"height":700,"crop_box":[30,40,530,740],"rotation":90,"coordinate_system":"crop-top-left-unrotated-v1"],
                "drawing":upload.drawing.base64EncodedString(),"svg":svg]
            return .init(url:request.url!,body:String(data:try! JSONSerialization.data(withJSONObject:result),encoding:.utf8)!)
        }
        _=try await connection.annotationDocument(bookID:1)
        _=try await connection.saveAnnotation(bookID:1,version:"version",page:0,upload:upload)
        XCTAssertEqual(uploads.count,2)
        XCTAssertEqual(uploads.first,uploads.last)
    }

    func testAnnotationConflictAndFileReplacementAreDistinct() async throws {
        let connection = try await authenticatedClient()
        for error in ["revision_conflict", "pdf_version_changed"] {
            StubProtocol.handler = { request in
                .init(url: request.url!, status: 409, body: "{\"error\":\"\(error)\",\"revision\":7}")
            }
            do { _ = try await connection.annotationPage(bookID: 1, version: "old", page: 0); XCTFail("Expected error") }
            catch PDFAnnotationError.conflict(let revision) { XCTAssertEqual(error, "revision_conflict"); XCTAssertEqual(revision, 7) }
            catch PDFAnnotationError.differentPDF { XCTAssertEqual(error, "pdf_version_changed") }
        }
    }

    private func authenticatedClient() async throws -> LibraryClient {
        let connection = try client()
        installSuccessfulForm(probe: "{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}")
        _ = try await connection.signIn(username: "reader", password: "fixture-password")
        return connection
    }

    private func atom(_ body: String) -> String {
        "<?xml version='1.0'?><feed xmlns='http://www.w3.org/2005/Atom'>\(body)</feed>"
    }

    /// 曲谱域索引必须携带域和原有认证，不受反向代理路径前缀影响。
    func testShelfCatalogUsesAuthenticatedOPDSAndProxyPrefix() async throws {
        let connection = try await authenticatedClient()
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/books/opds/magicshelfindex")
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "library" })?.value, "scores")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            return .init(url: request.url!, body: self.atom("<entry><title>✨ Science &amp; Fiction</title><link rel='subsection' href='/books/opds/magicshelf/7'/></entry>"), type: "application/atom+xml")
        }
        let shelves = try await connection.shelves(kind: .magicshelf, category: .scores)
        XCTAssertEqual(shelves.first?.title, "✨ Science & Fiction")
        XCTAssertEqual(shelves.first?.id, "magicshelf-7")
    }

    func testShelfCatalogRejectsCrossOriginLinks() async throws {
        let connection = try await authenticatedClient()
        StubProtocol.handler = { request in
            .init(url: request.url!, body: self.atom("<entry><title>Private</title><link rel='subsection' href='https://evil.example/books/opds/shelf/1'/></entry>"), type: "application/atom+xml")
        }
        do { _ = try await connection.shelves(kind: .shelf); XCTFail("Expected invalid response") }
        catch { XCTAssertEqual(error as? LibraryReadError, .invalidResponse) }
    }

    /// 漫画域的搜索跨分页继续携带域，不会退回默认书库。
    func testShelfSearchScansPastUnmatchedPages() async throws {
        let connection = try await authenticatedClient()
        var offsets: [String] = []
        StubProtocol.handler = { request in
            let offset = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first!.value!
            XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "library" })?.value, "comics")
            offsets.append(offset)
            let first = offset == "0"
            let body = "<entry><title>\(first ? "Other" : "Orbit")</title><id>urn:uuid:11111111-1111-4111-8111-111111111111</id><author><name>Ada</name></author><link rel='http://opds-spec.org/acquisition' href='/books/opds/download/42/pdf/'/></entry>" + (first ? "<link rel='next' href='/books/opds/magicshelf/7?offset=20'/>" : "")
            return .init(url: request.url!, body: self.atom(body), type: "application/atom+xml")
        }
        let page = try await connection.shelfBooks(.init(number: 7, title: "Recent", kind: .magicshelf), query: "Orbit", category: .comics)
        XCTAssertEqual(offsets, ["0", "20"])
        XCTAssertEqual(page.books.first?.id, 42)
        XCTAssertEqual(page.books.first?.title, "Orbit")
        XCTAssertEqual(page.books.first?.authors, "Ada")
        XCTAssertNil(page.nextOffset)
    }

    func testShelfRejectsLoopingPaginationAndHTML() async throws {
        let connection = try await authenticatedClient()
        for reply in [atom("<link rel='next' href='/books/opds/shelf/1?offset=0'/>"), "<html>Login</html>"] {
            StubProtocol.handler = { .init(url: $0.url!, body: reply, type: "application/atom+xml") }
            do { _ = try await connection.shelfBooks(.init(number: 1, title: "Shelf", kind: .shelf)); XCTFail("Expected rejection") }
            catch { XCTAssertEqual(error as? LibraryReadError, .invalidResponse) }
        }
    }

    func testShelfAuthenticationPermissionAndRateLimitErrors() async throws {
        let connection = try await authenticatedClient()
        for (status, expected) in [(401, LibraryReadError.sessionExpired), (403, .forbidden), (429, .rateLimited)] {
            StubProtocol.handler = { .init(url: $0.url!, status: status, body: "", type: "text/html") }
            do { _ = try await connection.shelves(kind: .shelf); XCTFail("Expected failure") }
            catch { XCTAssertEqual(error as? LibraryReadError, expected) }
        }
    }

    func testShelfBookWithoutCoverOrFormatUsesCompanionIdentity() async throws {
        let connection = try await authenticatedClient()
        StubProtocol.handler = { request in
            if request.url!.path.contains("/ajax/book/") {
                return .init(url: request.url!, body: "{\"application_id\":8,\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"formats\":[],\"format_metadata\":{}}")
            }
            return .init(url: request.url!, body: self.atom("<entry><title>Empty book</title><id>urn:uuid:11111111-1111-4111-8111-111111111111</id></entry>"), type: "application/atom+xml")
        }
        let page = try await connection.shelfBooks(.init(number: 1, title: "Shelf", kind: .shelf))
        XCTAssertEqual(page.books.first?.id, 8)
    }

    func testShelfXMLRejectsDocumentTypes() {
        let xml = "<?xml version='1.0'?><!DOCTYPE feed [<!ENTITY text 'expanded'>]><feed xmlns='http://www.w3.org/2005/Atom'/>"
        XCTAssertThrowsError(try ShelfFeed.decode(Data(xml.utf8)))
    }

    func testFavoriteWriteUsesCSRFExplicitStateAndProxyPrefix() async throws {
        let connection = try client()
        installSuccessfulForm(probe: "{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}")
        _ = try await connection.signIn(username: "reader", password: "fixture")
        var writes: [Bool] = []
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/books/api/mobile/v1/books/7/favorite")
            if request.httpMethod == "PUT" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-CSRFToken"), "fixture-token")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://library.example/books/login")
                let payload = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Bool]
                writes.append(payload["favorite"]!)
            }
            return .init(url: request.url!, body: "{\"book_id\":7,\"favorite\":true}")
        }
        let initial = try await connection.favorite(bookID: 7)
        let saved = try await connection.setFavorite(bookID: 7, favorite: true)
        let replayed = try await connection.setFavorite(bookID: 7, favorite: true)
        XCTAssertTrue(initial && saved && replayed)
        XCTAssertEqual(writes, [true, true])
    }

    /// 文档收藏同时携带搜索、分页和资料域，解码结果保持既有契约。
    func testFavoritesPaginationSearchAndBookDecoding() async throws {
        let connection = try client()
        StubProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/books/api/mobile/v1/favorites")
            let args = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(args.first(where: { $0.name == "search" })?.value, "收藏 & 书")
            XCTAssertEqual(args.first(where: { $0.name == "offset" })?.value, "30")
            XCTAssertEqual(args.first(where: { $0.name == "library" })?.value, "documents")
            return .init(url: request.url!, body: "{\"total\":31,\"totalNotFiltered\":32,\"rows\":[{\"id\":7,\"uuid\":\"seven\",\"title\":\"Title\",\"authors\":\"Author\",\"series_index\":1.5}]}")
        }
        let page = try await connection.favoriteBooks(query: "收藏 & 书", offset: 30, category: .documents)
        XCTAssertEqual(page.total, 31)
        XCTAssertEqual(page.rows.first?.series_index, "1.5")
    }

    func testFavoriteRejectsWrongBookHTMLExpiredAndDeniedResponses() async throws {
        let connection = try client()
        for status in [200, 401, 403, 404, 429] {
            StubProtocol.handler = { .init(url: $0.url!, status: status, body: "{\"book_id\":999,\"favorite\":true}") }
            do {
                _ = try await connection.favorite(bookID: 7)
                XCTFail("Must reject mismatched identity or error response")
            } catch {
                let expected: LibraryReadError = status == 401 ? .sessionExpired : status == 403 ? .forbidden : status == 404 ? .missingBook : status == 429 ? .rateLimited : .invalidResponse
                XCTAssertEqual(error as? LibraryReadError, expected)
            }
        }
        StubProtocol.handler = { .init(url: $0.url!, body: "<html>Sign in</html>", type: "text/html") }
        do { _ = try await connection.favoriteBooks(); XCTFail("HTML must be rejected") }
        catch { XCTAssertEqual(error as? LibraryReadError, .invalidResponse) }
    }

    /// 长时间阅读导致令牌过期时，刷新账号元数据并使用完全相同的请求正文重试。
    func testAnnotationCSRFRefreshKeepsMutationAndBody() async throws {
        let connection=try client()
        installSuccessfulForm(probe:"{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}")
        _=try await connection.signIn(username:"reader",password:"fixture")
        let version=String(repeating:"a",count:64)
        var bodies:[Data]=[]
        StubProtocol.handler={ request in
            if request.httpMethod == "PUT" {
                bodies.append(request.httpBody!)
                if bodies.count == 1 { return .init(url:request.url!,status:400,body:"{}") }
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"fresh-annotation-token")
                return .init(url:request.url!,body:"{\"revision\":1,\"file_version\":\"\(version)\",\"items\":[]}")
            }
            XCTAssertEqual(request.url!.path,"/books/api/annotations/v1/books/1/epub")
            return .init(url:request.url!,body:"{\"book_uuid\":\"book\",\"file_version\":\"\(version)\",\"csrf_token\":\"fresh-annotation-token\"}")
        }
        let saved=try await connection.saveEPUBHighlights(bookID:1,version:version,
            upload:EPUBHighlightUpload(baseRevision:0,mutationID:UUID().uuidString,items:[]))
        XCTAssertEqual(saved.revision,1);XCTAssertEqual(bodies.count,2);XCTAssertEqual(bodies[0],bodies[1])
    }

    private func installSuccessfulForm(probe: String, type: String = "application/json") {
        StubProtocol.handler = { request in
            if request.httpMethod == "POST" {
                return .init(url: URL(string: "https://library.example/books/")!, body: "", type: "text/html")
            }
            if request.url!.path.hasSuffix("listbooks") { return .init(url: request.url!, body: probe, type: type) }
            return .init(url: request.url!, body: "<input name=\"csrf_token\" value=\"fixture-token\">", type: "text/html")
        }
    }

    /// 验证一次标准登录稳定返回指定错误；失败信息不输出密码。
    /// - Parameter expected: 本场景预期的协议或认证错误。
    private func assertFailure(_ expected: LoginError) async {
        do {
            _ = try await client().signIn(username: "reader", password: "fixture-password")
            XCTFail("Expected sign-in to fail")
        } catch { XCTAssertEqual(error as? LoginError, expected) }
    }
    func testConversionUsesSessionCSRFAndPreservesRequestIdentity() async throws {
        let client = try client()
        let identifier = UUID()
        let jobID = UUID().uuidString
        var bodies: [Data] = []
        StubProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/login") {
                if request.httpMethod == "POST" { return .init(url: URL(string:"https://library.example/books/")!, body:"", type:"text/html") }
                return .init(url:request.url!,body:"<input name='csrf_token' value='conversion-csrf'>",type:"text/html")
            }
            if path.hasSuffix("listbooks") { return .init(url:request.url!,body:"{\"total\":0,\"totalNotFiltered\":0,\"rows\":[]}") }
            XCTAssertEqual(path,"/books/api/mobile/v1/books/171/conversions")
            XCTAssertEqual(request.httpMethod,"POST")
            XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"conversion-csrf")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Content-Type"),"application/json")
            bodies.append(request.httpBody!)
            let body = "{\"id\":\"\(jobID)\",\"book_id\":171,\"book_uuid\":\"book\",\"title\":\"Title\",\"source\":\"EPUB\",\"target\":\"PDF\",\"status\":\"queued\",\"progress\":0,\"created\":1,\"updated\":1}"
            return .init(url:request.url!,status:202,body:body)
        }
        _ = try await client.signIn(username:"reader",password:"fixture")
        let request = ConversionRequest(requestID:identifier,source:"EPUB",target:"PDF")
        let first = try await client.convert(bookID:171,request:request)
        let replay = try await client.convert(bookID:171,request:request)
        XCTAssertEqual(first.id,replay.id); XCTAssertTrue(first.isActive)
        let firstBody = try JSONSerialization.jsonObject(with:bodies[0]) as! [String:Any]
        let replayBody = try JSONSerialization.jsonObject(with:bodies[1]) as! [String:Any]
        XCTAssertEqual(firstBody["request_id"] as? String,identifier.uuidString)
        XCTAssertEqual(replayBody["request_id"] as? String,identifier.uuidString)
        XCTAssertEqual(firstBody["make_primary"] as? Bool,true)
    }
    /// 验证分类能力由服务端统一提供，归类提交使用刷新后的令牌和明确目标类别。
    func testCategoryCapabilitiesAndConfirmedAssignment() async throws {
        let client=try client()
        var writes=0
        StubProtocol.handler={ request in
            let path=request.url!.path
            if path.hasSuffix("/libraries") {
                return .init(url:request.url!,body:#"{"categories":[{"id":"books","count":1},{"id":"scores","count":2}],"can_edit":true,"can_admin":false,"csrf_token":"category-token"}"#)
            }
            if request.httpMethod == "PUT" {
                writes += 1
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"category-token")
                XCTAssertEqual(try? JSONDecoder().decode([String:String].self,from:request.httpBody!),["category":"scores"])
                return .init(url:request.url!,body:#"{"book_id":1,"category":"scores","can_edit":true}"#)
            }
            return .init(url:request.url!,body:#"{"book_id":1,"category":"books","can_edit":true}"#)
        }
        let capability=try await client.libraryCategories()
        XCTAssertEqual(capability.categories.map(\.id),[.books,.scores])
        let before=try await client.bookCategory(bookID:1)
        XCTAssertEqual(before.category,.books)
        let saved=try await client.bookCategory(bookID:1,category:.scores)
        XCTAssertEqual(saved.category,.scores);XCTAssertEqual(writes,1)
    }

    /// 确认分类分页在服务端执行并保留代理前缀；失效开关不能被视作成功空页。
    func testCategoryPaginationAndDisabledCategory() async throws {
        let client=try client()
        StubProtocol.handler={ request in
            XCTAssertEqual(request.url!.path,"/books/api/mobile/v1/libraries/documents/books")
            let query=URLComponents(url:request.url!,resolvingAgainstBaseURL:false)!.queryItems!
            XCTAssertEqual(query.first(where:{$0.name == "offset"})?.value,"30")
            XCTAssertEqual(query.first(where:{$0.name == "search"})?.value,"notes")
            XCTAssertEqual(query.first(where:{$0.name == "sort"})?.value,"recentread")
            return .init(url:request.url!,body:#"{"total":31,"totalNotFiltered":40,"rows":[{"id":1,"uuid":"11111111-1111-4111-8111-111111111111","title":"Notes","authors":"Author"}]}"#)
        }
        let page=try await client.categoryBooks(.documents,query:"notes",offset:30)
        XCTAssertEqual(page.total,31);XCTAssertEqual(page.rows.count,1)
        StubProtocol.handler={ .init(url:$0.url!,status:404,body:#"{"error":"category_disabled"}"#) }
        do {_=try await client.categoryBooks(.scores);XCTFail("Disabled category accepted")}
        catch LibraryReadError.missingBook {} catch {XCTFail("Unexpected error: \(error)")}
    }

    /// 最近阅读必须通过账号 API 提交 UUID，刷新 CSRF 后返回服务器时间并保留代理路径。
    func testRecentReadingAccessUsesSharedAccountAPI() async throws {
        let connection=try client()
        let book=LibraryBook(id:7,uuid:"11111111-1111-4111-8111-111111111111",title:"Book",authors:"Author",series:nil,series_index:nil)
        var methods:[String]=[]
        StubProtocol.handler={ request in
            XCTAssertEqual(request.url!.path,"/books/api/mobile/v1/books/7/access")
            methods.append(request.httpMethod!)
            if request.httpMethod == "PUT" {
                XCTAssertEqual(request.value(forHTTPHeaderField:"X-CSRFToken"),"access-csrf")
                XCTAssertEqual(try! JSONDecoder().decode([String:String].self,from:request.httpBody!),["book_uuid":book.uuid])
                return .init(url:request.url!,body:#"{"book_uuid":"11111111-1111-4111-8111-111111111111","accessed_at":1234}"#)
            }
            return .init(url:request.url!,body:#"{"book_uuid":"11111111-1111-4111-8111-111111111111","accessed_at":null,"csrf_token":"access-csrf"}"#)
        }
        let timestamp=try await connection.recordBookAccess(book)
        XCTAssertEqual(timestamp,Date(timeIntervalSince1970:1234))
        XCTAssertEqual(methods,["GET","PUT"])
    }

    /// 书籍 ID 被重新分配时禁止误写另一条资料，读取接口发现 UUID 不符即停止。
    func testRecentReadingRejectsReplacedBook() async throws {
        let connection=try client()
        let book=LibraryBook(id:7,uuid:"11111111-1111-4111-8111-111111111111",title:"Book",authors:"Author",series:nil,series_index:nil)
        StubProtocol.handler={ request in
            XCTAssertEqual(request.httpMethod,"GET")
            return .init(url:request.url!,body:#"{"book_uuid":"22222222-2222-4222-8222-222222222222","accessed_at":null,"csrf_token":"access-csrf"}"#)
        }
        do {_=try await connection.recordBookAccess(book);XCTFail("Replaced book accepted")}
        catch LibraryReadError.invalidResponse {}
    }

    func testConversionRejectsInvalidQueueAndWrongBook() async throws {
        let client = try client()
        StubProtocol.handler = { request in
            .init(url:request.url!,body:"{\"jobs\":[],\"queue\":{\"queued\":-1,\"running\":0}}")
        }
        do { _ = try await client.conversionQueue(); XCTFail("Negative queue accepted") }
        catch LibraryReadError.invalidResponse {} catch { XCTFail("\(error)") }
        StubProtocol.handler = { request in
            .init(url:request.url!,body:"{\"book_id\":999,\"formats\":[\"EPUB\"],\"sources\":[\"EPUB\"],\"targets\":[\"PDF\"],\"can_convert\":true}")
        }
        do { _ = try await client.conversionCapability(bookID:171); XCTFail("Wrong book accepted") }
        catch LibraryReadError.invalidResponse {} catch { XCTFail("\(error)") }
    }

}

/// 测试用 HTTP 响应，URL 可模拟系统完成同 origin 重定向后的最终位置。
struct StubReply {
    let url: URL
    var status = 200
    let body: String
    var type = "application/json"
}

/// 拦截当前测试会话的请求，不接触真实账号或外部网络；测试按 XCTest 默认串行运行。
final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest) -> StubReply)?

    /// 接管传入请求；request 为测试客户端创建的 HTTPS 请求。
    /// - Returns: 始终返回 true，确保测试不访问外网。
    override class func canInit(with request: URLRequest) -> Bool { true }

    /// 保留测试请求的 URL、方法和正文。
    /// - Parameter request: 当前请求。
    /// - Returns: 原始请求。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// 同步发送当前场景定义的响应；无处理器时直接失败，禁止隐式联网。
    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        do {
            let reply = handler(try requestWithBody())
            let response = HTTPURLResponse(url: reply.url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": reply.type])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    /// 将 Apple Foundation 提供的正文流转换为 Data，保持与 Linux 测试相同的断言输入。
    /// - Returns: 包含完整 httpBody 的请求副本；没有正文时原样返回。
    /// - Throws: 正文流读取失败时抛出底层错误，测试不得将读取失败当成空表单。
    private func requestWithBody() throws -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        var result = request
        result.httpBody = data
        return result
    }

    /// 本桩同步完成响应，不创建需要取消的后台工作。
    override func stopLoading() {}
}
