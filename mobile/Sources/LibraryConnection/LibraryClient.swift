import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 登录成功后展示的书库摘要；不包含密码或 Cookie。
public struct LibraryAccount: Equatable, Sendable {
    public let server: URL
    public let username: String
    public let bookCount: Int

    /// 构造不含凭据的书库身份，离线模式可恢复最近连接的服务器与用户名。
    /// - Parameters:
    ///   - server: 已校验的书库地址。
    ///   - username: 账号名称。
    ///   - bookCount: 最近已知的可见书籍数量，离线未知时为零。
    public init(server: URL, username: String, bookCount: Int) {
        self.server = server
        self.username = username
        self.bookCount = bookCount
    }
}

/// 登录适配层的稳定错误，供界面展示；不包含服务端原始正文或凭据。
public enum LoginError: LocalizedError, Equatable {
    case invalidServer, missingCredentials, unsupportedLogin, rejected, invalidResponse
    case rateLimited, serverFailure

    /// 返回可向用户展示的英文错误说明。
    public var errorDescription: String? {
        switch self {
        case .invalidServer: return L10n.text("Enter an HTTPS server address without a query, fragment or embedded credentials.")
        case .missingCredentials: return L10n.text("Enter your username and password. Guest access is not a sign-in.")
        case .unsupportedLogin: return L10n.text("This server does not expose the standard sign-in form. SSO is not supported yet.")
        case .rejected: return L10n.text("Sign-in was not accepted. Check your credentials and whether password sign-in is enabled.")
        case .invalidResponse: return L10n.text("The server did not return a valid authenticated library response.")
        case .rateLimited: return L10n.text("Too many sign-in attempts. Wait a minute before trying again.")
        case .serverFailure: return L10n.text("The library server is unavailable. Try again later.")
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
    // Companion 端点独立要求 Basic，Cookie 不能代替。仅在本对象内存中保存，断开时清除。
    private var companionAuthorization: String?
    private var annotationCSRF: String?
    private var annotationSupportsGzip = false
    public var hasAuthenticatedSession: Bool {companionAuthorization != nil}

    public func librarySnapshot() async throws -> LibrarySnapshot {
        let value=try JSONDecoder().decode(LibrarySnapshot.self,from:await favoriteRequest(server.appendingPathComponent("api/mobile/v1/library-snapshot")))
        try value.validate()
        return value
    }

    /// 校验服务地址并创建不落盘的独立 Cookie 会话。
    /// - Parameter address: HTTPS 根地址，可包含反向代理路径前缀。
    /// - Throws: 地址不符合约束时抛出 LoginError.invalidServer。
    public convenience init(address: String) throws {
        try self.init(address: address, configuration: .ephemeral)
    }

    #if DEBUG
    /// 仅供 Debug 用户故事测试注入 HTTP 协议桩；Release 不包含此入口。
    /// - Parameters:
    ///   - address: 与测试响应匹配的 HTTPS 地址。
    ///   - testProtocol: 拦截请求的 URLProtocol 类型，不接触真实服务器。
    /// - Throws: 地址校验失败。
    public convenience init(address: String, testProtocol: URLProtocol.Type) throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [testProtocol]
        try self.init(address: address, configuration: configuration)
    }
    #endif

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
        // 书籍可能较大；单次无响应仍由请求超时控制，整本下载允许最多一小时。
        config.timeoutIntervalForResource = 3600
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
        annotationCSRF = token
        companionAuthorization = "Basic " + Data("\(name):\(password)".utf8).base64EncodedString()
        return LibraryAccount(server: server, username: name, bookCount: library.totalNotFiltered)
    }

    /// 读取当前账号的书库或搜索结果，使用原登录 Cookie，保持代理路径前缀。
    /// - Parameters:
    ///   - query: 书名或作者关键词，空字符串表示全部。
    ///   - offset: 已读取的记录数，必须非负。
    ///   - limit: 每页条数，范围为 1...100。
    /// - Returns: 服务端筛选后的分页结果；空书库或无匹配时 rows 为空。
    /// - Throws: 会话失效、协议、HTTP 或网络错误。
    public func books(query: String, offset: Int = 0, limit: Int = 30) async throws -> LibraryPage {
        guard offset >= 0, (1...100).contains(limit) else { throw LibraryReadError.invalidResponse }
        var url = URLComponents(url: server.appendingPathComponent("ajax/listbooks"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "limit", value: String(limit))]
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty { url.queryItems?.append(URLQueryItem(name: "search", value: search)) }
        let data = try await read(URLRequest(url: url.url!), image: false)
        guard let page = try? JSONDecoder().decode(LibraryPage.self, from: data),
              page.total >= 0, page.totalNotFiltered >= 0,
              page.rows.allSatisfy({ $0.id > 0 && UUID(uuidString: $0.uuid) != nil }) else {
            throw LibraryReadError.invalidResponse
        }
        return page
    }

    /// 读取书籍的真实格式与大小；使用 Companion 独立认证，并核对返回身份。
    /// - Parameter book: 当前列表选中的摘要。
    /// - Returns: 原生展示用详情，简介转为纯文本。
    /// - Throws: 会话失效、权限、书籍不存在或无效元数据错误。
    public func detail(for book: LibraryBook) async throws -> LibraryBookDetail {
        guard UUID(uuidString: book.uuid) != nil else { throw LibraryReadError.invalidResponse }
        guard let companionAuthorization else { throw LibraryReadError.sessionExpired }
        var request = URLRequest(url: server.appendingPathComponent("ajax/book").appendingPathComponent(book.uuid))
        request.setValue(companionAuthorization, forHTTPHeaderField: "Authorization")
        let data = try await read(request, image: false)
        guard let detail = try? JSONDecoder().decode(CompanionBook.self, from: data),
              detail.application_id == book.id, detail.uuid.lowercased() == book.uuid.lowercased(),
              detail.format_metadata.values.allSatisfy({ ($0.size ?? 0) >= 0 }) else { throw LibraryReadError.invalidResponse }
        let formats = Set(detail.formats.map { $0.uppercased() }).sorted().map { name in
            LibraryFormat(name: name, bytes: detail.format_metadata.first(where: { $0.key.uppercased() == name })?.value.size)
        }
        return LibraryBookDetail(book: book, description: BookDescription.plainText(detail.comments ?? ""),
                                 publishers: detail.publishers ?? [], formats: formats)
    }

    /// 在已认证会话内读取封面；不将 Cookie 交给默认 AsyncImage 会话。
    /// - Parameter bookID: 服务端正整数书籍标识。
    /// - Returns: 图片字节，由界面解码；不接受 HTML 登录页作为图片。
    /// - Throws: 认证、HTTP、格式或网络错误。
    public func cover(bookID: Int) async throws -> Data {
        guard bookID > 0 else { throw LibraryReadError.invalidResponse }
        return try await read(URLRequest(url: server.appendingPathComponent("cover/\(bookID)")), image: true)
    }

    /// 在当前 Cookie 会话中流式下载一种实际格式；调用方接管成功后的临时文件。
    /// - Parameters:
    ///   - book: 已选中的书籍，ID 必须为正。
    ///   - format: 详情返回的格式名称。
    ///   - progress: 会话队列上的字节进度回调，不保证在主线程。
    /// - Returns: 经过响应、文件头和长度检查的临时文件；调用方必须移动或删除。
    /// - Throws: 下载、认证、权限、文件系统或取消错误。
    public func download(book: LibraryBook, format: String,
                         progress: @escaping @Sendable (BookDownloadProgress) -> Void) async throws -> URL {
        guard book.id > 0, UUID(uuidString: book.uuid) != nil else { throw BookDownloadError.invalidFile }
        let name = try BookDownloadValidation.format(format)
        // PDF annotations bind to the original source bytes shared with the Web reader.
        let endpoint = ["PDF", "EPUB"].contains(name) ? "show" : "download"
        var request = URLRequest(url: server.appendingPathComponent("\(endpoint)/\(book.id)/\(name.lowercased())"))
        request.timeoutInterval = 60
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // 显式从当前会话取出与下载 URL 匹配的 Cookie，任务委托和自定义协议都使用同一认证请求。
        if let cookies = session.configuration.httpCookieStorage?.cookies(for: request.url!), !cookies.isEmpty {
            for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        let transfer = BookDownloadTransfer(requestURL: request.url!, loginURL: server.appendingPathComponent("login"),
                                            format: name, progress: progress)
        return try await transfer.run(session: session, request: request)
    }

    /// 读取受保护资源并区分会话过期与权限、网络错误。
    /// - Parameters:
    ///   - request: 适配层构造的当前 origin 请求。
    ///   - image: true 接受图片，false 只接受 JSON。
    /// - Returns: 通过状态码、最终路径及 MIME 校验的正文。
    /// - Throws: 重定向到登录页或 401 为 sessionExpired；其他问题保留各自语义。
    private func read(_ request: URLRequest, image: Bool) async throws -> Data {
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw LibraryReadError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path {
            throw LibraryReadError.sessionExpired
        }
        switch response.statusCode {
        case 403: throw LibraryReadError.forbidden
        case 404: throw LibraryReadError.missingBook
        case 429: throw LibraryReadError.rateLimited
        case 500...599: throw LoginError.serverFailure
        case 200: break
        default: throw LibraryReadError.invalidResponse
        }
        let mime = response.mimeType?.lowercased() ?? ""
        guard response.url?.path == request.url?.path,
              image ? mime.hasPrefix("image/") : mime == "application/json" else { throw LibraryReadError.invalidResponse }
        return data
    }

    /// 读取 category 域的 kind 书架；默认书库，服务端负责规则和账号权限，失败向调用方抛出。
    public func shelves(kind: LibraryShelf.Kind, category: LibraryCategory = .books) async throws -> [LibraryShelf] {
        let endpoint = kind == .shelf ? "shelfindex" : "magicshelfindex"
        let feed = try await shelfFeed(path: "opds/" + endpoint, offset: 0, category: category)
        // 现有服务端目录索引返回完整列表；忽略其重复分页链接。
        var seen = Set<Int>()
        return try feed.entries.map { entry in
            guard let link = entry.links.first(where: { $0.rel == "subsection" }),
                  let url = URL(string: link.href, relativeTo: server)?.absoluteURL,
                  LoginRedirectPolicy(server: server).allows(url),
                  let number = Int(url.lastPathComponent), number > 0,
                  url.path == server.appendingPathComponent("opds/\(kind.rawValue)/\(number)").path else {
                throw LibraryReadError.invalidResponse
            }
            return LibraryShelf(number: number, title: entry.title, kind: kind)
        }.filter { seen.insert($0.number).inserted }
    }

    /// 在 category 域读取 shelf，query 搜索全部分页，offset 指定首批位置；跨域请求由服务端拒绝。
    public func shelfBooks(_ shelf: LibraryShelf, query: String = "", offset: Int = 0, category: LibraryCategory = .books) async throws -> LibraryShelfPage {
        guard shelf.number > 0, offset >= 0 else { throw LibraryReadError.invalidResponse }
        let path = "opds/\(shelf.kind.rawValue)/\(shelf.number)"
        var cursor = offset
        var matches: [LibraryBook] = []
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            try Task.checkCancellation()
            let feed = try await shelfFeed(path: path, offset: cursor, category: category)
            for entry in feed.entries {
                let uuid = entry.identifier.replacingOccurrences(of: "urn:uuid:", with: "")
                guard UUID(uuidString: uuid) != nil else { throw LibraryReadError.invalidResponse }
                let links = entry.links.compactMap { link -> URL? in
                    guard let url = URL(string: link.href, relativeTo: server)?.absoluteURL,
                          LoginRedirectPolicy(server: server).allows(url) else { return nil }
                    return url
                }
                let prefix = server.appendingPathComponent("opds").path + "/"
                var number: Int?
                for link in links where link.path.hasPrefix(prefix) {
                    let parts = String(link.path.dropFirst(prefix.count)).split(separator: "/")
                    if parts.count >= 2, ["cover", "download"].contains(String(parts[0])), let id = Int(parts[1]), id > 0 { number = id; break }
                }
                // 无封面、无文件的书目仍可存在，用 Companion 查回数字身份。
                if number == nil {
                    guard let companionAuthorization else { throw LibraryReadError.sessionExpired }
                    var request = URLRequest(url: server.appendingPathComponent("ajax/book").appendingPathComponent(uuid))
                    request.setValue(companionAuthorization, forHTTPHeaderField: "Authorization")
                    let data = try await read(request, image: false)
                    let detail = try JSONDecoder().decode(CompanionBook.self, from: data)
                    guard detail.uuid.lowercased() == uuid.lowercased(), detail.application_id > 0 else { throw LibraryReadError.invalidResponse }
                    number = detail.application_id
                }
                let authors = entry.authors.joined(separator: " & ")
                if search.isEmpty || (entry.title + " " + authors).localizedCaseInsensitiveContains(search) {
                    matches.append(LibraryBook(id: number!, uuid: uuid, title: entry.title, authors: authors, series: nil, series_index: nil))
                }
            }
            var nextOffset: Int?
            if let href = feed.next {
                guard let url = URL(string: href, relativeTo: server)?.absoluteURL,
                      LoginRedirectPolicy(server: server).allows(url), url.path == server.appendingPathComponent(path).path,
                      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let text = items.first(where: { $0.name == "offset" })?.value,
                      let next = Int(text), next > cursor else { throw LibraryReadError.invalidResponse }
                nextOffset = next
            }
            if search.isEmpty || !matches.isEmpty || nextOffset == nil {
                return LibraryShelfPage(books: matches, nextOffset: nextOffset)
            }
            cursor = nextOffset!
        }
    }

    /// 以已认证 OPDS 请求 path 的 offset 分页和 category 域；返回解码目录，协议或权限异常抛出。
    private func shelfFeed(path: String, offset: Int, category: LibraryCategory) async throws -> ShelfFeed {
        guard let companionAuthorization else { throw LibraryReadError.sessionExpired }
        var components = URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "library", value: category.rawValue)]
        var request = URLRequest(url: components.url!)
        request.setValue(companionAuthorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw LibraryReadError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path { throw LibraryReadError.sessionExpired }
        switch response.statusCode {
        case 200: break
        case 403: throw LibraryReadError.forbidden
        case 404: throw LibraryReadError.missingBook
        case 429: throw LibraryReadError.rateLimited
        case 500...599: throw LoginError.serverFailure
        default: throw LibraryReadError.invalidResponse
        }
        guard response.url?.path == components.path,
              ["application/atom+xml", "application/xml", "text/xml"].contains(response.mimeType?.lowercased() ?? "") else { throw LibraryReadError.invalidResponse }
        return try ShelfFeed.decode(data)
    }

    public func epubHighlightDocument(bookID: Int) async throws -> EPUBHighlightDocument {
        try JSONDecoder().decode(EPUBHighlightDocument.self, from: await annotationRequest(path: "books/\(bookID)/epub", timeout: 12))
    }
    public func epubHighlights(bookID: Int, version: String) async throws -> EPUBHighlightSnapshot {
        try validateEPUBSnapshot(JSONDecoder().decode(EPUBHighlightSnapshot.self, from: await annotationRequest(path: "books/\(bookID)/epub/\(version)/highlights", timeout: 12)), version: version)
    }
    public func saveEPUBHighlights(bookID: Int, version: String, upload: EPUBHighlightUpload) async throws -> EPUBHighlightSnapshot {
        try validateEPUBSnapshot(JSONDecoder().decode(EPUBHighlightSnapshot.self, from: await annotationRequest(path: "books/\(bookID)/epub/\(version)/highlights", body: JSONEncoder().encode(upload), timeout: 12)), version: version)
    }
    private func validateEPUBSnapshot(_ value: EPUBHighlightSnapshot, version: String) throws -> EPUBHighlightSnapshot {
        guard value.file_version == version, value.revision >= 0, value.items.count <= 2000, value.items.allSatisfy(\.isValid), Set(value.items.map(\.id)).count == value.items.count else { throw EPUBHighlightError.invalidResponse }
        return value
    }
    public func annotationDocument(bookID: Int) async throws -> PDFAnnotationDocument {
        try JSONDecoder().decode(PDFAnnotationDocument.self, from: await annotationRequest(path: "books/\(bookID)/pdf"))
    }
    public func annotationIndex(bookID: Int, version: String) async throws -> PDFAnnotationIndex {
        try JSONDecoder().decode(PDFAnnotationIndex.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/pages"))
    }
    public func annotationPage(bookID: Int, version: String, page: Int) async throws -> PDFAnnotationEnvelope {
        try JSONDecoder().decode(PDFAnnotationEnvelope.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/pages/\(page)"))
    }
    public func saveAnnotation(bookID: Int, version: String, page: Int, upload: PDFAnnotationUpload) async throws -> PDFAnnotationEnvelope {
        let body = try JSONEncoder().encode(upload)
        return try JSONDecoder().decode(PDFAnnotationEnvelope.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/pages/\(page)", body: body))
    }
    public func saveWebAnnotation(bookID: Int, version: String, page: Int, upload: PDFWebUpload) async throws -> PDFWebEnvelope {
        try JSONDecoder().decode(PDFWebEnvelope.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/web-pages/\(page)", body: JSONEncoder().encode(upload)))
    }
    public func webAnnotationIndex(bookID: Int, version: String) async throws -> PDFAnnotationIndex {
        try JSONDecoder().decode(PDFAnnotationIndex.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/web-pages"))
    }
    public func webAnnotationPage(bookID: Int, version: String, page: Int) async throws -> PDFWebEnvelope {
        let value = try JSONDecoder().decode(PDFWebEnvelope.self, from: await annotationRequest(path: "books/\(bookID)/pdf/\(version)/web-pages/\(page)"))
        guard value.file_version == version, value.page == page, value.revision >= 0,
              value.items.allSatisfy({ ["note","highlight","underline"].contains($0.kind) && $0.rects.allSatisfy({ $0.count == 4 && $0.allSatisfy(\.isFinite) }) }) else { throw PDFAnnotationError.invalidResponse }
        return value
    }
    /// 调用 path 批注端点；body 为不可变上传，timeout 为秒，refreshed 防止令牌刷新无限重试。
    /// 返回经过身份和 JSON 类型验证的数据；401、冲突或格式错误抛出明确异常。
    private func annotationRequest(path: String, body: Data? = nil, timeout: TimeInterval = 60, refreshed: Bool = false) async throws -> Data {
        var request = URLRequest(url: server.appendingPathComponent("api/annotations/v1/" + path))
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            guard let annotationCSRF else { throw LibraryReadError.sessionExpired }
            request.httpMethod = "PUT"; request.httpBody = body
            if annotationSupportsGzip, path.contains("/pdf/"), body.count >= 32_768 {
                let compressed = try await Task.detached(priority:.utility) { try AnnotationCompression.gzip(body) }.value
                if compressed.count < body.count {
                    request.httpBody = compressed
                    request.setValue("gzip",forHTTPHeaderField:"Content-Encoding")
                }
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(annotationCSRF, forHTTPHeaderField: "X-CSRFToken")
            request.setValue(server.appendingPathComponent("login").absoluteString, forHTTPHeaderField: "Referer")
        }
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw PDFAnnotationError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path { throw LibraryReadError.sessionExpired }
        if response.statusCode == 400, body != nil, !refreshed {
            let parts=path.split(separator:"/")
            if parts.count >= 3, parts[0] == "books", ["pdf","epub"].contains(String(parts[2])) {
                _=try await annotationRequest(path:parts.prefix(3).joined(separator:"/"),timeout:timeout)
                return try await annotationRequest(path:path,body:body,timeout:timeout,refreshed:true)
            }
        }
        if response.statusCode == 409 {
            struct Failure: Decodable { let error: String; let revision: Int? }
            let error = try JSONDecoder().decode(Failure.self, from: data)
            if error.error == "epub_version_changed" { throw EPUBHighlightError.differentFile }
            if error.error == "pdf_version_changed" { throw PDFAnnotationError.differentPDF }
            throw PDFAnnotationError.conflict(error.revision ?? 0)
        }
        guard response.statusCode == 200, response.url?.path == request.url?.path,
              response.mimeType == "application/json" else { throw PDFAnnotationError.invalidResponse }
        struct Token: Decodable { let csrf_token:String?; let request_encodings:[String]? }
        if let capability=try? JSONDecoder().decode(Token.self,from:data) {
            if let token=capability.csrf_token,!token.isEmpty { annotationCSRF=token }
            if let encodings=capability.request_encodings { annotationSupportsGzip=encodings.contains("gzip") }
        }
        return data
    }

    public func readingSummary(bookID: Int) async throws -> ReadingSummary {
        let value = try JSONDecoder().decode(ReadingSummary.self, from: await readingRequest(bookID:bookID,format:nil))
        guard value.formats.allSatisfy({ $0.isValid && $0.book_uuid == value.book_uuid }),
              value.latest.map({ $0.isValid && $0.book_uuid == value.book_uuid && value.formats.contains($0) }) ?? true else { throw LibraryReadError.invalidResponse }
        return value
    }
    public func readingPosition(bookID: Int, format: String) async throws -> ReadingSnapshot {
        let value = try JSONDecoder().decode(ReadingSnapshot.self, from: await readingRequest(bookID:bookID,format:format))
        guard value.isValid, value.format == format else { throw LibraryReadError.invalidResponse }
        return value
    }
    public func saveReadingPosition(bookID: Int, format: String, upload: ReadingUpload) async throws -> ReadingSnapshot {
        let value = try JSONDecoder().decode(ReadingSnapshot.self, from: await readingRequest(bookID:bookID,format:format,body:JSONEncoder().encode(upload)))
        guard value.isValid, value.format == format, value.file_version == upload.file_version else { throw LibraryReadError.invalidResponse }
        return value
    }
    private func readingRequest(bookID: Int, format: String?, body: Data? = nil, refreshed: Bool = false) async throws -> Data {
        if let format, !["PDF","EPUB"].contains(format) { throw LibraryReadError.invalidResponse }
        var request = URLRequest(url: server.appendingPathComponent("api/mobile/v1/books/\(bookID)/reading" + (format.map { "/" + $0 } ?? "")))
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        if let body {
            guard let annotationCSRF else { throw LibraryReadError.sessionExpired }
            request.httpMethod="PUT"; request.httpBody=body
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.setValue(annotationCSRF,forHTTPHeaderField:"X-CSRFToken")
            request.setValue(server.appendingPathComponent("login").absoluteString,forHTTPHeaderField:"Referer")
        }
        let (data, raw) = try await session.data(for:request)
        guard let response=raw as? HTTPURLResponse else { throw LibraryReadError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path { throw LibraryReadError.sessionExpired }
        if response.statusCode == 403 { throw LibraryReadError.forbidden }
        if response.statusCode == 404 { throw LibraryReadError.missingBook }
        if response.statusCode == 400, body != nil, !refreshed {
            _=try await readingRequest(bookID:bookID,format:format)
            return try await readingRequest(bookID:bookID,format:format,body:body,refreshed:true)
        }
        if response.statusCode == 409 {
            struct Failure: Decodable { let error:String; let current:ReadingSnapshot? }
            let failure=try JSONDecoder().decode(Failure.self,from:data)
            if failure.error == "file_changed" { throw ReadingSyncError.differentFile }
            if let current=failure.current, current.isValid { throw ReadingSyncError.conflict(current) }
        }
        guard response.statusCode == 200, response.url?.path == request.url?.path, response.mimeType == "application/json" else { throw LibraryReadError.invalidResponse }
        struct Token: Decodable { let csrf_token: String? }
        if let token=(try? JSONDecoder().decode(Token.self,from:data))?.csrf_token, !token.isEmpty { annotationCSRF=token }
        return data
    }

    /// Explicit state makes retries safe: a repeated save cannot toggle a favorite off.
    /// 读取服务端已启用的资料分类与权限，返回经过标识和计数验证的能力快照。
    public func libraryCategories() async throws -> LibraryCategories {
        let value=try JSONDecoder().decode(LibraryCategories.self,from:await favoriteRequest(server.appendingPathComponent("api/mobile/v1/libraries")))
        guard value.categories.first?.id == .books,
              Set(value.categories.map(\.id)).count == value.categories.count,
              value.categories.allSatisfy({$0.count >= 0}) else { throw LibraryReadError.invalidResponse }
        if let token=value.csrf_token,!token.isEmpty { annotationCSRF=token }
        return value
    }

    /// 在 category 范围内按最近阅读降序搜索 query；offset、limit 控制服务端权限过滤后的分页。
    public func categoryBooks(_ category: LibraryCategory, query: String = "", offset: Int = 0, limit: Int = 30) async throws -> LibraryPage {
        guard offset >= 0,(1...100).contains(limit) else { throw LibraryReadError.invalidResponse }
        var url=URLComponents(url:server.appendingPathComponent("api/mobile/v1/libraries/\(category.rawValue)/books"),resolvingAgainstBaseURL:false)!
        url.queryItems=[URLQueryItem(name:"search",value:query),URLQueryItem(name:"offset",value:String(offset)),URLQueryItem(name:"limit",value:String(limit)),URLQueryItem(name:"sort",value:"recentread")]
        let page=try JSONDecoder().decode(LibraryPage.self,from:await favoriteRequest(url.url!))
        guard page.total >= 0,page.totalNotFiltered >= page.total,page.rows.count <= limit,
              page.rows.allSatisfy({$0.id > 0 && UUID(uuidString:$0.uuid) != nil}) else {throw LibraryReadError.invalidResponse}
        return page
    }

    /// 上报 book 的进入或退出访问，复用服务器账号记录；返回服务端确认的 UTC 时间。
    /// - Parameter book: 当前资料的 ID 与 UUID 快照，用于拒绝已被替换的书籍。
    /// - Returns: 服务端已持久化的访问时间，与设备时钟无关。
    /// - Throws: 网络、认证、权限、书籍身份变化或无效响应错误。
    @discardableResult
    public func recordBookAccess(_ book: LibraryBook) async throws -> Date {
        /// 访问接口的固定响应；令牌仅保存在当前认证客户端的内存中。
        struct Access: Decodable { let book_uuid: String; let accessed_at: Double?; let csrf_token: String? }
        guard UUID(uuidString:book.uuid) != nil else {throw LibraryReadError.invalidResponse}
        let url=server.appendingPathComponent("api/mobile/v1/books/\(book.id)/access")
        let before=try JSONDecoder().decode(Access.self,from:await favoriteRequest(url))
        guard before.book_uuid.lowercased() == book.uuid.lowercased(),let token=before.csrf_token,!token.isEmpty else {throw LibraryReadError.invalidResponse}
        annotationCSRF=token
        let body=try JSONEncoder().encode(["book_uuid":before.book_uuid])
        let saved=try JSONDecoder().decode(Access.self,from:await favoriteRequest(url,body:body))
        guard saved.book_uuid.lowercased() == book.uuid.lowercased(),let timestamp=saved.accessed_at,timestamp.isFinite else {throw LibraryReadError.invalidResponse}
        return Date(timeIntervalSince1970:timestamp)
    }

    /// 获取 bookID 的分类；传 category 时先刷新令牌，再提交明确的目标类别。
    public func bookCategory(bookID: Int, category: LibraryCategory? = nil) async throws -> LibraryCategoryAssignment {
        if category != nil { _=try await libraryCategories() }
        let body=try category.map { try JSONEncoder().encode(["category":$0.rawValue]) }
        let value=try JSONDecoder().decode(LibraryCategoryAssignment.self,from:await favoriteRequest(server.appendingPathComponent("api/mobile/v1/books/\(bookID)/category"),body:body))
        guard value.book_id == bookID else {throw LibraryReadError.invalidResponse}
        return value
    }

    public func favorite(bookID: Int) async throws -> Bool {
        try await favoriteState(bookID: bookID, value: nil)
    }

    public func setFavorite(bookID: Int, favorite: Bool) async throws -> Bool {
        try await favoriteState(bookID: bookID, value: favorite)
    }
    public func setFavorite(book:LibraryBook,favorite:Bool) async throws {
        struct Request:Encodable {let favorite:Bool;let book_uuid:String}
        _ = try await favoriteRequest(server.appendingPathComponent("api/mobile/v1/books/\(book.id)/favorite"),body:JSONEncoder().encode(Request(favorite:favorite,book_uuid:book.uuid)))
    }

    /// 返回 category 域内匹配 query 的收藏，offset/limit 控制分页；默认书库，服务端再次核对域和权限。
    public func favoriteBooks(query: String = "", offset: Int = 0, limit: Int = 30, category: LibraryCategory = .books) async throws -> LibraryPage {
        guard offset >= 0, (1...100).contains(limit) else { throw LibraryReadError.invalidResponse }
        var url = URLComponents(url: server.appendingPathComponent("api/mobile/v1/favorites"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "search", value: query), URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "library", value: category.rawValue)]
        let page = try JSONDecoder().decode(LibraryPage.self, from: await favoriteRequest(url.url!))
        guard page.total >= 0, page.totalNotFiltered >= page.total, page.rows.count <= limit else { throw LibraryReadError.invalidResponse }
        return page
    }

    private func favoriteState(bookID: Int, value: Bool?) async throws -> Bool {
        struct State: Decodable { let book_id: Int; let favorite: Bool }
        let body = try value.map { try JSONEncoder().encode(["favorite": $0]) }
        let url = server.appendingPathComponent("api/mobile/v1/books/\(bookID)/favorite")
        let state = try JSONDecoder().decode(State.self, from: await favoriteRequest(url, body: body))
        guard state.book_id == bookID else { throw LibraryReadError.invalidResponse }
        return state.favorite
    }

    private func favoriteRequest(_ url: URL, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            guard let annotationCSRF else { throw LibraryReadError.sessionExpired }
            request.httpMethod = "PUT"; request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(annotationCSRF, forHTTPHeaderField: "X-CSRFToken")
            request.setValue(server.appendingPathComponent("login").absoluteString, forHTTPHeaderField: "Referer")
        }
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse else { throw LibraryReadError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path { throw LibraryReadError.sessionExpired }
        if response.statusCode == 403 { throw LibraryReadError.forbidden }
        if response.statusCode == 404 { throw LibraryReadError.missingBook }
        if response.statusCode == 429 { throw LibraryReadError.rateLimited }
        guard response.statusCode == 200, response.url?.path == url.path, response.mimeType == "application/json" else { throw LibraryReadError.invalidResponse }
        return data
    }

    public func conversionCapability(bookID: Int) async throws -> ConversionCapability {
        let value = try JSONDecoder().decode(ConversionCapability.self, from: await conversionRequest(path:"books/\(bookID)/conversion"))
        guard value.book_id == bookID else { throw LibraryReadError.invalidResponse }
        return value
    }
    public func conversionQueue() async throws -> ConversionQueue {
        let value = try JSONDecoder().decode(ConversionQueue.self, from: await conversionRequest(path:"conversions"))
        guard value.queue.queued >= 0, value.queue.running >= 0,
              value.jobs.allSatisfy({ UUID(uuidString:$0.id) != nil && $0.progress.isFinite && (0...1).contains($0.progress) }) else { throw LibraryReadError.invalidResponse }
        return value
    }
    public func convert(bookID: Int, request: ConversionRequest) async throws -> ConversionJob {
        let value = try JSONDecoder().decode(ConversionJob.self, from: await conversionRequest(path:"books/\(bookID)/conversions",body:JSONEncoder().encode(request)))
        guard value.book_id == bookID, UUID(uuidString:value.id) != nil, value.source == request.source, value.target == request.target,
              value.progress.isFinite, (0...1).contains(value.progress) else { throw LibraryReadError.invalidResponse }
        return value
    }
    private func conversionRequest(path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: server.appendingPathComponent("api/mobile/v1/" + path))
        request.setValue("application/json", forHTTPHeaderField:"Accept")
        if let body {
            guard let annotationCSRF else { throw LibraryReadError.sessionExpired }
            request.httpMethod = "POST"; request.httpBody = body
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.setValue(annotationCSRF,forHTTPHeaderField:"X-CSRFToken")
            request.setValue(server.appendingPathComponent("login").absoluteString,forHTTPHeaderField:"Referer")
        }
        let (data, raw) = try await session.data(for:request)
        guard let response = raw as? HTTPURLResponse else { throw LibraryReadError.invalidResponse }
        if response.statusCode == 401 || response.url?.path == server.appendingPathComponent("login").path { throw LibraryReadError.sessionExpired }
        if response.statusCode == 403 { throw LibraryReadError.forbidden }
        if response.statusCode == 409 { throw ConversionError.conflict }
        if response.statusCode == 503 || response.statusCode == 404 { throw ConversionError.unavailable }
        if response.statusCode == 400 { throw ConversionError.invalidRequest }
        guard [200,202].contains(response.statusCode), response.url?.path == request.url?.path, response.mimeType == "application/json" else { throw LibraryReadError.invalidResponse }
        return data
    }

    #if DEBUG
    public func experienceReaderHTML(bookID: Int) async throws -> Data {
        let request = URLRequest(url: server.appendingPathComponent("read/\(bookID)/pdf"))
        let (data, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse, response.statusCode == 200,
              response.url?.path == request.url?.path, response.mimeType == "text/html" else { throw LibraryReadError.invalidResponse }
        return data
    }
    public func experiencePDFHeaders(bookID: Int) async throws -> [String: String] {
        var request = URLRequest(url: server.appendingPathComponent("show/\(bookID)/pdf")); request.httpMethod = "HEAD"
        let (_, raw) = try await session.data(for: request)
        guard let response = raw as? HTTPURLResponse, response.statusCode == 200 else { throw LibraryReadError.invalidResponse }
        return ["contentType": response.mimeType ?? "", "disposition": response.value(forHTTPHeaderField: "Content-Disposition") ?? ""]
    }
    #endif

    /// 清空本会话 Cookie 并取消请求；只清理当前客户端，不请求服务端 /logout。
    public func disconnect() {
        companionAuthorization = nil
        annotationCSRF = nil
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
