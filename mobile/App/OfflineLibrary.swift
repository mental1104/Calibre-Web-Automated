import SwiftUI
import LibraryConnection
import CryptoKit
import PDFKit
import UniformTypeIdentifiers

/// 管理本机离线书库和 iCloud 副本发现；本机可用状态始终由完整本地文件决定。
@MainActor
final class OfflineLibraryModel: ObservableObject {
    @Published private(set) var local: [OfflineBook] = []
    @Published private(set) var cloud: [OfflineBook] = []
    @Published private(set) var status = "Available offline on this iPad."
    @Published private(set) var preparing = Set<String>()
    @Published private(set) var errors: [String: String] = [:]
    private var account: LibraryAccount?
    private var cloudRoot: URL?
    private var sharedFolder: URL?
    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()
    private var preparations: [String: Task<Void, Never>] = [:]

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
    func connect(_ account: LibraryAccount) {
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
            status = "Choose an iCloud Drive folder to share offline copies. Books remain available on this iPad."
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
            status = "iCloud shares copies. Offline access is prepared separately on each device."
            startQuery()
            for record in local { publish(record) }
        } catch {
            sharedFolder?.stopAccessingSecurityScopedResource()
            sharedFolder = nil
            cloudRoot = nil
            status = "Shared folder access is unavailable. Choose the iCloud Drive folder again; offline books remain on this iPad."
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
        else { status = "Shared folder selected. Connect to your library once to prepare books for offline access." }
    }

    /// 选择器拒绝或目录不适用时保留本机书籍，并显示可执行的恢复提示。
    func folderSelectionFailed() { status = "Choose an accessible folder in iCloud Drive. Existing offline books remain on this iPad." }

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
        catch { errors[record.id] = "Could not remove offline access on this iPad." }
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
                    errors[record.id] = "Could not prepare offline access. Check iCloud and try again."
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
                if generation == current { status = "Available on this iPad. Could not save an iCloud copy; open Offline library to retry." }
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
                    Button("Choose iCloud Drive folder", systemImage: "icloud") { chooseFolder = true }
                        .accessibilityIdentifier("chooseOfflineCloudFolder")
                }
                Section("On this iPad") {
                    ForEach(model.local) { record in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(record.book.title).font(.headline)
                            Text(record.book.authors).foregroundStyle(.secondary)
                            Label("Available offline · \(record.format)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            if let file = model.file(record) {
                                if record.format == "PDF" {
                                    Button("Open book") { preview = record }.accessibilityIdentifier("openOffline-\(record.format)")
                                } else {
                                    Text("Export this format to open it in a compatible reader.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                ShareLink("Export file", item: file)
                            }
                            Button("Remove from this iPad", role: .destructive) { model.remove(record) }
                                .accessibilityIdentifier("removeOffline-\(record.format)")
                        }.padding(.vertical, 8)
                    }
                    if model.local.isEmpty { Text("No books prepared for offline access yet.").foregroundStyle(.secondary) }
                }
                let localIDs = Set(model.local.map(\.id))
                Section("In iCloud") {
                    ForEach(model.cloud.filter { !localIDs.contains($0.id) }) { record in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(record.book.title).font(.headline)
                            Text(record.book.authors).foregroundStyle(.secondary)
                            Text("In iCloud · \(record.format)").foregroundStyle(.secondary)
                            if model.preparing.contains(record.id) { ProgressView("Preparing offline access...") }
                            else { Button("Make available offline") { model.prepare(record) } }
                            if let error = model.errors[record.id] { Text(error).foregroundStyle(.red) }
                        }
                    }
                }
            }
            // List 的默认按钮样式会将同一行内多个操作合并响应，阅读与移除必须独立命中。
            .buttonStyle(.borderless)
            .scrollContentBackground(.hidden).background(LibraryStyle.background)
            .navigationTitle("Offline library")
            .toolbar { Button("Done") { dismiss() } }
            .fullScreenCover(item: $preview) { record in
                if let file = model.file(record) { OfflinePDFReader(file: file, title: record.book.title) }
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

/// 离线 PDF 阅读页直接解析本机副本，提供明确的加载失败状态与可验证的页数。
private struct OfflinePDFReader: View {
    @State private var document: PDFDocument?
    let title: String
    @Environment(\.dismiss) private var dismiss

    /// 解析选中的本机 PDF，不访问网络或改写原书。
    /// - Parameters:
    ///   - file: 已完成离线准备的 PDF 文件。
    ///   - title: 书目标题，用于阅读导航。
    init(file: URL, title: String) {
        _document = State(initialValue: PDFDocument(url: file))
        self.title = title
    }

    /// 返回原生 PDF 阅读画布；损坏或加密文件无法解析时保留可返回的错误页面。
    var body: some View {
        NavigationStack {
            Group {
                if let document, document.pageCount > 0 {
                    OfflinePDFCanvas(document: document)
                        .safeAreaInset(edge: .bottom) {
                            Text(document.pageCount == 1 ? "1 page" : "\(document.pageCount) pages")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(10).background(LibraryStyle.background)
                                .accessibilityIdentifier("offlinePDFPageCount")
                        }
                } else {
                    ContentUnavailableView("Could not open PDF", systemImage: "doc.text",
                                           description: Text("The file may be damaged or password-protected."))
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .tint(LibraryStyle.accent).preferredColorScheme(.dark)
    }
}

/// 将 PDFKit 的分页、缩放与文字选择能力嵌入 SwiftUI，不将页面转成图片。
private struct OfflinePDFCanvas: UIViewRepresentable {
    let document: PDFDocument

    /// 创建自动缩放的连续阅读画布，保留 PDFKit 的正文可访问和选择能力。
    /// - Parameter context: SwiftUI 提供的当前渲染环境。
    /// - Returns: 显示当前本机文档的原生 PDFView。
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = document
        view.accessibilityIdentifier = "offlinePDFReader"
        return view
    }

    /// 仅在文档对象变化时替换内容，保留普通 SwiftUI 刷新前的缩放和当前位置。
    /// - Parameters:
    ///   - view: 当前 PDFView。
    ///   - context: 当前 SwiftUI 渲染环境。
    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}
