import Foundation

public struct EPUBHighlight: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let cfi: String
    public let text: String
    public let color: String
    public init(id: UUID, cfi: String, text: String, color: String) {
        self.id=id.uuidString; self.cfi=cfi; self.text=text; self.color=color
    }
    public var isValid: Bool {
        UUID(uuidString:id) != nil && cfi.hasPrefix("epubcfi(") && cfi.hasSuffix(")") && cfi.contains(",") && cfi.utf8.count <= 8192 &&
        !text.isEmpty && text.count <= 2000 && ["yellow","green","blue","pink"].contains(color)
    }
    /// Merge independent additions/deletions; conflicting edits to the same object stay local for recovery.
    public static func merge(base: [Self], local: [Self], remote: [Self]) throws -> [Self] {
        guard [base,local,remote].allSatisfy({ $0.count <= 2000 && $0.allSatisfy(\.isValid) && Set($0.map(\.id)).count == $0.count }) else { throw EPUBHighlightError.invalidResponse }
        let old=Dictionary(uniqueKeysWithValues:base.map { ($0.id,$0) }),mine=Dictionary(uniqueKeysWithValues:local.map { ($0.id,$0) }),theirs=Dictionary(uniqueKeysWithValues:remote.map { ($0.id,$0) })
        var result=theirs
        for id in Set(old.keys).union(mine.keys) where old[id] != mine[id] {
            if theirs[id] != old[id] && theirs[id] != mine[id] { throw EPUBHighlightError.conflict }
            result[id]=mine[id]
        }
        let order=remote.map(\.id)+local.map(\.id).filter { theirs[$0] == nil }
        return order.compactMap { result[$0] }
    }
}
public struct EPUBHighlightDocument: Decodable, Sendable { public let book_uuid: String; public let file_version: String }
public struct EPUBHighlightSnapshot: Codable, Sendable {
    public let revision: Int
    public let file_version: String
    public let items: [EPUBHighlight]
}
public struct EPUBHighlightUpload: Encodable, Sendable {
    public let schema_version=1
    public let base_revision: Int
    public let mutation_id: String
    public let items: [EPUBHighlight]
    public init(baseRevision: Int, mutationID: String, items: [EPUBHighlight]) { base_revision=baseRevision;mutation_id=mutationID;self.items=items }
}
public enum EPUBHighlightError: LocalizedError {
    case invalidResponse,differentFile,conflict
    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return L10n.text("Could not open this EPUB or its highlights.")
        case .differentFile: return L10n.text("This EPUB differs from the library copy. Re-download it to sync highlights. Local highlights are kept.")
        case .conflict: return L10n.text("Another device changed this highlight. Your local copy is kept.")
        }
    }
}
public enum EPUBReaderAssets {
    public static var paper: URL { Bundle.module.url(forResource:"paper",withExtension:"html",subdirectory:"EPUBReader")! }
    public static var index: URL { Bundle.module.url(forResource:"index",withExtension:"html",subdirectory:"EPUBReader")! }
}
