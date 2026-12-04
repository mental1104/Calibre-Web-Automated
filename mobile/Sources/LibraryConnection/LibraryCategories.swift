import Foundation

/// 与服务端共用的资料分类标识；文件格式与阅读器选择不依赖此属性。
public enum LibraryCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case books, scores, comics, documents
    /// 稳定列表标识，等于服务端分类 ID。
    public var id: String { rawValue }
    /// 按当前客户端语言显示类别；书库始终可用。
    public var title: String {
        switch self {
        case .books: return L10n.text("Book library")
        case .scores: return L10n.text("Sheet music")
        case .comics: return L10n.text("Comics")
        case .documents: return L10n.text("Documents")
        }
    }
    /// 返回各平台共用的原生图标名称。
    public var symbol: String {
        switch self { case .books: return "books.vertical";case .scores:return "music.note.list";case .comics:return "rectangle.stack";case .documents:return "doc.text" }
    }
}

/// 服务端启用的一个类别及当前账号可见数量，隐藏类别不会出现在数组中。
public struct LibraryCategoryCount: Codable, Identifiable, Sendable {
    public let id: LibraryCategory
    public let count: Int
}

/// 一次服务器能力快照；编辑权限和开关以服务器为准，客户端不自行开启类别。
public struct LibraryCategories: Codable, Sendable {
    public let categories: [LibraryCategoryCount]
    public let can_edit: Bool
    public let can_admin: Bool
    public let csrf_token: String?
}

/// 单本资料的共享分类，只有服务器确认后才能更新界面。
public struct LibraryCategoryAssignment: Decodable, Sendable {
    public let book_id: Int
    public let category: LibraryCategory
    public let can_edit: Bool
    public init(bookID:Int,category:LibraryCategory,canEdit:Bool){book_id=bookID;self.category=category;can_edit=canEdit}
}
