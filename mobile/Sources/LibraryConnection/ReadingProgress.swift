import Foundation

public struct ReadingLocator: Codable, Equatable, Sendable {
    public let page: Int?
    public let page_count: Int?
    public let x: Double?
    public let y: Double?
    public let cfi: String?
    public init(page: Int, pageCount: Int, x: Double, y: Double) {
        self.page=page; page_count=pageCount; self.x=x; self.y=y; cfi=nil
    }
    public init(cfi: String) { self.cfi=cfi; page=nil; page_count=nil; x=nil; y=nil }
    public func isValid(format: String) -> Bool {
        if format == "PDF", cfi == nil, let page, let count=page_count, let x, let y {
            return (1...1_000_000).contains(count) && (0..<count).contains(page) && x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y)
        }
        return format == "EPUB" && page == nil && page_count == nil && x == nil && y == nil && cfi.map { $0.hasPrefix("epubcfi(") && $0.hasSuffix(")") && $0.utf8.count <= 8192 && !$0.contains("<") && !$0.unicodeScalars.contains(where: { $0.value < 32 }) } == true
    }
}
public struct ReadingSnapshot: Codable, Equatable, Sendable {
    public let book_uuid: String
    public let format: String
    public let file_version: String
    public let revision: Int
    public let locator: ReadingLocator?
    public let progress: Double?
    public let updated_at: Double?
    public init(bookUUID: String, format: String, version: String, revision: Int, locator: ReadingLocator?, progress: Double?, updatedAt: Double?) {
        book_uuid=bookUUID;self.format=format;file_version=version;self.revision=revision;self.locator=locator;self.progress=progress;updated_at=updatedAt
    }
    public var isValid: Bool {
        ["PDF","EPUB"].contains(format) && file_version.count == 64 && file_version.allSatisfy(\.isHexDigit) && revision >= 0 &&
        (progress.map { $0.isFinite && (0...1).contains($0) } ?? true) &&
        (revision == 0 ? locator == nil && updated_at == nil : locator?.isValid(format:format) == true && updated_at.map { $0.isFinite && $0 > 0 } == true)
    }
}
public struct ReadingSummary: Codable, Sendable {
    public let book_uuid: String
    public let latest: ReadingSnapshot?
    public let formats: [ReadingSnapshot]
}
public struct ReadingDraft: Codable, Equatable, Sendable {
    public let locator: ReadingLocator
    public let progress: Double?
    public init(locator: ReadingLocator, progress: Double?) { self.locator=locator;self.progress=progress }
}
public struct ReadingUpload: Codable, Equatable, Sendable {
    public let file_version: String
    public let base_revision: Int
    public let mutation_id: String
    public let locator: ReadingLocator
    public let progress: Double?
    public init(version: String, baseRevision: Int, draft: ReadingDraft) {
        file_version=version; base_revision=baseRevision; mutation_id=UUID().uuidString; locator=draft.locator; progress=draft.progress
    }
    enum CodingKeys: String, CodingKey { case file_version, base_revision, mutation_id, locator, progress }
    public func encode(to encoder: Encoder) throws {
        var container=encoder.container(keyedBy:CodingKeys.self)
        try container.encode(file_version,forKey:.file_version)
        try container.encode(base_revision,forKey:.base_revision)
        try container.encode(mutation_id,forKey:.mutation_id)
        try container.encode(locator,forKey:.locator)
        try container.encode(progress,forKey:.progress)
    }
    public var draft: ReadingDraft { .init(locator:locator,progress:progress) }
}
public enum ReadingSyncError: LocalizedError {
    case conflict(ReadingSnapshot), differentFile
    public var errorDescription: String? {
        switch self {
        case .conflict: return L10n.text("Reading position changed on another device.")
        case .differentFile: return L10n.text("This file changed. Download it again to sync reading progress.")
        }
    }
}
/// Snapshot and immutable pending mutation survive app termination and uncertain network writes.
public struct ReadingLocalState: Codable {
    public var snapshot: ReadingSnapshot?
    public var pending: ReadingUpload?
    public var draft: ReadingDraft?
    public init() {}
}
public final class ReadingLocalStore {
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults=defaults }
    public func load(key: String) -> ReadingLocalState { defaults.data(forKey:"reading.sync.v1."+key).flatMap { try? JSONDecoder().decode(ReadingLocalState.self,from:$0) } ?? .init() }
    public func recent(key: String) -> ReadingSnapshot? { defaults.data(forKey:"reading.recent.v1."+key).flatMap { try? JSONDecoder().decode(ReadingSnapshot.self,from:$0) } }
    public func saveRecent(_ value: ReadingSnapshot, key: String) {
        if let data=try? JSONEncoder().encode(value) { defaults.set(data,forKey:"reading.recent.v1."+key) }
    }
    public func save(_ state: ReadingLocalState, key: String) {
        if let data=try? JSONEncoder().encode(state) { defaults.set(data,forKey:"reading.sync.v1."+key) }
    }
}
