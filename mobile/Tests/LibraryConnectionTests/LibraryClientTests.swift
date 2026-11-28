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

    /// 安装成功的表单阶段，让单个场景专注于最终探测响应。
    /// - Parameters:
    ///   - probe: 书库探测返回的正文。
    ///   - type: 探测响应的 Content-Type，默认 JSON。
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
}

/// 测试用 HTTP 响应，URL 可模拟系统完成同 origin 重定向后的最终位置。
private struct StubReply {
    let url: URL
    var status = 200
    let body: String
    var type = "application/json"
}

/// 拦截当前测试会话的请求，不接触真实账号或外部网络；测试按 XCTest 默认串行运行。
private final class StubProtocol: URLProtocol {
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
