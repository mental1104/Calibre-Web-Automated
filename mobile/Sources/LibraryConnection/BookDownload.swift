import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 一次下载的已接收字节及响应声明的总字节；未知长度时不伪造百分比。
public struct BookDownloadProgress: Sendable {
    public let received: Int64
    public let expected: Int64?

    /// 构造下载进度，所有数值单位均为字节。
    /// - Parameters:
    ///   - received: 当前接收字节数。
    ///   - expected: 总字节数，未知时为 nil。
    public init(received: Int64, expected: Int64?) {
        self.received = received
        self.expected = expected
    }
}

/// 下载边界错误，不携带服务器正文或本地私有路径。
public enum BookDownloadError: LocalizedError, Equatable {
    case invalidFormat, invalidFile, incompleteFile

    /// 返回可重试的文件或响应问题说明。
    public var errorDescription: String? {
        switch self {
        case .invalidFormat: return "This file format cannot be downloaded."
        case .invalidFile: return "The server did not return a valid book file."
        case .incompleteFile: return "The download is incomplete. Please try again."
        }
    }
}

/// 校验 HTTP 下载响应及常见书籍文件头，避免将认证页、错误正文或截断文件入库。
enum BookDownloadValidation {
    /// 格式仅允许短 ASCII 字母数字，不能成为路径或查询片段。
    /// - Parameter format: 服务端给出的格式名称。
    /// - Returns: 规范化的大写格式。
    /// - Throws: 非法格式错误。
    static func format(_ format: String) throws -> String {
        guard !format.isEmpty, format.count <= 16,
              format.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            throw BookDownloadError.invalidFormat
        }
        return format.uppercased()
    }

    /// 在接收正文前验证状态、路径及附件类型；跟随到登录页时优先报告会话失效。
    /// - Parameters:
    ///   - response: 下载响应。
    ///   - requestURL: 原始下载地址。
    ///   - loginURL: 当前代理前缀下的登录地址。
    /// - Throws: 会话失效、权限、HTTP 或文件响应错误。
    static func response(_ response: HTTPURLResponse, requestURL: URL, loginURL: URL) throws {
        if response.statusCode == 401 || response.url?.path == loginURL.path { throw LibraryReadError.sessionExpired }
        switch response.statusCode {
        case 403: throw LibraryReadError.forbidden
        case 404: throw LibraryReadError.missingBook
        case 429: throw LibraryReadError.rateLimited
        case 500...599: throw LoginError.serverFailure
        case 200: break
        default: throw BookDownloadError.invalidFile
        }
        let mime = response.mimeType?.lowercased() ?? ""
        guard response.url?.path == requestURL.path,
              mime != "text/html", mime != "application/xhtml+xml", mime != "application/json",
              response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment;") == true else {
            throw BookDownloadError.invalidFile
        }
    }

    /// 校验实际传输长度和常见文件签名，PDF 与 ZIP 格式不能接受伪装的 HTML。
    /// - Parameters:
    ///   - prefix: 最多前 1024 字节，不读取整本书到内存。
    ///   - received: 实际写入字节数。
    ///   - expected: 未压缩传输声明的字节数，未知时为 nil。
    ///   - format: 规范化格式名。
    /// - Throws: 空文件、截断文件或错误文件头。
    static func file(prefix: Data, received: Int64, expected: Int64?, format: String) throws {
        guard received > 0 else { throw BookDownloadError.invalidFile }
        if let expected, received != expected { throw BookDownloadError.incompleteFile }
        if format == "PDF", prefix.range(of: Data("%PDF-".utf8)) == nil { throw BookDownloadError.invalidFile }
        if ["EPUB", "KEPUB"].contains(format), !prefix.starts(with: [0x50, 0x4b, 0x03, 0x04]) { throw BookDownloadError.invalidFile }
    }
}

/// 单个任务的串行正文接收器，分块写临时文件；取消注册由锁保护，文件只在会话队列访问。
final class BookDownloadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let requestURL: URL
    private let loginURL: URL
    private let format: String
    private let progress: @Sendable (BookDownloadProgress) -> Void
    private let temporary: URL
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var expected: Int64?
    private var prefix = Data()
    private var failure: Error?
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    /// 创建本次下载的参数，不读取正文或创建磁盘文件。
    /// - Parameters:
    ///   - requestURL: 经过客户端构造的下载地址。
    ///   - loginURL: 同一服务端的登录地址。
    ///   - format: 已校验格式名。
    ///   - progress: 会话串行队列上的进度回调，界面需切换到主线程。
    init(requestURL: URL, loginURL: URL, format: String, progress: @escaping @Sendable (BookDownloadProgress) -> Void) {
        self.requestURL = requestURL
        self.loginURL = loginURL
        self.format = format
        self.progress = progress
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".partial")
    }

    /// 在既有 Cookie 会话内启动流式传输；返回后临时文件由调用方负责移动或删除。
    /// - Parameters:
    ///   - session: 已认证会话，断开会话会取消此任务。
    ///   - request: 当前书籍请求，不携带独立 Basic 凭据。
    /// - Returns: 完整、已关闭的临时文件 URL。
    /// - Throws: 文件、网络、认证、校验或取消错误，失败自动清理半成品。
    func run(session: URLSession, request: URLRequest) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let task = session.dataTask(with: request)
                task.delegate = self
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { self.cancel() }
    }

    /// 记录提前取消或取消已经注册的请求，不跨线程操作文件及 continuation。
    private func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    /// 验证响应后创建临时文件，失败时取消正文接收并保留明确错误。
    /// - Parameters:
    ///   - session: 当前认证会话。
    ///   - dataTask: 当前下载数据任务。
    ///   - response: 尚未读取正文的响应。
    ///   - completionHandler: 调用一次，决定继续或取消。
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw BookDownloadError.invalidFile }
            try BookDownloadValidation.response(http, requestURL: requestURL, loginURL: loginURL)
            if http.value(forHTTPHeaderField: "Content-Encoding") == nil, response.expectedContentLength >= 0 {
                expected = response.expectedContentLength
            }
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                                  attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            handle = try FileHandle(forWritingTo: temporary)
            progress(BookDownloadProgress(received: 0, expected: expected))
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    /// 分块写盘，仅保留小段文件头；写盘失败立即停止网络请求。
    /// - Parameters:
    ///   - session: 当前认证会话。
    ///   - dataTask: 当前下载任务。
    ///   - data: 本次到达的正文块。
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard let handle else { throw BookDownloadError.invalidFile }
            try handle.write(contentsOf: data)
            if prefix.count < 1024 { prefix.append(data.prefix(1024 - prefix.count)) }
            received += Int64(data.count)
            progress(BookDownloadProgress(received: received, expected: expected))
        } catch { failure = error; dataTask.cancel() }
    }

    /// 关闭文件并校验完整性；任何失败均清除半成品，且只恢复等待者一次。
    /// - Parameters:
    ///   - session: 当前认证会话。
    ///   - task: 已结束的任务。
    ///   - error: 网络或取消错误，nil 表示传输完成。
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try handle?.close()
            handle = nil
            if let failure { throw failure }
            if let error { throw error }
            try BookDownloadValidation.file(prefix: prefix, received: received, expected: expected, format: format)
            continuation?.resume(returning: temporary)
        } catch {
            try? handle?.close()
            try? FileManager.default.removeItem(at: temporary)
            continuation?.resume(throwing: error)
        }
        continuation = nil
        // 会话与任务不再持有接收器，终止 task → delegate → task 的引用环。
        lock.lock()
        self.task = nil
        lock.unlock()
    }

    /// 仅放行原 HTTPS origin 的重定向；不将当前账号 Cookie 发到其他站点。
    /// - Parameters:
    ///   - session: 当前会话。
    ///   - task: 下载任务。
    ///   - response: 触发跳转的响应。
    ///   - request: 服务端提出的新请求。
    ///   - completionHandler: 调用一次，nil 拒绝跳转。
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let policy = LoginRedirectPolicy(server: requestURL)
        completionHandler(request.url.map(policy.allows) == true ? request : nil)
    }
}

/// 每个账号独立的本地下载目录；正式文件仅在完整下载后发布，下载失败不留下成功记录。
public struct BookDownloadStore {
    private let directory: URL

    /// 保存本地根目录，调用方应按服务端和账号隔离；初始化不创建目录。
    /// - Parameter directory: 应用私有目录，测试时使用独立临时目录。
    public init(directory: URL) { self.directory = directory }

    /// 查找已经完整保存的书籍格式，不接受空文件或符号链接。
    /// - Parameters:
    ///   - book: 书籍 UUID 用作稳定目录键。
    ///   - format: 实际书籍格式。
    /// - Returns: 可用本地文件，不存在或格式非法时为 nil。
    public func file(for book: LibraryBook, format: String) -> URL? {
        guard let url = try? destination(book: book, format: format),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else { return nil }
        return url
    }

    /// 将已校验文件移动为正式本地副本；同一 UUID 与格式重复保存时保留既有副本。
    /// - Parameters:
    ///   - temporary: 完整下载且由调用方拥有的临时文件。
    ///   - book: 目标书目。
    ///   - format: 实际格式。
    /// - Returns: 持久文件 URL，应用重启后仍可通过 file 查找。
    /// - Throws: 路径、格式或文件系统错误；失败不创建虚假成功状态。
    public func save(_ temporary: URL, book: LibraryBook, format: String) throws -> URL {
        let url = try destination(book: book, format: format)
        if let existing = file(for: book, format: format) { return existing }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: temporary, to: url)
        return url
    }

    /// 删除当前账号的一个本地格式，不影响服务端原件及其他已下载格式。
    /// - Parameters:
    ///   - book: 当前书目。
    ///   - format: 需要移除的本地格式。
    /// - Throws: 文件存在但无法删除时抛出文件系统错误。
    public func remove(book: LibraryBook, format: String) throws {
        if let url = file(for: book, format: format) { try FileManager.default.removeItem(at: url) }
    }

    /// 构造只由 UUID 与校验后格式组成的固定路径，不采信服务器文件名或目录。
    /// - Parameters:
    ///   - book: UUID 必须有效。
    ///   - format: 仅允许字母数字。
    /// - Returns: 固定名称的 book.<格式> 路径。
    /// - Throws: 书籍或格式标识非法。
    private func destination(book: LibraryBook, format: String) throws -> URL {
        guard let uuid = UUID(uuidString: book.uuid) else { throw BookDownloadError.invalidFile }
        let name = try BookDownloadValidation.format(format).lowercased()
        return directory.appendingPathComponent(uuid.uuidString, isDirectory: true).appendingPathComponent("book." + name)
    }
}
