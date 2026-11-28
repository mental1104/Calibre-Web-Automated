import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 登录成功后展示的书库摘要；不包含密码或 Cookie。
public struct LibraryAccount: Equatable {
    public let server: URL
    public let username: String
    public let bookCount: Int
}

/// 登录适配层的稳定错误，供界面展示；不包含服务端原始正文或凭据。
public enum LoginError: LocalizedError, Equatable {
    case invalidServer, missingCredentials, unsupportedLogin, rejected, invalidResponse
    case rateLimited, serverFailure

    /// 返回可向用户展示的英文错误说明。
    public var errorDescription: String? {
        switch self {
        case .invalidServer: return "Enter an HTTPS server address without a query, fragment or embedded credentials."
        case .missingCredentials: return "Enter your username and password. Guest access is not a sign-in."
        case .unsupportedLogin: return "This server does not expose the standard sign-in form. SSO is not supported yet."
        case .rejected: return "Sign-in was not accepted. Check your credentials and whether password sign-in is enabled."
        case .invalidResponse: return "The server did not return a valid authenticated library response."
        case .rateLimited: return "Too many sign-in attempts. Wait a minute before trying again."
        case .serverFailure: return "The library server is unavailable. Try again later."
        }
    }
}

/// 限制登录请求仅在用户选择的 HTTPS origin 内重定向，阻止向其他站点提交凭据。
final class LoginRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let server: URL

    /// 保存不可变的 origin；server 必须是已经校验的 HTTPS 地址。
    init(server: URL) { self.server = server }

    /// 判断重定向是否仍属于原 HTTPS origin。
    /// - Parameter url: 服务端提出的新地址。
    /// - Returns: 协议、主机及有效端口均一致时为 true。
    func allows(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == server.host?.lowercased()
            && (url.port ?? 443) == (server.port ?? 443)
            && url.user == nil && url.password == nil
    }

    /// 放行同 origin 重定向；其他跳转返回原始 3xx，交由适配层报告不支持。
    /// - Parameters:
    ///   - session: 发起请求的临时会话。
    ///   - task: 当前登录或书库探测任务。
    ///   - response: 引发跳转的 HTTP 响应。
    ///   - request: 系统准备发出的重定向请求。
    ///   - completionHandler: 必须调用一次；nil 表示禁止跟随。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(allows) == true ? request : nil)
    }
}

/// 将 CWA 的 CSRF 表单登录适配为一次异步操作；Cookie 仅保存在此对象的临时会话中。
/// 每次登录使用新对象；未来替换服务端时，界面不必了解表单及探测接口。
public final class LibraryClient {
    private let server: URL
    private let session: URLSession

    /// 校验服务地址并创建不落盘的独立 Cookie 会话。
    /// - Parameter address: HTTPS 根地址，可包含反向代理路径前缀。
    /// - Throws: 地址不符合约束时抛出 LoginError.invalidServer。
    public convenience init(address: String) throws {
        try self.init(address: address, configuration: .ephemeral)
    }

    /// 测试入口，允许注入 URLProtocol；生产入口固定使用 ephemeral 配置。
    /// - Parameters:
    ///   - address: HTTPS 根地址，可包含反向代理路径前缀。
    ///   - configuration: 测试专用配置，调用方必须提供独立的 ephemeral 会话。
    /// - Throws: 地址不符合约束时抛出 LoginError.invalidServer。
    init(address: String, configuration: URLSessionConfiguration) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { throw LoginError.invalidServer }
        parts.scheme = "https"
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw LoginError.invalidServer }
        server = url
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        session = URLSession(configuration: config, delegate: LoginRedirectPolicy(server: url), delegateQueue: nil)
    }

    /// 对象释放时终止连接，避免 URLSession 持有 delegate 而延长会话生命周期。
    deinit { session.invalidateAndCancel() }

    /// 完成获取 CSRF、提交账号密码及受保护资源探测；只有全部通过才返回成功。
    /// - Parameters:
    ///   - username: 标准 CWA 账号，首尾空白会移除，Guest 不作为已登录用户接受。
    ///   - password: 原样提交，不修剪空白，也不持久化。
    /// - Returns: 已验证的书库摘要；会话由本对象继续持有。
    /// - Throws: LoginError 表示协议或认证失败；网络及取消错误按原样传播。
    public func signIn(username: String, password: String) async throws -> LibraryAccount {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty, name.lowercased() != "guest" else {
            throw LoginError.missingCredentials
        }
        let loginURL = server.appendingPathComponent("login")
        let (html, _) = try await send(URLRequest(url: loginURL))
        let token = try Self.csrfToken(in: html)

        // 令牌和 Cookie 必须来自同一会话；不请求 remember_me，密码仅用于本次表单。
        let fields = [("username", name), ("password", password), ("csrf_token", token)]
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = fields.map { key, value in
            key + "=" + value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&")
        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(loginURL.absoluteString, forHTTPHeaderField: "Referer")
        let (_, posted) = try await send(request)
        guard posted.url?.path != loginURL.path else { throw LoginError.rejected }

        // 此接口使用 user_login_required；匿名访问会回到 HTML 登录页，不能仅检查 200。
        var probe = URLComponents(url: server.appendingPathComponent("ajax/listbooks"), resolvingAgainstBaseURL: false)!
        probe.queryItems = [URLQueryItem(name: "limit", value: "1"), URLQueryItem(name: "offset", value: "0")]
        var check = URLRequest(url: probe.url!)
        check.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(check)
        guard response.url?.path == probe.path,
              response.mimeType?.lowercased() == "application/json",
              let library = try? JSONDecoder().decode(LibraryProbe.self, from: data),
              library.total >= 0, library.totalNotFiltered >= 0 else { throw LoginError.invalidResponse }
        return LibraryAccount(server: server, username: name, bookCount: library.totalNotFiltered)
    }

    /// 清空本会话 Cookie 并取消请求；只清理当前客户端，不请求服务端 /logout。
    public func disconnect() {
        session.configuration.httpCookieStorage?.removeCookies(since: .distantPast)
        session.invalidateAndCancel()
    }

    /// 发送请求并统一分类 HTTP 错误；不返回错误正文，避免泄露表单或账户信息。
    /// - Parameter request: 仅指向当前书库 origin 的请求。
    /// - Returns: 响应正文及成功的 HTTP 响应。
    /// - Throws: 网络错误、取消错误或按状态码分类的 LoginError。
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw LoginError.invalidResponse }
        switch response.statusCode {
        case 200..<300: return (data, response)
        case 300..<400: throw LoginError.unsupportedLogin
        case 401, 403: throw LoginError.rejected
        case 429: throw LoginError.rateLimited
        case 500...599: throw LoginError.serverFailure
        default: throw LoginError.invalidResponse
        }
    }

    /// 从上游登录表单读取 CSRF；兼容 input 属性顺序及单双引号，不解释其他 HTML。
    /// - Parameter data: GET /login 的 UTF-8 HTML。
    /// - Returns: 可原样回传的非空 CSRF 值。
    /// - Throws: 表单缺失或改变时抛出 unsupportedLogin，且不发送密码。
    private static func csrfToken(in data: Data) throws -> String {
        guard let html = String(data: data, encoding: .utf8) else { throw LoginError.unsupportedLogin }
        let inputs = try NSRegularExpression(pattern: "<input\\b[^>]*>", options: [.caseInsensitive])
        let attribute = try NSRegularExpression(pattern: "\\b(name|value)\\s*=\\s*([\"'])(.*?)\\2", options: [.caseInsensitive])
        for input in inputs.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            let tag = (html as NSString).substring(with: input.range)
            var values: [String: String] = [:]
            for match in attribute.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                values[(tag as NSString).substring(with: match.range(at: 1)).lowercased()] =
                    (tag as NSString).substring(with: match.range(at: 3))
            }
            if values["name"] == "csrf_token", let value = values["value"], !value.isEmpty { return value }
        }
        throw LoginError.unsupportedLogin
    }
}

/// 仅解码探测所需字段；rows 必须存在且为对象数组，空书库同样可以登录。
private struct LibraryProbe: Decodable {
    let total: Int
    let totalNotFiltered: Int
    let rows: [BookProbe]
}

/// 不读取书籍正文或元数据，避免登录与书目结构耦合。
private struct BookProbe: Decodable {}
