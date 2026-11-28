import Foundation
import Combine
import LibraryConnection

/// 在主线程管理书库分页、搜索与会话失效，异步旧响应不得覆盖较新的搜索结果。
@MainActor
final class LibraryModel: ObservableObject {
    @Published var search = ""
    @Published var selectedBook: LibraryBook?
    @Published private(set) var books: [LibraryBook] = []
    @Published private(set) var total = 0
    @Published private(set) var isLoading = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var errorMessage: String?
    private let client: LibraryClient
    private let onExpired: () -> Void
    private var generation = 0
    private var currentQuery = ""
    private var nextOffset = 0
    private var failedAppend = false
    private var details: [Int:LibraryBookDetail] = [:]
    private let covers = NSCache<NSNumber, NSData>()

    /// 保存当前会话及失效处理器；封面缓存限制为 32 MB 和 128 张，不写磁盘。
    /// - Parameters:
    ///   - client: 登录成功且由根视图持有的客户端。
    ///   - onExpired: 认证失效时在主线程调用，清理账号并返回登录页。
    init(client: LibraryClient, onExpired: @escaping () -> Void) {
        self.client = client
        self.onExpired = onExpired
        covers.countLimit = 128
        covers.totalCostLimit = 32 * 1024 * 1024
    }

    /// 重载第一页或追加下一页；每次新搜索生成独立编号，取消或旧请求不改变新状态。
    /// - Parameter append: true 追加当前查询下一页；false 以当前搜索框内容重新查询。
    func load(append: Bool = false) async {
        if append && (isLoading || !canLoadMore) { return }
        if !append {
            generation += 1
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            if query != currentQuery {
                books = []
                selectedBook = nil
            }
            currentQuery = query
            details.removeAll()
        }
        let requestGeneration = generation
        let offset = append ? nextOffset : 0
        isLoading = true
        errorMessage = nil
        failedAppend = append
        defer { if generation == requestGeneration { isLoading = false } }
        do {
            let page = try await client.books(query: currentQuery, offset: offset)
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            let previous = append ? books : []
            var seen = Set(previous.map(\.id))
            let fresh = page.rows.filter { seen.insert($0.id).inserted }
            books = previous + fresh
            total = page.total
            nextOffset = offset + page.rows.count
            canLoadMore = nextOffset < page.total && !fresh.isEmpty
            if let selectedBook, !books.contains(where: { $0.id == selectedBook.id }) { self.selectedBook = nil }
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            if !handleSession(error) { errorMessage = error.localizedDescription }
        }
    }

    /// 重试上次失败的操作，避免刷新失败后误追加下一页。
    func retry() async { await load(append: failedAppend) }

    /// 读取选中书籍的实际详情；调用者负责取消旧选择对应的任务。
    /// - Parameter book: 当前选中的书目。
    /// - Returns: 由现有 Companion 端点校验后的详情。
    /// - Throws: 网络、权限或协议错误；会话失效同时触发返回登录页。
    func detail(for book: LibraryBook) async throws -> LibraryBookDetail {
        if let cached = details[book.id] { return cached }
        do {
            let detail = try await client.detail(for: book)
            try Task.checkCancellation()
            // Companion 使用既有 OPDS 限流，重复打开同一本书优先复用本次查询内的详情。
            details[book.id] = detail
            return detail
        }
        catch { _ = handleSession(error); throw error }
    }

    /// 从缓存或当前认证会话读取封面，普通图片失败保留占位图。
    /// - Parameter id: 书籍标识。
    /// - Returns: 有效图片字节；图片缺失或网络错误时为 nil。
    func cover(id: Int) async -> Data? {
        if let cached = covers.object(forKey: NSNumber(value: id)) { return cached as Data }
        do {
            let data = try await client.cover(bookID: id)
            try Task.checkCancellation()
            covers.setObject(data as NSData, forKey: NSNumber(value: id), cost: data.count)
            return data
        } catch {
            if !Task.isCancelled { _ = handleSession(error) }
            return nil
        }
    }

    /// 只对认证失效执行退出，清空所有用户级缓存和旧请求编号。
    /// - Parameter error: 当前异步操作返回的错误。
    /// - Returns: 已处理会话失效时为 true，其余错误为 false。
    private func handleSession(_ error: Error) -> Bool {
        guard error as? LibraryReadError == .sessionExpired else { return false }
        generation += 1
        covers.removeAllObjects()
        details.removeAll()
        onExpired()
        return true
    }
}
