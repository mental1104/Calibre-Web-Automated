#if DEBUG
import Foundation
import UIKit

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
        if ProcessInfo.processInfo.arguments.contains("--ui-offline-only") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let path = url.path
        if path.hasPrefix("/opds/") {
            let body: String
            if path == "/opds/shelfindex" {
                body = "<entry><title>Reading shelf</title><id>/opds/shelf/1</id><link rel='subsection' href='/opds/shelf/1'/></entry>"
            } else if path == "/opds/magicshelfindex" {
                body = "<entry><title>✨ Recently added</title><id>/opds/magicshelf/2</id><link rel='subsection' href='/opds/magicshelf/2'/></entry>"
            } else {
                body = "<entry><title>Orbit Atlas</title><id>urn:uuid:11111111-1111-4111-8111-111111111111</id><author><name>Ada</name></author><link rel='http://opds-spec.org/image' href='/opds/cover/1'/></entry>"
            }
            respond(url: url, body: "<?xml version='1.0'?><feed xmlns='http://www.w3.org/2005/Atom'>\(body)</feed>", type: "application/atom+xml")
            return
        }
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
        } else if (path.hasPrefix("/download/") || path.hasPrefix("/show/")) {
            if ProcessInfo.processInfo.arguments.contains("--ui-download-forbidden") {
                respond(url: url, body: "{}", status: 403)
                return
            }
            let pdf = path.hasSuffix("/pdf")
            let prefix = pdf ? Self.pdfDocument() : Data([0x50, 0x4b, 0x03, 0x04])
            let data = prefix + Data(repeating: 0x20, count: (pdf ? 4096 : 2048) - prefix.count)
            deliver(url: url, data: data, type: pdf ? "application/pdf" : "application/epub+zip", status: 200,
                    headers: ["Content-Disposition": "attachment; filename=book.\(pdf ? "pdf" : "epub")", "Content-Length": String(data.count)])
        } else if path.hasPrefix("/cover/") {
            if ProcessInfo.processInfo.arguments.contains("--ui-missing-covers") {
                respond(url: url, body: "{}", status: 404)
                return
            }
            let id = Int(url.lastPathComponent) ?? 1
            deliver(url: url, data: Self.coverImage(id: id), type: "image/png", status: 200)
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
    ///   - headers: 附件及长度等场景响应头。
    private func deliver(url: URL, data: Data, type: String, status: Int, headers: [String: String] = [:]) {
        var fields = headers
        fields["Content-Type"] = type
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    /// 同步响应无后台任务需要停止。
    override func stopLoading() {}

    /// 生成可由 PDFKit 实际渲染的文档，多页场景验证手势和旋转。
    private static func pdfDocument() -> Data {
        let count = ProcessInfo.processInfo.arguments.contains("--ui-multipage-pdf") ? 3 : 1
        let kids = (0..<count).map { "\(4 + $0 * 2) 0 R" }.joined(separator: " ")
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [\(kids)] /Count \(count) >>",
                       "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
        for index in 0..<count {
            let stream = "BT /F1 24 Tf 72 720 Td (Orbit Atlas - Page \(index + 1)) Tj ET"
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents \(5 + index * 2) 0 R >>")
            objects.append("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream")
        }
        var text = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(text.utf8.count)
            text += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = text.utf8.count
        text += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { text += String(format: "%010d 00000 n \n", offset) }
        text += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(text.utf8)
    }

    /// 绘制虚构书籍的确定性封面，让截图检查真实图片的比例与排版，不依赖外部素材。
    /// - Parameter id: 测试书目编号，用于选择颜色、书名和作者。
    /// - Returns: 固定 240 × 360 像素的 PNG；仅 Debug 测试桩使用。
    private static func coverImage(id: Int) -> Data {
        let record = records.first(where: { $0.id == id }) ?? records[0]
        let colors = [UIColor(red: 0.16, green: 0.29, blue: 0.37, alpha: 1),
                      UIColor(red: 0.26, green: 0.36, blue: 0.30, alpha: 1),
                      UIColor(red: 0.40, green: 0.24, blue: 0.23, alpha: 1)]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 240, height: 360), format: format).pngData { context in
            colors[(max(1, id) - 1) % colors.count].setFill()
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 360))
            UIColor.white.withAlphaComponent(0.16).setStroke()
            for value in stride(from: 28, through: 110, by: 20) {
                let radius = CGFloat(value)
                let circle = UIBezierPath(ovalIn: CGRect(x: 120 - radius, y: 220 - radius, width: radius * 2, height: radius * 2))
                circle.lineWidth = 1.5
                circle.stroke()
            }
            let title: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 30, weight: .semibold), .foregroundColor: UIColor.white]
            (record.title as NSString).draw(in: CGRect(x: 22, y: 28, width: 196, height: 100), withAttributes: title)
            let author: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: UIColor.white.withAlphaComponent(0.8)]
            (record.author as NSString).draw(in: CGRect(x: 22, y: 320, width: 196, height: 30), withAttributes: author)
        }
    }

    /// 三本虚构书籍，用于分页、作者搜索与详情选择。
    private static let records: [(id: Int, uuid: String, title: String, author: String)] = [
        (1, "11111111-1111-4111-8111-111111111111", "Orbit Atlas", "Ada Example"),
        (2, "22222222-2222-4222-8222-222222222222", "Quiet Rivers", "Lin Chen"),
        (3, "33333333-3333-4333-8333-333333333333", "Distant Worlds", "Ada Example")
    ]
}
#endif
