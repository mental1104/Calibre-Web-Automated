import SwiftUI
import LibraryConnection
import CryptoKit
import PDFKit
import UIKit
import UniformTypeIdentifiers

/// 管理本机离线书库和 iCloud 副本发现；本机可用状态始终由完整本地文件决定。
@MainActor
final class OfflineLibraryModel: ObservableObject {
    @Published private(set) var local: [OfflineBook] = []
    @Published private(set) var cloud: [OfflineBook] = []
    @Published private(set) var status = L10n.text("Available offline on this iPad.")
    @Published private(set) var preparing = Set<String>()
    @Published private(set) var errors: [String: String] = [:]
    private var account: LibraryAccount?
    private weak var readingClient: LibraryClient?
    private var cloudRoot: URL?
    private var sharedFolder: URL?
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()
    private var preparations: [String: Task<Void, Never>] = [:]

    func handwritingContext(_ record: OfflineBook) -> PDFAnnotationContext? {
        guard let account else { return nil }
        return PDFAnnotationContext(book: record.book, server: account.server, username: account.username, client: readingClient)
    }

    /// 恢复最近连接的书库身份，不保存密码或 Cookie，启动时即可读取该账号的离线书目。
    init() {
        if let address = UserDefaults.standard.string(forKey: "offline.server"),
           let server = URL(string: address), let username = UserDefaults.standard.string(forKey: "offline.username") {
            connect(LibraryAccount(server: server, username: username, bookCount: 0))
        }
    }

    /// 释放 iCloud 元数据查询及观察器，防止界面生命周期外持续监听。
    deinit {
        query?.stop()
        sharedFolder?.stopAccessingSecurityScopedResource()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// 根据标准化服务端地址和账号构造稳定隔离键，不将用户名作为物理目录名。
    /// - Parameter account: 当前书库身份。
    /// - Returns: 不包含凭据的固定长度目录键。
    nonisolated private static func key(_ account: LibraryAccount) -> String {
        SHA256.hash(data: Data((account.server.absoluteString + "\n" + account.username).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// 构造不会被系统按缓存回收的本机文件存储；云端驱逐不会改变这些文件。
    /// - Parameter account: 所属书库身份。
    /// - Returns: 当前账号的私有离线存储。
    nonisolated static func store(for account: LibraryAccount) -> BookDownloadStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return BookDownloadStore(directory: root.appendingPathComponent("Downloads").appendingPathComponent(key(account)))
    }

    /// 切换书库并恢复用户授权的 iCloud Drive 文件夹；未授权时仍保留本机离线能力。
    /// - Parameter account: 当前登录或最近使用的书库，不包含凭据。
    func connect(_ account: LibraryAccount, client: LibraryClient? = nil) {
        if let client { readingClient=client }
        if self.account?.server == account.server, self.account?.username == account.username { refresh(); return }
        generation = UUID()
        for task in preparations.values { task.cancel() }
        preparations = [:]
        preparing = []
        let current = generation
        self.account = account
        cloudRoot = nil
        cloud = []
        errors = [:]
        query?.stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        UserDefaults.standard.set(account.server.absoluteString, forKey: "offline.server")
        UserDefaults.standard.set(account.username, forKey: "offline.username")
        refresh()
        sharedFolder?.stopAccessingSecurityScopedResource()
        sharedFolder = nil
        guard let bookmark = UserDefaults.standard.data(forKey: "offline.sharedFolder") else {
            status = L10n.text("Choose an iCloud Drive folder to share offline copies. Books remain available on this iPad.")
            return
        }
        do {
            var stale = false
            let folder = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
            guard folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            sharedFolder = folder
            if stale {
                let data = try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                UserDefaults.standard.set(data, forKey: "offline.sharedFolder")
            }
            guard generation == current else { return }
            cloudRoot = folder.appendingPathComponent("LibraryOffline").appendingPathComponent(Self.key(account))
            status = L10n.text("iCloud shares copies. Offline access is prepared separately on each device.")
            startQuery()
            for record in local { publish(record) }
        } catch {
            sharedFolder?.stopAccessingSecurityScopedResource()
            sharedFolder = nil
            cloudRoot = nil
            status = L10n.text("Shared folder access is unavailable. Choose the iCloud Drive folder again; offline books remain on this iPad.")
        }
    }

    /// 保存系统文件选择器授予的目录书签，不依赖付费开发者团队的应用专属容器。
    /// - Parameter folder: 用户在 iCloud Drive 中选择的目录。
    /// - Throws: 非 iCloud 目录、授权或书签保存失败。
    func chooseFolder(_ folder: URL) throws {
        guard folder.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { folder.stopAccessingSecurityScopedResource() }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey])
        guard values.isDirectory == true, values.isUbiquitousItem == true else { throw BookDownloadError.invalidFile }
        let data = try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(data, forKey: "offline.sharedFolder")
        if account != nil { reconnectCloud() }
        else { status = L10n.text("Shared folder selected. Connect to your library once to prepare books for offline access.") }
    }

    /// 选择器拒绝或目录不适用时保留本机书籍，并显示可执行的恢复提示。
    func folderSelectionFailed() { status = L10n.text("Choose an accessible folder in iCloud Drive. Existing offline books remain on this iPad.") }

    /// 刷新本机目录，不要求登录或连接书库服务。
    func refresh() {
        local = account.map { Self.store(for: $0).books() } ?? []
        readCloudRecords()
    }

    /// iCloud 登录状态变化时重新定位容器，停止旧容器的查询，避免继续展示旧 Apple ID 的记录。
    func reconnectCloud() {
        guard let account else { return }
        self.account = nil
        connect(account)
    }

    /// 完成本机离线准备后更新目录，并尝试发布独立 iCloud 副本。
    func didSave() {
        refresh()
        for record in local { publish(record) }
    }

    /// 读取可立即打开的本机文件 URL。
    /// - Parameter record: 离线书籍格式。
    /// - Returns: 完整本机文件；只有云端副本时返回 nil。
    func file(_ record: OfflineBook) -> URL? {
        account.flatMap { Self.store(for: $0).file(for: record.book, format: record.format) }
    }

    /// 仅移除此设备的离线副本；iCloud 及服务端书籍保留，其他设备不受影响。
    /// - Parameter record: 用户选择的本机格式。
    func remove(_ record: OfflineBook) {
        guard let account else { return }
        do { try Self.store(for: account).remove(book: record.book, format: record.format); refresh() }
        catch { errors[record.id] = L10n.text("Could not remove offline access on this iPad.") }
    }

    /// 从云端取回文件，再复制到本机私有目录；只有本机校验完成才标记离线可用。
    /// - Parameter record: iCloud 中发现的书籍格式。
    func prepare(_ record: OfflineBook) {
        guard let account, let root = cloudRoot, !preparing.contains(record.id) else { return }
        let current = generation
        preparing.insert(record.id)
        errors[record.id] = nil
        preparations[record.id] = Task {
            defer {
                if generation == current { preparing.remove(record.id); preparations[record.id] = nil }
            }
            do {
                let source = try Self.cloudFile(record, root: root)
                try FileManager.default.startDownloadingUbiquitousItem(at: source)
                var ready = false
                for _ in 0..<120 {
                    try Task.checkCancellation()
                    guard generation == current else { return }
                    let values = try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                    if values?.ubiquitousItemDownloadingStatus == .current || values?.ubiquitousItemDownloadingStatus == .downloaded {
                        ready = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(500))
                }
                guard ready else { throw URLError(.timedOut) }
                _ = try await Task.detached(priority: .utility) {
                    var result: Result<URL, Error>?
                    var coordinationError: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
                        result = Result { try Self.store(for: account).importFile(url, record: record) }
                    }
                    if let coordinationError { throw coordinationError }
                    guard let result else { throw BookDownloadError.invalidFile }
                    return try result.get()
                }.value
                guard generation == current else { return }
                refresh()
            } catch {
                if generation == current && !Task.isCancelled {
                    errors[record.id] = L10n.text("Could not prepare offline access. Check iCloud and try again.")
                }
            }
        }
    }

    /// 取消从 iCloud 准备本机副本的等待，不删除共享副本。
    /// - Parameter identifier: 离线书目稳定标识。
    func cancelPreparation(_ identifier: String) { preparations[identifier]?.cancel() }

    /// 构造受校验的云端书籍路径，不采信云端元数据中的任意目录。
    /// - Parameters:
    ///   - record: 有效 UUID 和字母数字格式的记录。
    ///   - root: 当前账号的 iCloud 根目录。
    /// - Returns: 对应格式的共享文件 URL。
    /// - Throws: 无效元数据错误。
    nonisolated private static func cloudFile(_ record: OfflineBook, root: URL) throws -> URL {
        guard let uuid = UUID(uuidString: record.book.uuid), !record.format.isEmpty,
              record.format.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
            throw BookDownloadError.invalidFile
        }
        return root.appendingPathComponent(uuid.uuidString).appendingPathComponent("book." + record.format.lowercased())
    }

    /// 将完整文件与元数据协调写入云端；系统负责后续上传，成功复制不等于上传已完成。
    /// - Parameter record: 本机已经可用的离线书目。
    private func publish(_ record: OfflineBook) {
        guard let root = cloudRoot, let source = file(record) else { return }
        let current = generation
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    let target = try Self.cloudFile(record, root: root)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    var coordinationError: NSError?
                    var writeError: Error?
                    NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { url in
                        do {
                            if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.copyItem(at: source, to: url) }
                            if let existing = try? BookDownloadStore.record(at: url.appendingPathExtension("json")),
                               existing.book == record.book, existing.format == record.format, existing.bytes == record.bytes { return }
                            try JSONEncoder().encode(record).write(to: url.appendingPathExtension("json"), options: .atomic)
                        } catch { writeError = error }
                    }
                    if let coordinationError { throw coordinationError }
                    if let writeError { throw writeError }
                }.value
            } catch {
                if generation == current { status = L10n.text("Available on this iPad. Could not save an iCloud copy; open Offline library to retry.") }
            }
        }
    }

    /// 使用系统元数据查询发现其他设备新增的离线成果，元数据文件按需取回。
    private func startQuery() {
        let query = NSMetadataQuery()
        guard let root = cloudRoot else { return }
        // 只搜索用户明确授权的目录，不要求访问应用专属的 iCloud 容器。
        query.searchScopes = [root, NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        query.predicate = NSPredicate(format: "%K BEGINSWITH %@ AND %K ENDSWITH %@",
                                      NSMetadataItemPathKey, root.path + "/", NSMetadataItemFSNameKey, ".json")
        self.query = query
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, Notification.Name.NSMetadataQueryDidUpdate] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.readCloudRecords() }
            })
        }
        query.start()
    }

    /// 仅展示当前书库账号的云端记录；云端存在不会自动标为本机离线可用。
    private func readCloudRecords() {
        guard let query, let root = cloudRoot else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        var records: [OfflineBook] = []
        for item in query.results {
            guard let item = item as? NSMetadataItem, let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.path.hasPrefix(root.path + "/") else { continue }
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            guard values?.ubiquitousItemDownloadingStatus == .current || values?.ubiquitousItemDownloadingStatus == .downloaded else { continue }
            if let record = try? BookDownloadStore.record(at: url) { records.append(record) }
        }
        cloud = records.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
    }
}

/// 离线书库围绕书籍呈现本机与云端状态；无需服务端登录即可打开完整本机副本。
struct OfflineLibraryView: View {
    @ObservedObject var model: OfflineLibraryModel
    @State private var preview: OfflineBook?
    @State private var chooseFolder = false
    @Environment(\.dismiss) private var dismiss

    /// 返回离线书目列表和系统阅读预览，导出文件作为次级操作。
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(model.status).font(.subheadline).foregroundStyle(.secondary)
                    Button(L10n.text("Choose iCloud Drive folder"), systemImage: "icloud") { chooseFolder = true }
                        .accessibilityIdentifier("chooseOfflineCloudFolder")
                }
                Section(L10n.text("On this iPad")) {
                    ForEach(model.local) { record in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(record.book.title).font(.headline)
                            Text(record.book.authors).foregroundStyle(.secondary)
                            if let context=model.handwritingContext(record) { AnnotationSyncBadge(context:context,format:record.format) }
                            Label(L10n.format("Available offline · %@", record.format), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            if let file = model.file(record) {
                                if ["PDF", "EPUB"].contains(record.format) {
                                    Button(L10n.text("Open book")) { preview = record }.accessibilityIdentifier("openOffline-\(record.format)")
                                } else {
                                    Text(L10n.text("Export this format to open it in a compatible reader."))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                ShareLink(L10n.text("Export file"), item: file)
                            }
                            Button(L10n.text("Remove from this iPad"), role: .destructive) { model.remove(record) }
                                .accessibilityIdentifier("removeOffline-\(record.format)")
                        }.padding(.vertical, 8)
                    }
                    if model.local.isEmpty { Text(L10n.text("No books prepared for offline access yet.")).foregroundStyle(.secondary) }
                }
                let localIDs = Set(model.local.map(\.id))
                Section(L10n.text("In iCloud")) {
                    ForEach(model.cloud.filter { !localIDs.contains($0.id) }) { record in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(record.book.title).font(.headline)
                            Text(record.book.authors).foregroundStyle(.secondary)
                            Text(L10n.format("In iCloud · %@", record.format)).foregroundStyle(.secondary)
                            if model.preparing.contains(record.id) { ProgressView(L10n.text("Preparing offline access...")) }
                            else { Button(L10n.text("Make available offline")) { model.prepare(record) } }
                            if let error = model.errors[record.id] { Text(error).foregroundStyle(.red) }
                        }
                    }
                }
            }
            // List 的默认按钮样式会将同一行内多个操作合并响应，阅读与移除必须独立命中。
            .buttonStyle(.borderless)
            .scrollContentBackground(.hidden).background(LibraryStyle.background)
            .navigationTitle(L10n.text("Offline library"))
            .toolbar { Button(L10n.text("Done")) { dismiss() } }
            .fullScreenCover(item: $preview) { record in
                if let file = model.file(record) {
                    if record.format == "EPUB", let context = model.handwritingContext(record) { LibraryEPUBReader(file: file, context: context) }
                    else { LibraryPDFReader(file: file, title: record.book.title, annotationContext: model.handwritingContext(record)) }
                }
            }
            .fileImporter(isPresented: $chooseFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                do {
                    if let folder = try result.get().first { try model.chooseFolder(folder) }
                } catch {
                    if (error as NSError).code != NSUserCancelledError { model.folderSelectionFailed() }
                }
            }
            .onAppear { model.refresh() }
            .refreshable { model.refresh(); model.didSave() }
        }
        .tint(LibraryStyle.accent).preferredColorScheme(.dark)
    }
}

/// 两个阅读入口共用同一个原生 PDFKit 阅读器。
struct PDFReadingFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// 全屏逐页阅读；页码由 PDFKit 当前页面驱动。
struct LibraryPDFReader: View {
    @State private var document: PDFDocument?
    @StateObject private var reading: PDFReadingController
    @StateObject private var navigation: PDFNavigationModel
    @State private var showNavigation = false
    @State private var showWebNotes = false
    @State private var showPageJump = false
    @State private var pageEntry = ""
    private var currentPage: Int { reading.currentPage }
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    @StateObject private var handwriting: PDFHandwritingModel
    @ScaledMetric(relativeTo: .caption) private var annotationStatusHeight: CGFloat = 24
    @State private var confirmClear = false
    @State private var resolveConflict = false
    @Environment(\.scenePhase) private var scenePhase
    let annotationContext: PDFAnnotationContext?
    let title: String
    @Environment(\.dismiss) private var dismiss

    init(file: URL, title: String, annotationContext: PDFAnnotationContext? = nil, annotationModel: PDFHandwritingModel? = nil, readingController: PDFReadingController? = nil) {
        let document = annotationModel?.document ?? PDFDocument(url: file)
        _document = State(initialValue: document)
        _reading = StateObject(wrappedValue: readingController ?? PDFReadingController())
        _navigation = StateObject(wrappedValue: PDFNavigationModel(document: document ?? PDFDocument(), file: file))
        _handwriting = StateObject(wrappedValue: annotationModel ?? PDFHandwritingModel(document: document ?? PDFDocument(), file: file, context: annotationContext))
        self.annotationContext = annotationContext
        self.title = title
    }

    var body: some View {
        NavigationStack {
            Group {
                if let document, document.pageCount > 0, !document.isLocked {
                    if reading.prepared {
                        LibraryPDFCanvas(document: document, currentPage: $reading.currentPage, handwriting: handwriting, reading: reading)
                            .safeAreaInset(edge: .bottom, spacing: 0) {
                                if reading.controlsVisible {
                                    VStack(spacing: 8) {
                                        if annotationContext != nil && handwriting.editing {
                                            drawingControls
                                        }
                                        if annotationContext != nil {
                                            if let annotationContext {
                                                // Spinner and cloud glyph have different intrinsic heights.
                                                // A status update must never resize and re-anchor the PDF.
                                                AnnotationSyncBadge(context:annotationContext,format:"PDF")
                                                    .frame(height:annotationStatusHeight)
                                            }
                                        }
                                        if annotationContext != nil && (handwriting.hasConflicts || !handwriting.ready) {
                                            Text(handwriting.status).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("handwritingStatus")
                                        }
                                        if handwriting.hasConflicts { Button(L10n.text("Resolve handwriting conflict")) { resolveConflict = true } }
                                        HStack {
                                            if let page = reading.returnPage, !handwriting.editing {
                                                Button(L10n.format("Back to page %lld", Int64(page)),systemImage:"arrow.uturn.backward") { reading.returnToPreviousPosition() }
                                                    .font(.caption).accessibilityIdentifier("pdfReturnToPosition")
                                            } else {
                                                Text(handwriting.editing ? L10n.text(isPhone ? "Draw with one finger · move with two" : "Apple Pencil · lift the pen to scroll with a finger") : (reading.layout == .continuous ? L10n.text("Scroll to read") : L10n.text("Swipe to turn pages")))
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Button {
                                                pageEntry = String(currentPage); showPageJump = true
                                            } label: {
                                                Text("\(currentPage) / \(document.pageCount)").font(.subheadline.monospacedDigit())
                                            }
                                            .accessibilityLabel(L10n.text("Go to page"))
                                            .accessibilityValue(L10n.format("%lld of %lld", Int64(currentPage), Int64(document.pageCount)))
                                            .accessibilityIdentifier("pdfCurrentPage")
                                        }
                                    }.padding(.horizontal, 16).padding(.vertical, 10).background(.ultraThinMaterial)
                                }
                            }
                    } else { ProgressView(L10n.text("Opening PDF…")) }

                } else {
                    ContentUnavailableView(L10n.text("Could not open PDF"), systemImage: "doc.text",
                                           description: Text(L10n.text("The file may be damaged or password-protected.")))
                }
            }
            .overlay(alignment:.top) { if let sync=reading.progressSync { ReadingSyncBanner(sync:sync) } }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button(L10n.text("Contents and pages"),systemImage:"list.bullet.rectangle") { navigation.tab = .contents; showNavigation = true }
                        .labelStyle(.iconOnly).disabled(!reading.prepared).accessibilityIdentifier("pdfNavigation")
                    if annotationContext != nil {
                        Button(handwriting.editing ? L10n.text("Read") : L10n.text("Annotate"), systemImage: handwriting.editing ? "book" : "pencil.tip") {
                            handwriting.flush(); reading.controlsVisible = true; handwriting.editing.toggle()
                        }.labelStyle(.iconOnly).disabled(!handwriting.ready).accessibilityIdentifier("toggleHandwriting")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(L10n.text("Search PDF"),systemImage:"magnifyingglass") { navigation.tab = .search; showNavigation = true }
                        .labelStyle(.iconOnly).disabled(!reading.prepared).accessibilityIdentifier("pdfSearch")
                    if annotationContext != nil && !isPhone {
                        Button(L10n.text("Sync"), systemImage: "arrow.triangle.2.circlepath") { Task { await handwriting.synchronize(); await reading.progressSync?.flush() } }
                            .disabled(!handwriting.canSync).accessibilityIdentifier("syncHandwriting")
                    }
                    Menu {
                        if isPhone && annotationContext != nil {
                            Button(L10n.text("Sync"),systemImage:"arrow.triangle.2.circlepath") { Task { await handwriting.synchronize();await reading.progressSync?.flush() } }.disabled(!handwriting.canSync)
                        }
                        Button(L10n.text("Desktop annotations")) { showWebNotes = true }
                        Picker(L10n.text("Reading direction"), selection: $reading.layout) {
                            Text(L10n.text("Continuous scroll")).tag(PDFReadingLayout.continuous)
                            Text(L10n.text("Swipe pages")).tag(PDFReadingLayout.pages)
                        }
                        Picker(L10n.text("Page sizing"), selection: $reading.fit) {
                            Text(L10n.text("Fit width")).tag(PDFReadingFit.width)
                            Text(L10n.text("Fit page")).tag(PDFReadingFit.page)
                        }
                        Button(navigation.isBookmarked(currentPage-1) ? L10n.text("Remove bookmark") : L10n.text("Bookmark this page"),systemImage:navigation.isBookmarked(currentPage-1) ? "bookmark.fill" : "bookmark") { navigation.toggleBookmark() }
                        Button(L10n.text("Go to page"), systemImage: "number") { pageEntry = String(currentPage); showPageJump = true }
                        Button(L10n.text("Hide controls"), systemImage: "arrow.up.left.and.arrow.down.right") { reading.controlsVisible = false }
                            .disabled(handwriting.editing)
                    } label: { Label(L10n.text("Reading settings"), systemImage: "slider.horizontal.3") }
                    .accessibilityIdentifier("pdfReadingSettings")
                    Button(L10n.text("Done")) { reading.persist(); reading.progressSync?.finish(); handwriting.finish(); dismiss() }.accessibilityIdentifier("closePDFReader")
                }
            }
            .toolbar(reading.controlsVisible ? .visible : .hidden, for: .navigationBar)
            .statusBarHidden(!reading.controlsVisible)
            .task {
                await reading.prepare(file: handwriting.file, context: annotationContext, pageCount: document?.pageCount ?? 0)
                navigation.prepare(reading)
                await handwriting.start()
            }
            .onDisappear { navigation.cancelSearch(); reading.persist(); reading.progressSync?.finish(); handwriting.finish() }
            .onChange(of: scenePhase) { _, phase in if phase != .active { reading.persist(); reading.progressSync?.finish(); handwriting.finish() } else { Task { await handwriting.synchronize();await reading.progressSync?.flush() } } }
            .sheet(isPresented:$showNavigation) {
                PDFNavigationPanel(model:navigation,reading:reading) {
                    handwriting.flush(); handwriting.editing = false; reading.controlsVisible = true
                }
            }
            .sheet(isPresented: $showWebNotes) {
                NavigationStack {
                    List {
                        ForEach(handwriting.webPages.keys.sorted(), id: \.self) { page in
                            Section(L10n.format("Page %lld", Int64(page+1))) {
                                ForEach(handwriting.webPages[page]?.items ?? []) { item in
                                    Text(item.text.isEmpty ? item.kind : item.text).textSelection(.enabled)
                                }
                            }
                        }
                        if handwriting.webPages.values.allSatisfy({ $0.items.isEmpty }) { Text(L10n.text("No desktop annotations")) }
                    }.navigationTitle(L10n.text("Desktop annotations"))
                        .toolbar { Button(L10n.text("Done")) { showWebNotes = false } }
                }
            }
            .sheet(isPresented: $showPageJump) {
                NavigationStack {
                    Form {
                        Section(L10n.format("Page number · 1–%lld", Int64(document?.pageCount ?? 0))) {
                            TextField(L10n.text("Page"), text: $pageEntry).keyboardType(.numberPad).accessibilityIdentifier("pdfPageEntry")
                            if PDFReadingState.pageNumber(pageEntry, pageCount: document?.pageCount ?? 0) == nil {
                                Text(L10n.text("Enter a page within this document.")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .navigationTitle(L10n.text("Go to page")).navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { showPageJump = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L10n.text("Go")) {
                                if let page = PDFReadingState.pageNumber(pageEntry, pageCount: document?.pageCount ?? 0) { reading.jump(page) }
                                showPageJump = false
                            }.disabled(PDFReadingState.pageNumber(pageEntry, pageCount: document?.pageCount ?? 0) == nil)
                        }
                    }
                }.presentationDetents([.medium]).presentationDragIndicator(.visible)
            }
            .confirmationDialog(L10n.text("Clear handwriting on this page?"), isPresented: $confirmClear) {
                Button(L10n.text("Clear page"), role: .destructive) { handwriting.clear(currentPage - 1) }
            }
            .confirmationDialog(L10n.text("Choose which handwriting to publish. Recovery copies are kept."), isPresented: $resolveConflict) {
                Button(L10n.text("Use server copy")) { Task { await handwriting.resolveConflicts(keepLocal: false) } }
                Button(L10n.text("Publish this iPad's copy"), role: .destructive) { Task { await handwriting.resolveConflicts(keepLocal: true) } }
            }
        }
        .tint(LibraryStyle.accent).preferredColorScheme(.dark)
    }
    @ViewBuilder private var drawingControls: some View {
        HStack {
            Picker(L10n.text("Drawing tool"),selection:$handwriting.ink) {
                ForEach(PDFHandwritingModel.Ink.allCases) { Text(L10n.text($0.rawValue)).tag($0) }
            }.pickerStyle(.menu).accessibilityIdentifier("pdfInkTool")
                .onChange(of:handwriting.ink) { _,_ in handwriting.erasing=false }
            Toggle(isOn:$handwriting.ruler) { Label(L10n.text("Ruler"),systemImage:"ruler") }
                .toggleStyle(.button).accessibilityIdentifier("pdfRuler")
            Spacer()
        }
        if isPhone {
            VStack(spacing:10) {
                HStack {
                    ColorPicker(L10n.text("Pen color"),selection:$handwriting.color,supportsOpacity:false).labelsHidden()
                    Slider(value:$handwriting.width,in:1...12) { Text(L10n.text("Pen width")) }
                    Text(L10n.format("%lld pt",Int64(handwriting.width))).font(.caption).monospacedDigit()
                }
                HStack {
                    Toggle(L10n.text("Eraser"),isOn:$handwriting.erasing).toggleStyle(.button)
                    Spacer()
                    Button(L10n.text("Clear page"),role:.destructive) { confirmClear=true }
                }
            }
        } else {
            HStack {
                ColorPicker(L10n.text("Pen color"),selection:$handwriting.color,supportsOpacity:false).labelsHidden()
                Slider(value:$handwriting.width,in:1...12) { Text(L10n.text("Pen width")) }.frame(maxWidth:180)
                Text(L10n.format("%lld pt",Int64(handwriting.width))).font(.caption)
                Toggle(L10n.text("Eraser"),isOn:$handwriting.erasing).toggleStyle(.button)
                Button(L10n.text("Clear page"),role:.destructive) { confirmClear=true }
            }
        }
    }

}

/// 单页模式交给 PDFKit 的分页控制器处理滑动，保留原生缩放和文字选择。
struct LibraryPDFCanvas: UIViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int
    @ObservedObject var handwriting: PDFHandwritingModel
    @ObservedObject var reading: PDFReadingController

    final class Coordinator: NSObject {
        var page: Binding<Int>
        var handwritingProvider: HandwritingOverlayProvider?
        init(page: Binding<Int>) { self.page = page }
        @objc func pageChanged(_ notification: Notification) {
            guard let view = notification.object as? ReadingPDFView else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let view, !view.isRestoring, let document = view.document, let current = view.currentPage else { return }
                let index = document.index(for: current)
                if index != NSNotFound { self?.page.wrappedValue = index + 1 }
            }
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(page: $currentPage) }

    func makeUIView(context: Context) -> ReadingPDFView {
        let view = ReadingPDFView()
        Self.configure(view, document: document)
        view.attach(reading)
        view.accessibilityIdentifier = "offlinePDFReader"
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
                                               name: .PDFViewPageChanged, object: view)
        return view
    }

    /// 阅读界面与真机检查使用同一套 PDFKit 设置。
    static func configure(_ view: ReadingPDFView, document: PDFDocument) {
        view.displayBox = .cropBox
        view.displayMode = .singlePage
        view.displayDirection = .horizontal
        view.displaysPageBreaks = false
        view.usePageViewController(true, withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 16])
        view.autoScales = true
        view.backgroundColor = .black
        view.document = document
    }

    static func dismantleUIView(_ view: ReadingPDFView, coordinator: Coordinator) { view.recordProgress(force: true) }

    func updateUIView(_ view: ReadingPDFView, context: Context) {
        context.coordinator.page = $currentPage
        view.attach(reading); view.apply(layout: reading.layout, fit: reading.fit)
        if handwriting.ready {
            if view.isInMarkupMode != handwriting.editing {view.isInMarkupMode=handwriting.editing}
            if context.coordinator.handwritingProvider == nil {
                let current = view.currentPage
                let anchor = view.isRestoring ? reading.restoredLocation : view.snapshot()
                let provider = HandwritingOverlayProvider(model: handwriting)
                context.coordinator.handwritingProvider = provider
                view.pageOverlayViewProvider = provider
                view.document = nil; view.document = document
                if let current { view.go(to: current) }
                view.restoreAfterDocumentChange(anchor)
            }
            context.coordinator.handwritingProvider?.update()
            view.setFingerDrawing(isPhone:UIDevice.current.userInterfaceIdiom == .phone,editing:handwriting.editing)
        }
        if view.document !== document { view.document = document }
    }
}

#if DEBUG
/// 在真机的实际窗口渲染虚构三页文档，不读取用户 PDF 或登录凭据。
@MainActor
enum PDFReaderDeviceCheck {
    static func run() async -> [String: Bool] {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        let data = renderer.pdfData { context in
            for number in 1...3 {
                context.beginPage()
                ("PDF reader check - page \(number)" as NSString).draw(at: CGPoint(x: 50, y: 50), withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
            }
        }
        guard let document = PDFDocument(data: data),
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let host = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?.view else {
            return ["pdf.hostAvailable": false]
        }
        let view = ReadingPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        LibraryPDFCanvas.configure(view, document: document)
        host.addSubview(view)
        defer { view.removeFromSuperview() }
        func settle() async {
            view.setNeedsLayout(); view.layoutIfNeeded()
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        func page() -> Int { view.currentPage.map { document.index(for: $0) + 1 } ?? 0 }
        await settle()
        var checks = ["pdf.threePages": document.pageCount == 3,
                      "pdf.horizontalPaging": view.displayMode == .singlePage && view.displayDirection == .horizontal && view.isUsingPageViewController,
                      "pdf.initialPage": page() == 1,
                      "pdf.rendered": (document.page(at: 0)?.thumbnail(of: CGSize(width: 120, height: 160), for: .mediaBox).cgImage?.width ?? 0) > 0]
        view.goToNextPage(nil)
        await settle()
        checks["pdf.nextPage"] = page() == 2
        view.frame.size = CGSize(width: 800, height: 600)
        await settle()
        checks["pdf.landscapeKeepsPage"] = page() == 2 && view.scaleFactor > 0
        view.goToNextPage(nil)
        await settle()
        checks["pdf.lastPage"] = page() == 3
        view.goToPreviousPage(nil)
        await settle()
        checks["pdf.previousPage"] = page() == 2
        view.frame.size = CGSize(width: 600, height: 800)
        await settle()
        checks["pdf.portraitKeepsPage"] = page() == 2 && view.scaleFactor > 0
        return checks
    }
}
#endif
