import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import LibraryConnection

/// 经过实际 URLSession 委托验证流式下载、错误响应、取消及持久文件，不访问生产书库。
final class BookDownloadTests: XCTestCase {
    /// 重置串行协议桩，场景间不共享响应或请求观察器。
    override func tearDown() {
        DownloadProtocol.mode = .file
        DownloadProtocol.requestObserver = nil
        super.tearDown()
    }

    /// 使用独立 Cookie 存储与协议桩创建下载客户端。
    /// - Returns: 带反代路径前缀的测试客户端。
    private func client() throws -> LibraryClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DownloadProtocol.self]
        config.httpCookieStorage?.setCookie(HTTPCookie(properties: [.domain: "library.example", .path: "/books", .name: "session", .value: "fixture-reader", .secure: "TRUE"])!)
        return try LibraryClient(address: "https://library.example/books", configuration: config)
    }

    /// 创建带稳定 UUID 的书目，避免真实目录和账号成为测试输入。
    /// - Returns: 只包含虚构元数据的书目。
    private func book() throws -> LibraryBook {
        try JSONDecoder().decode(LibraryBook.self, from: Data("{\"id\":1,\"uuid\":\"11111111-1111-4111-8111-111111111111\",\"title\":\"Orbit Atlas\",\"authors\":\"Ada Example\"}".utf8))
    }

    /// 下载必须复用 Cookie、保留子路径，并将所有分块及进度完整写入临时文件。
    func testDownloadStreamsWithCookieAndProxyPrefix() async throws {
        let complete = expectation(description: "Received complete progress")
        DownloadProtocol.requestObserver = { request in
            XCTAssertEqual(request.url?.path, "/books/show/1/pdf")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.contains("session=fixture-reader") == true)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
        let url = try await client().download(book: book(), format: "PDF") { progress in
            if progress.received == Int64(DownloadProtocol.bytes.count) {
                XCTAssertEqual(progress.expected, Int64(DownloadProtocol.bytes.count))
                complete.fulfill()
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try Data(contentsOf: url), DownloadProtocol.bytes)
        await fulfillment(of: [complete], timeout: 2)
    }

    /// Flask's original /show PDF response is inline (or may have its disposition removed by a proxy).
    func testOriginalPDFAllowsInlineAndMissingDisposition() async throws {
        for mode in [DownloadProtocol.Mode.inlinePDF, .noDisposition] {
            DownloadProtocol.mode = mode
            let file = try await client().download(book: book(), format: "PDF") { _ in }
            XCTAssertEqual(try Data(contentsOf: file), DownloadProtocol.bytes)
            try FileManager.default.removeItem(at: file)
        }
    }

    func testOriginalPDFRejectsUnexpectedMIME() async throws {
        DownloadProtocol.mode = .wrongSourceMIME
        do { _ = try await client().download(book: book(), format: "PDF") { _ in }; XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? BookDownloadError, .invalidFile) }
    }

    func testExportStillRequiresAttachmentDisposition() async throws {
        DownloadProtocol.mode = .inlinePDF
        do { _ = try await client().download(book: book(), format: "EPUB") { _ in }; XCTFail("Expected rejection") }
        catch { XCTAssertEqual(error as? BookDownloadError, .invalidFile) }
    }

    /// 未声明长度仍可下载，进度保持未知总量而不是伪造百分比。
    func testUnknownLengthCanComplete() async throws {
        DownloadProtocol.mode = .unknownLength
        let url = try await client().download(book: book(), format: "PDF") { progress in XCTAssertNil(progress.expected) }
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try Data(contentsOf: url), DownloadProtocol.bytes)
    }

    /// 权限、过期、HTML 和截断文件各自返回明确错误，均不能产生成功文件。
    func testInvalidDownloadsAreRejected() async throws {
        let cases: [(DownloadProtocol.Mode, Error)] = [
            (.forbidden, LibraryReadError.forbidden), (.expired, LibraryReadError.sessionExpired),
            (.html, BookDownloadError.invalidFile), (.truncated, BookDownloadError.incompleteFile),
            (.fakePDF, BookDownloadError.invalidFile)
        ]
        for (mode, expected) in cases {
            DownloadProtocol.mode = mode
            do {
                let file = try await client().download(book: book(), format: "PDF") { _ in }
                try? FileManager.default.removeItem(at: file)
                XCTFail("Expected download rejection")
            } catch {
                XCTAssertEqual((error as NSError).domain, (expected as NSError).domain)
                XCTAssertEqual((error as NSError).code, (expected as NSError).code)
            }
        }
    }

    /// 取消正在接收正文的下载会终止请求，不返回半成品。
    func testCancelInFlightDownload() async throws {
        DownloadProtocol.mode = .waiting
        let started = expectation(description: "Started download")
        let client = try client()
        let book = try book()
        let task = Task { try await client.download(book: book, format: "PDF") { progress in
            if progress.received > 0 { started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do {
            let file = try await task.value
            try? FileManager.default.removeItem(at: file)
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
    }

    /// 非法格式应在联网前失败，不能注入下载路径。
    func testFormatCannotEscapeDownloadPath() async throws {
        DownloadProtocol.requestObserver = { _ in XCTFail("Invalid format must not reach the network") }
        for format in ["../PDF", "PDF?x=1", "", "PDF/EPUB"] {
            do {
                _ = try await client().download(book: book(), format: format) { _ in }
                XCTFail("Expected invalid format")
            } catch { XCTAssertEqual(error as? BookDownloadError, .invalidFormat) }
        }
    }

    /// 新建存储对象能找回本地文件；其他账号目录看不到该文件，移除不影响源数据。
    func testStoreSurvivesRecreationAndSeparatesAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = root.appendingPathComponent("source.pdf")
        try DownloadProtocol.bytes.write(to: staged)
        let book = try book()
        let folder = root.appendingPathComponent("account-one")
        let store = BookDownloadStore(directory: folder)
        let saved = try store.save(staged, book: book, format: "PDF")
        XCTAssertEqual(try Data(contentsOf: saved), DownloadProtocol.bytes)
        XCTAssertEqual(BookDownloadStore(directory: folder).file(for: book, format: "pdf"), saved)
        XCTAssertEqual(BookDownloadStore(directory: folder).books().first?.book.title, "Orbit Atlas")
        XCTAssertNil(BookDownloadStore(directory: root.appendingPathComponent("account-two")).file(for: book, format: "PDF"))
        try store.remove(book: book, format: "PDF")
        XCTAssertNil(store.file(for: book, format: "PDF"))
        XCTAssertTrue(store.books().isEmpty)
    }

    /// 共享副本导入本机后独立保留，云端原件删除不改变本机离线可用状态。
    func testCloudCopyBecomesIndependentOfflineFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cloud.pdf")
        try DownloadProtocol.bytes.write(to: source)
        let book = try book()
        let cloud = BookDownloadStore(directory: root.appendingPathComponent("cloud"))
        let shared = try cloud.save(source, book: book, format: "PDF")
        let record = try XCTUnwrap(cloud.books().first)
        let local = BookDownloadStore(directory: root.appendingPathComponent("device"))
        let saved = try local.importFile(shared, record: record)
        try local.remove(book: book, format: "PDF")
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.path))
        _ = try local.importFile(shared, record: record)
        try cloud.remove(book: book, format: "PDF")
        XCTAssertEqual(try Data(contentsOf: saved), DownloadProtocol.bytes)
        XCTAssertEqual(local.books().count, 1)
        try local.remove(book: book, format: "PDF")
        XCTAssertTrue(local.books().isEmpty)
    }

    /// 云端声明的长度与实际文件不符时，不能将副本标为本机离线可用。
    func testIncompleteCloudCopyNeverBecomesOffline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("cloud.pdf")
        try DownloadProtocol.bytes.write(to: source)
        let cloud = BookDownloadStore(directory: root.appendingPathComponent("cloud"))
        let shared = try cloud.save(source, book: book(), format: "PDF")
        let record = try XCTUnwrap(cloud.books().first)
        try Data("%PDF-1.7\n".utf8).write(to: shared)
        let local = BookDownloadStore(directory: root.appendingPathComponent("device"))
        XCTAssertThrowsError(try local.importFile(shared, record: record))
        XCTAssertTrue(local.books().isEmpty)
    }
}

/// 返回小型 PDF 字节或失败场景；waiting 保持请求活跃，交由客户端实际取消。
private final class DownloadProtocol: URLProtocol {
    enum Mode { case file, inlinePDF, noDisposition, wrongSourceMIME, unknownLength, forbidden, expired, html, truncated, fakePDF, waiting }
    static var mode = Mode.file
    static var requestObserver: ((URLRequest) -> Void)?
    static let bytes = Data(("%PDF-1.7\n" + String(repeating: "book-data\n", count: 200) + "%%EOF\n").utf8)

    /// 拦截测试客户端请求，禁止外部网络。
    /// - Parameter request: 测试下载请求。
    /// - Returns: 始终为 true。
    override class func canInit(with request: URLRequest) -> Bool { true }

    /// 保留原始下载请求供断言检查。
    /// - Parameter request: 当前请求。
    /// - Returns: 原始请求。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// 按场景分块投递响应，响应 MIME、附件头与长度可独立改变。
    override func startLoading() {
        Self.requestObserver?(request)
        guard let url = request.url else { return }
        let mode = Self.mode
        let status = mode == .forbidden ? 403 : mode == .expired ? 401 : 200
        let bytes = mode == .html || mode == .fakePDF ? Data("<html>Sign in</html>".utf8) : Self.bytes
        var headers = ["Content-Type": mode == .html ? "text/html" : "application/pdf", "Content-Disposition": "attachment; filename=book.pdf"]
        if mode == .inlinePDF { headers["Content-Disposition"] = "inline; filename=book.pdf" }
        if mode == .noDisposition { headers.removeValue(forKey: "Content-Disposition") }
        if mode == .wrongSourceMIME { headers["Content-Type"] = "application/octet-stream" }
        if mode != .unknownLength { headers["Content-Length"] = String(bytes.count + (mode == .truncated ? 20 : 0)) }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes.prefix(10))
        if mode == .waiting { return }
        client?.urlProtocol(self, didLoad: bytes.dropFirst(10))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// 本桩没有后台工作；URLSession 自行传播取消完成事件。
    override func stopLoading() {}
}
