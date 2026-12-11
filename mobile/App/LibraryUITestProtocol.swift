#if DEBUG
import Foundation
import UIKit
import CryptoKit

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
        if ProcessInfo.processInfo.arguments.contains("--ui-local-index-check") {
            Self.favoriteLock.lock();let offline=Self.indexOffline;Self.favoriteLock.unlock()
            if offline {client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet));return}
            if url.path=="/api/mobile/v1/library-snapshot" {
                deliver(url:url,data:Self.indexSnapshot(),type:"application/json",status:200);return
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-offline-only") {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let path = url.path
        if path.hasPrefix("/api/annotations/v1/books/"), ProcessInfo.processInfo.arguments.contains("--ui-phone-fixture") {
            let parts=path.split(separator:"/"), bookID=Int(path.split(separator:"/")[4]) ?? 1
            let uuid=Self.records.first(where:{$0.id==bookID})!.uuid
            let epub=parts.contains("epub"),version=Self.digest(format:epub ? "EPUB":"PDF")
            let geometry:[String:Any]=["width":612,"height":792,"crop_box":[0,0,612,792],"rotation":0,"coordinate_system":"crop-top-left-unrotated-v1"]
            var result:[String:Any]
            var replayResult:[String:Any]?
            Self.favoriteLock.lock();defer { Self.favoriteLock.unlock() }
            if Self.annotationsOffline { client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet));return }
            if request.httpMethod == "PUT" {
                guard let data=requestBody(),(try? JSONSerialization.jsonObject(with:data)) != nil else {
                    respond(url:url,body:"{\"error\":\"invalid_test_upload\"}",status:400);return
                }
                annotationBody=data
            }
            if parts.last == "epub" { result=["book_uuid":uuid,"file_version":version] }
            else if epub {
                if request.httpMethod == "PUT",let data=annotationBody,let body=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
                    let mutation=body["mutation_id"] as! String
                    Self.annotationMutations.append(mutation)
                    if let replay=Self.annotationReplays[mutation] { replayResult=replay }
                    else { Self.epubHighlights=["revision":(Self.epubHighlights?["revision"] as? Int ?? 0)+1,"file_version":version,"items":body["items"]!];Self.annotationReplays[mutation]=Self.epubHighlights }
                }
                result=replayResult ?? Self.epubHighlights ?? ["revision":0,"file_version":version,"items":[]]
            } else if parts.last == "pdf" {
                let count=ProcessInfo.processInfo.arguments.contains("--ui-multipage-pdf") ? 3:1
                result=["book_uuid":uuid,"file_version":version,"page_count":count,"pages":Array(repeating:geometry,count:count)]
            } else if parts.last == "pages" {
                result=["pages":Self.annotationPages.map { ["page":Int($0.key)!,"revision":$0.value["revision"]!] }]
            } else if parts.last == "web-pages" { result=["pages":[]] }
            else {
                let page=Int(parts.last!) ?? 0,key=String(page)
                if request.httpMethod == "PUT",let data=annotationBody,let body=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
                    let mutation=body["mutation_id"] as! String
                    Self.annotationMutations.append(mutation)
                    if let replay=Self.annotationReplays[mutation] { replayResult=replay }
                    else if body["base_revision"] as? Int != (Self.annotationPages[key]?["revision"] as? Int ?? 0) {
                        let failure:[String:Any]=["error":"revision_conflict","revision":Self.annotationPages[key]?["revision"] as? Int ?? 0]
                        deliver(url:url,data:try! JSONSerialization.data(withJSONObject:failure),type:"application/json",status:409);return
                    }
                    else { Self.annotationPages[key]=["schema_version":1,"revision":(Self.annotationPages[key]?["revision"] as? Int ?? 0)+1,"file_version":version,"page":page,"geometry":geometry,"drawing":body["drawing"]!,"svg":body["svg"]!];Self.annotationReplays[mutation]=Self.annotationPages[key] }
                }
                result=replayResult ?? Self.annotationPages[key] ?? ["schema_version":1,"revision":0,"file_version":version,"page":page,"geometry":geometry,"drawing":"","svg":""]
            }
            if request.httpMethod == "PUT", Self.loseAnnotationAck { Self.loseAnnotationAck=false;client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost));return }
            deliver(url:url,data:try! JSONSerialization.data(withJSONObject:result),type:"application/json",status:200);return
        }
        if path == "/api/mobile/v1/conversions",ProcessInfo.processInfo.arguments.contains("--ui-phone-fixture") {
            respond(url:url,body:"{\"jobs\":[],\"queue\":{\"queued\":0,\"running\":0}}");return
        }
        if path.hasPrefix("/api/mobile/v1/books/"), path.hasSuffix("/access") {
            let bookID=Int(path.split(separator:"/")[4]) ?? 1
            guard let book=Self.records.first(where:{$0.id == bookID}) else {respond(url:url,body:"{}",status:404);return}
            Self.favoriteLock.lock();defer {Self.favoriteLock.unlock()}
            if request.httpMethod == "PUT" {Self.accessTimes[bookID]=Date().timeIntervalSince1970}
            let value:[String:Any]=["book_uuid":book.uuid,"accessed_at":Self.accessTimes[bookID].map { $0 as Any } ?? NSNull(),"csrf_token":"fixture-csrf"]
            deliver(url:url,data:try! JSONSerialization.data(withJSONObject:value),type:"application/json",status:200);return
        }
        if path.hasPrefix("/api/mobile/v1/books/"), path.contains("/reading") {
            let parts=path.split(separator:"/")
            let bookID=Int(parts[4]) ?? 1
            let uuid=Self.records.first(where: { $0.id == bookID })?.uuid ?? "missing"
            let fmt=String(parts.last ?? "PDF")
            let version=ProcessInfo.processInfo.arguments.contains("--ui-phone-fixture") ? Self.digest(format:fmt):String(repeating:"a",count:64)
            Self.favoriteLock.lock()
            defer { Self.favoriteLock.unlock() }
            if parts.last == "reading" {
                let snapshots=Self.readingStates.filter { $0.key.hasPrefix("\(bookID)|") }.map(\.value).sorted { ($0["updated_at"] as? Double ?? 0) > ($1["updated_at"] as? Double ?? 0) }
                let data=try! JSONSerialization.data(withJSONObject:["book_uuid":uuid,"latest":snapshots.first as Any? ?? NSNull(),"formats":snapshots])
                deliver(url:url,data:data,type:"application/json",status:200);return
            }
            let format=String(parts.last!), key="\(bookID)|\(format)"
            let empty:[String:Any]=["book_uuid":uuid,"format":format,"file_version":version,"revision":0,"locator":NSNull(),"progress":NSNull(),"updated_at":NSNull()]
            let current=Self.readingStates[key] ?? empty
            var result=current, status=200
            if request.httpMethod == "PUT",let data=requestBody(),let body=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],let mutation=body["mutation_id"] as? String {
                if let replay=Self.readingReplays[mutation] { result=replay }
                else if body["file_version"] as? String != version { result=["error":"file_changed"];status=409 }
                else if body["base_revision"] as? Int != current["revision"] as? Int { result=["error":"progress_conflict","current":current];status=409 }
                else {
                    result=["book_uuid":uuid,"format":format,"file_version":version,"revision":(current["revision"] as! Int)+1,"locator":body["locator"]!,"progress":body["progress"] ?? NSNull(),"updated_at":Date().timeIntervalSince1970]
                    Self.readingStates[key]=result;Self.readingReplays[mutation]=result
                }
            }
            deliver(url:url,data:try! JSONSerialization.data(withJSONObject:result),type:"application/json",status:status);return
        }
        if path.hasSuffix("/favorite"), let bookID = Int(path.split(separator: "/").dropLast().last ?? "") {
            Self.favoriteLock.lock()
            if request.httpMethod == "PUT", let body = requestBody(),
               let value = try? JSONDecoder().decode([String: Bool].self, from: body)["favorite"] {
                Self.favoriteStates[bookID] = value
            }
            let saved = Self.favoriteStates[bookID] ?? false
            Self.favoriteLock.unlock()
            respond(url: url, body: "{\"book_id\":\(bookID),\"favorite\":\(saved)}")
            return
        }
        if path == "/api/mobile/v1/favorites" {
            Self.favoriteLock.lock()
            let saved = Self.records.filter { Self.favoriteStates[$0.id] == true }
            Self.favoriteLock.unlock()
            let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let search = args.first(where: { $0.name == "search" })?.value ?? ""
            let offset = Int(args.first(where: { $0.name == "offset" })?.value ?? "0") ?? 0
            let filtered = saved.filter { search.isEmpty || ($0.title + " " + $0.author).localizedCaseInsensitiveContains(search) }
            let rows = filtered.dropFirst(offset).prefix(30).map {
                ["id": $0.id, "uuid": $0.uuid, "title": $0.title, "authors": $0.author] as [String: Any]
            }
            let body = try! JSONSerialization.data(withJSONObject: ["total": filtered.count, "totalNotFiltered": saved.count, "rows": rows])
            deliver(url: url, data: body, type: "application/json", status: 200)
            return
        }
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
            let prefix = pdf ? Self.pdfDocument() : Self.fixtureEPUB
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
    private var annotationBody:Data?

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

    /// On iPad URLSession may deliver upload data as a stream to URLProtocol.
    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            body.append(buffer, count: count)
            if body.count > 16*1024*1024 { return nil }
        }
        return body
    }

    private static let fixtureEPUB=Data(base64Encoded:"UEsDBBQAAAAAAOJegl1vYassFAAAABQAAAAIAAAAbWltZXR5cGVhcHBsaWNhdGlvbi9lcHViK3ppcFBLAwQUAAAACADiXoJdVE+LAZgAAADaAAAAFgAAAE1FVEEtSU5GL2NvbnRhaW5lci54bWxVjk0OwiAQha9C2JoW3RKgiYlrTTwBpVMlhRkC1OjtJS6q7l7yfr6nhmcM7AG5eELND/2eD0Y5wmo9Qv53WMti0XzNKMkWXyTaCEVWJykBTuTWCFjlJya3EW5UJqqzD1C+ks1rCF2y9a75+XS8XMVItPSUZs4iTN529ZVAc5tS8M7W9kIQjKm0jlvsDXYNw4VR4mdcbFDzBlBLAwQUAAAACADiXoJdBx0e8EABAACKAgAADgAAAE9FQlBTL2Jvb2sub3BmldLNboQgEADgVyFcG0Vt0iZG2fQJeumpNyrj7qSCFMbVffsi7k83vbSJCcrMfM4Qmt1iBnYEH3C0LS/zgu9k41T3qfbAYsyGlh+IXC3EPM85atfno9+Lqiiexeh6ziaLXxNkqMES9gi+5aj5zXyMpmwMkNKK1GbWuruybvJDInUnYAATmSDKvBSxSnf1zWWoEy3dYbSQ9bjQ5KERd0mphpAGkK/+A4m90KBCStp21/ig7H6KA0qwKXL9Tm0y50cHnk4t1x2BN6E2o171+O+qqJ6yssqK6q0o6vS8N2Itk9uyDhkdZbGHQLJBApM6t+rI2cFDn17z5UBm4MyARpXRyUHLlXMDdorisYkUfljWlHM7CGFDxA+0Ky9mPJK/m3dEdSFoHv9FiNuUwaGFDY1UdBMYuxO/N6tUe64Q57smvwFQSwMEFAAAAAgA4l6CXcniHg6tAAAACgEAAA8AAABPRUJQUy9uYXYueGh0bWxVzsEOgjAMBuBXWfYAFPVgIGOJ8a4370OKkMx1gerg7d1cjHpp0vTr36qB71Ysd+vmRg7MvgYIIRRhV9B0g01VVbAkIzOq0T/aPzl2vn/bbVnugfwstRrQdFrxyBb1kRyj41lB7hXkaUvdqpUzT5Eia149NpLpGtfJamVHrYwYJuwbSQ6L/IQ+T+3I4sDWxEATw5L7tRzoYw/ihEFcaDU3/GJI6RDvxpp/gMT1C1BLAwQUAAAACADiXoJd+5n8xvsAAACWLwAADwAAAE9FQlBTL29uZS54aHRtbO3aQW7DIBCF4auMcgCjqKtU1FJP0E2lrkkZxUjEuDCOk9uXyKuuu/0lFjA8hu8A4ye7Zrlf89zeDpPZ8urctm3D9jKUenHH0+nk7s/MYfSThjh6S5Z1/KjnZPJuOTTv9pJ3e+Bc4qOHj38z/eyX8UtF70suVcUmlWahNglzlKq21lms7PVw1V4KMc0XWUpLlsosfelN60Oi3tK3DvLZoz9rUpOa+oXk/qLJ2nqbLdS+DRJT/2M22UrNcfBuQYECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKFCgQIECBQoUKP6jcPvYvHvO2o+/UEsDBBQAAAAIAOJegl0JkDB9/AAAAJgvAAAPAAAAT0VCUFMvdHdvLnhodG1s7doxbsQgEIXhq4z2AEarVBsRS7lAqiipSRjZSLZxAC/27cPKXdq0v0SBHg/4DjB2LPMk+zwt+eUylrI+G1Nr7epTF9NgrrfbzeyPzqW3ozrf2xLKpP2rvGmVj3i4Qa05M2vOxlf0R2tf/5RaYNf+U0X3dYpJpYwqubiUxS1ekpYtLVLimbtZW+R8WAZZYw4lxEXa0rumQ7zew7d28t6qP1vQIim0A5najSxbbs9Ul9rWiQ/tj6VIjWnynTUrChQoUKBAgQIFChQoUKBAgQIFChQoUKBAgQIFChQoUKBAgQIFChQoUKBAgQIFChQoUKBA8R+FOefmzWPavv8FUEsBAhQDFAAAAAAA4l6CXW9hqywUAAAAFAAAAAgAAAAAAAAAAAAAAIABAAAAAG1pbWV0eXBlUEsBAhQDFAAAAAgA4l6CXVRPiwGYAAAA2gAAABYAAAAAAAAAAAAAAIABOgAAAE1FVEEtSU5GL2NvbnRhaW5lci54bWxQSwECFAMUAAAACADiXoJdBx0e8EABAACKAgAADgAAAAAAAAAAAAAAgAEGAQAAT0VCUFMvYm9vay5vcGZQSwECFAMUAAAACADiXoJdyeIeDq0AAAAKAQAADwAAAAAAAAAAAAAAgAFyAgAAT0VCUFMvbmF2LnhodG1sUEsBAhQDFAAAAAgA4l6CXfuZ/Mb7AAAAli8AAA8AAAAAAAAAAAAAAIABTAMAAE9FQlBTL29uZS54aHRtbFBLAQIUAxQAAAAIAOJegl0JkDB9/AAAAJgvAAAPAAAAAAAAAAAAAACAAXQEAABPRUJQUy90d28ueGh0bWxQSwUGAAAAAAYABgBtAQAAnQUAAAAAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICA=")!
    private static func digest(format:String) -> String {
        var data=format == "EPUB" ? fixtureEPUB:pdfDocument()
        if format != "EPUB",data.count<4096 { data.append(Data(repeating:0x20,count:4096-data.count)) }
        return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
    private static var annotationPages: [String:[String:Any]] = [:]
    private static var annotationsOffline=false
    private static var loseAnnotationAck=false
    private static var annotationReplays:[String:[String:Any]] = [:]
    private static var annotationMutations:[String] = []
    /// 为当前隔离验收设置离线和丢确认故障；offline、loseAck 都只作用于批注 HTTP。
    static func annotationNetwork(offline:Bool,loseAck:Bool=false) {
        favoriteLock.lock();defer{favoriteLock.unlock()};annotationsOffline=offline;loseAnnotationAck=loseAck
    }
    /// 返回验收期间实际提交的 mutation 顺序，以核对重试是否保留原编号。
    static func submittedAnnotationMutations() -> [String] {
        favoriteLock.lock();defer{favoriteLock.unlock()};return annotationMutations
    }
    private static var epubHighlights: [String:Any]?
    private static let favoriteLock = NSLock()
    private static var indexOffline=false
    static func indexNetwork(offline:Bool) {favoriteLock.lock();indexOffline=offline;favoriteLock.unlock()}
    static func indexSnapshot()->Data {
        let domains=["books","scores","comics"]
        let books:[[String:Any]]=records.enumerated().map {index,row in
            ["book":["id":row.id,"uuid":row.uuid,"title":row.title,"authors":row.author],"category":domains[index],"favorite":index==0,
             "description":"<p>Cached metadata for \(row.title)</p>","publishers":["Fixture publisher"],
             "formats":[["name":"PDF","bytes":1000],["name":"EPUB","bytes":1000]],"cover_version":"fixture-v1","has_cover":true,
             "metadata":["tags":["fixture"],"languages":["eng"]]]
        }
        let value:[String:Any]=["schema_version":1,"library_id":"fixture-library","owner_id":"1","revision":String(repeating:"a",count:64),"generated_at":1,
            "categories":["categories":[["id":"books","count":1],["id":"scores","count":1],["id":"comics","count":1],["id":"documents","count":0]],"can_edit":true,"can_admin":true],
            "books":books,"shelves":[["number":17,"title":"Cached smart list","kind":"magicshelf","category":"books","members":[records[0].uuid],"rules":["condition":"AND","rules":[]]],
                ["number":18,"title":"Cached score shelf","kind":"shelf","category":"scores","members":[records[1].uuid]]]]
        return try! JSONSerialization.data(withJSONObject:value)
    }
    private static var favoriteStates: [Int: Bool] = [:]
    private static var readingStates: [String: [String:Any]] = [:]
    private static var readingReplays: [String: [String:Any]] = [:]
    private static var accessTimes: [Int: Double] = [:]

    /// 三本虚构书籍，用于分页、作者搜索与详情选择。
    private static let records: [(id: Int, uuid: String, title: String, author: String)] = [
        (1, "11111111-1111-4111-8111-111111111111", "Orbit Atlas", "Ada Example"),
        (2, "22222222-2222-4222-8222-222222222222", "Quiet Rivers", "Lin Chen"),
        (3, "33333333-3333-4333-8333-333333333333", "Distant Worlds", "Ada Example")
    ]
}
#endif
