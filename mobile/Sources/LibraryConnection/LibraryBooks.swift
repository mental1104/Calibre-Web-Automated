import Foundation

/// 客户端书目摘要；字段由现有网页列表适配，不暴露数据库路径。
public struct LibraryBook: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let uuid: String
    public let title: String
    public let authors: String
    public let series: String?
    public let series_index: String?

    /// 保留缓存和调用方的字符串表示，同时兼容列表接口返回的 JSON 数字。
    public init(id: Int, uuid: String, title: String, authors: String, series: String?, series_index: String?) {
        self.id = id; self.uuid = uuid; self.title = title; self.authors = authors
        self.series = series; self.series_index = series_index
    }

    private enum CodingKeys: String, CodingKey { case id, uuid, title, authors, series, series_index }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        uuid = try values.decode(String.self, forKey: .uuid)
        title = try values.decode(String.self, forKey: .title)
        authors = try values.decode(String.self, forKey: .authors)
        series = try values.decodeIfPresent(String.self, forKey: .series)
        if let text = try? values.decode(String.self, forKey: .series_index) {
            series_index = text
        } else if let number = try values.decodeIfPresent(Decimal.self, forKey: .series_index) {
            series_index = NSDecimalNumber(decimal: number).stringValue
        } else {
            series_index = nil
        }
    }
}

/// 一页搜索结果；total 为筛选后数量，totalNotFiltered 为账号可见总数。
public struct LibraryPage: Decodable {
    public let total: Int
    public let totalNotFiltered: Int
    public let rows: [LibraryBook]
}

/// 电子书的一个实际格式；大小缺失时保持 nil，不虚构零字节文件。
public struct LibraryFormat: Identifiable, Equatable, Codable, Sendable {
    public let name: String
    public let bytes: Int64?
    /// 使用大写格式名称作为详情列表的稳定标识。
    public var id: String { name }
}

/// Companion 元数据适配后的详情；系列信息由原始列表保留，避免该接口固定 null 丢失系列。
public struct LibraryBookDetail: Codable, Sendable {
    public let book: LibraryBook
    public let description: String
    public let publishers: [String]
    public let formats: [LibraryFormat]
}

/// 书库读取的明确失败类型；认证失效需要退出会话，其他错误允许保留页面重试。
public enum LibraryReadError: LocalizedError, Equatable {
    case sessionExpired, forbidden, invalidResponse, missingBook, rateLimited
    /// 返回界面可读的错误原因，不携带原始响应正文。
    public var errorDescription: String? {
        switch self {
        case .sessionExpired: return L10n.text("Your session expired. Please sign in again.")
        case .forbidden: return L10n.text("Your account cannot access this resource.")
        case .invalidResponse: return L10n.text("The library returned an unexpected response.")
        case .missingBook: return L10n.text("This book is no longer available. Refresh your library.")
        case .rateLimited: return L10n.text("The library is rate limiting requests. Please wait before trying again.")
        }
    }
}

/// 现有 Companion JSON 的线协议模型，只在适配层使用。
struct CompanionBook: Decodable {
    let application_id: Int
    let uuid: String
    let comments: String?
    let publishers: [String]?
    let formats: [String]
    let format_metadata: [String:FormatMetadata]
}

/// 单个格式的元数据；目前仅消费字节数，不信任或使用服务端物理路径。
struct FormatMetadata: Decodable {
    let size: Int64?
}

/// 将简介转换为不含脚本、样式或 HTML 标签的纯文本，不执行网页或加载其中的远程资源。
enum BookDescription {
    /// 提取可阅读正文；html 可为空，常见实体及数值实体会解码。
    /// - Returns: 原生 Text 可安全展示的纯文本。
    static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "(?is)<(script|style)\\b[^>]*>.*?</\\1>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>|</(?:p|div|li)>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&#39;": "'"]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        if let regex = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|[0-9]+);") {
            // 从末尾替换，保持先前匹配范围有效；无效 Unicode 数值保留原样。
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                let number = (text as NSString).substring(with: match.range(at: 1))
                let value = number.hasPrefix("x") ? UInt32(number.dropFirst(), radix: 16) : UInt32(number)
                if let value, let scalar = UnicodeScalar(value), let range = Range(match.range, in: text) {
                    text.replaceSubrange(range, with: String(scalar))
                }
            }
        }
        return text.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
