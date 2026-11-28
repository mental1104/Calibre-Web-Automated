#if DEBUG
import Foundation

/// 仅 Debug UI 测试启用的 HTTP 响应桩，运行真实登录与书库适配路径，不连接生产库。
final class LibraryUITestProtocol: URLProtocol {
    /// 接管测试会话全部请求，确保错误 URL 也不会意外联网。
    /// - Parameter request: 测试客户端请求。
    /// - Returns: 始终为 true。
    override class func canInit(with request: URLRequest) -> Bool { true }
    /// 保留原始请求参数和请求正文流。
    /// - Parameter request: 待处理请求。
    /// - Returns: 原始请求。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// 根据真实端点路径返回确定性书目；expire 搜索模拟会话过期。
    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        if path == "/login" {
            if request.httpMethod == "POST" {
                respond(url: URL(string: "https://library.example/")!, body: "", type: "text/html")
            } else { respond(url: url, body: "<input name='csrf_token' value='fixture-token'>", type: "text/html") }
        } else if path == "/ajax/listbooks" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let search = query.first(where: { $0.name == "search" })?.value ?? ""
            if search == "expire" { respond(url: url, body: "{}", status: 401); return }
            let empty = ProcessInfo.processInfo.arguments.contains("--ui-empty-library")
            let all = empty ? [] : Self.records
            let matching = all.filter { search.isEmpty || ($0.title + " " + $0.author).localizedCaseInsensitiveContains(search) }
            let offset = Int(query.first(where: { $0.name == "offset" })?.value ?? "0") ?? 0
            let limit = min(2, Int(query.first(where: { $0.name == "limit" })?.value ?? "2") ?? 2)
            let rows = matching.dropFirst(max(0, offset)).prefix(max(0, limit)).map { item in
                "{\"id\":\(item.id),\"uuid\":\"\(item.uuid)\",\"title\":\"\(item.title)\",\"authors\":\"\(item.author)\",\"series\":\"Example Series\",\"series_index\":\"1.0\"}"
            }
            respond(url: url, body: "{\"total\":\(matching.count),\"totalNotFiltered\":\(all.count),\"rows\":[\(rows.joined(separator: ","))]}")
        } else if path.hasPrefix("/ajax/book/"), let record = Self.records.first(where: { path.hasSuffix($0.uuid) }) {
            respond(url: url, body: "{\"application_id\":\(record.id),\"uuid\":\"\(record.uuid)\",\"comments\":\"<p>A journey through the stars.</p>\",\"publishers\":[\"Example Press\"],\"formats\":[\"EPUB\",\"PDF\"],\"format_metadata\":{\"EPUB\":{\"size\":2048},\"PDF\":{\"size\":4096}}}")
        } else if path.hasPrefix("/cover/") {
            // 透明小图仅用于确认认证封面通路，不依赖外部图片服务。
            let bytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
            deliver(url: url, data: bytes, type: "image/png", status: 200)
        } else { respond(url: url, body: "{}", status: 404) }
    }

    /// 将固定 JSON 或 HTML 文本交给协议客户端。
    /// - Parameters:
    ///   - url: 最终响应地址，用于模拟登录后位置。
    ///   - body: 不含用户数据的固定响应。
    ///   - type: 响应 MIME，默认 JSON。
    ///   - status: HTTP 状态，默认成功。
    private func respond(url: URL, body: String, type: String = "application/json", status: Int = 200) {
        deliver(url: url, data: Data(body.utf8), type: type, status: status)
    }

    /// 发送完整同步响应，不缓存任何测试数据。
    /// - Parameters:
    ///   - url: 最终响应地址。
    ///   - data: 响应正文。
    ///   - type: 响应 MIME。
    ///   - status: HTTP 状态码。
    private func deliver(url: URL, data: Data, type: String, status: Int) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    /// 同步响应无后台任务需要停止。
    override func stopLoading() {}

    /// 三本虚构书籍，用于分页、作者搜索与详情选择。
    private static let records: [(id: Int, uuid: String, title: String, author: String)] = [
        (1, "11111111-1111-4111-8111-111111111111", "Orbit Atlas", "Ada Example"),
        (2, "22222222-2222-4222-8222-222222222222", "Quiet Rivers", "Lin Chen"),
        (3, "33333333-3333-4333-8333-333333333333", "Distant Worlds", "Ada Example")
    ]
}
#endif
