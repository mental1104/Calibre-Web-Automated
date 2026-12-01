import Foundation

public enum PDFReadingLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    case continuous, pages
    public var id: Self { self }
}
public enum PDFReadingFit: String, Codable, CaseIterable, Identifiable, Sendable {
    case width, page
    public var id: Self { self }
}
/// A viewport anchor in the effective PDF crop box, independent of display size.
public struct PDFReadingLocation: Codable, Equatable, Sendable {
    public let page: Int
    public let x: Double
    public let y: Double
    public init(page: Int, x: Double, y: Double) { self.page = page; self.x = x; self.y = y }
    public func isValid(pageCount: Int) -> Bool {
        page >= 0 && page < pageCount && x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y)
    }
}
public struct PDFReadingState: Codable, Equatable, Sendable {
    public var schema = 1
    public var location: PDFReadingLocation
    public var layout: PDFReadingLayout
    public var fit: PDFReadingFit
    public init(location: PDFReadingLocation, layout: PDFReadingLayout = .continuous, fit: PDFReadingFit = .width) {
        self.location = location; self.layout = layout; self.fit = fit
    }
    public static func pageNumber(_ text: String, pageCount: Int) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 1, value <= pageCount else { return nil }
        return value
    }
}
/// Callers supply a digest scoped to account, book and exact original PDF bytes.
public final class PDFReadingStateStore {
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func load(identity: String, pageCount: Int) -> PDFReadingState? {
        guard let data = defaults.data(forKey: "pdf.reading.v1." + identity),
              let state = try? JSONDecoder().decode(PDFReadingState.self, from: data),
              state.schema == 1, state.location.isValid(pageCount: pageCount) else { return nil }
        return state
    }
    public func save(_ state: PDFReadingState, identity: String, pageCount: Int) {
        guard state.schema == 1, state.location.isValid(pageCount: pageCount), let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: "pdf.reading.v1." + identity)
    }
}
