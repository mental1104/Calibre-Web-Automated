import Foundation

public struct PDFBookmark: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let location: PDFReadingLocation
    public var title: String
    public var automaticTitle: Bool?
    public var displayTitle: String {
        if automaticTitle == true || (automaticTitle == nil && title == "Page \(location.page+1)") {
            return L10n.format("Page %lld", Int64(location.page+1))
        }
        return title
    }
    public init(id: UUID = UUID(), location: PDFReadingLocation, title: String, automaticTitle: Bool? = false) {
        self.automaticTitle = automaticTitle
        self.id = id; self.location = location; self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }
}
public final class PDFBookmarkStore {
    private struct Archive: Codable { let schema: Int; let bookmarks: [PDFBookmark] }
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func load(identity: String, pageCount: Int) -> [PDFBookmark] {
        guard !identity.isEmpty, let data = defaults.data(forKey: "pdf.bookmarks.v1." + identity),
              let archive = try? JSONDecoder().decode(Archive.self, from: data), archive.schema == 1 else { return [] }
        return normalized(archive.bookmarks, pageCount: pageCount)
    }
    @discardableResult public func save(_ bookmarks: [PDFBookmark], identity: String, pageCount: Int) -> Bool {
        guard !identity.isEmpty, let data = try? JSONEncoder().encode(Archive(schema: 1, bookmarks: normalized(bookmarks, pageCount: pageCount))) else { return false }
        defaults.set(data, forKey: "pdf.bookmarks.v1." + identity); return true
    }
    private func normalized(_ bookmarks: [PDFBookmark], pageCount: Int) -> [PDFBookmark] {
        var pages = Set<Int>(), ids = Set<UUID>()
        return bookmarks.filter { item in
            item.location.isValid(pageCount: pageCount) && !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pages.insert(item.location.page).inserted && ids.insert(item.id).inserted
        }.prefix(1000).map { PDFBookmark(id: $0.id, location: $0.location, title: $0.title, automaticTitle: $0.automaticTitle) }.sorted { $0.location.page < $1.location.page }
    }
}
/// A bounded, session-only return trail. Passive scrolling never adds entries.
public struct PDFReadingHistory {
    public private(set) var locations: [PDFReadingLocation] = []
    public init() {}
    public mutating func remember(_ location: PDFReadingLocation, destination: PDFReadingLocation? = nil) {
        if let destination, location.page == destination.page && abs(location.x-destination.x) < 0.005 && abs(location.y-destination.y) < 0.005 { return }
        if let last = locations.last, location.page == last.page && abs(location.x-last.x) < 0.005 && abs(location.y-last.y) < 0.005 { return }
        locations.append(location)
        if locations.count > 32 { locations.removeFirst(locations.count-32) }
    }
    public mutating func pop() -> PDFReadingLocation? { locations.popLast() }
}
