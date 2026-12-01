import Foundation

public struct ConversionCapability: Decodable, Sendable {
    public let book_id: Int
    public let formats: [String]
    public let sources: [String]
    public let targets: [String]
    public let can_convert: Bool
    public let preferred_format: String?
}
public struct ConversionJob: Decodable, Identifiable, Sendable {
    public enum Status: String, Decodable, Sendable { case queued, running, completed, failed }
    public let id: String
    public let book_id: Int
    public let book_uuid: String
    public let title: String
    public let source: String
    public let target: String
    public let status: Status
    public let progress: Double
    public let error: String?
    public let created: Double
    public let updated: Double
    public var isActive: Bool { status == .queued || status == .running }
    public var statusText: String {
        switch status {
        case .queued: return L10n.text("Queued")
        case .running: return L10n.text("Converting")
        case .completed: return L10n.text("Completed")
        case .failed: return L10n.text("Conversion failed")
        }
    }
}
public struct ConversionQueue: Decodable, Sendable {
    public struct Summary: Decodable, Sendable { public let queued: Int; public let running: Int }
    public let jobs: [ConversionJob]
    public let queue: Summary
}
public struct ConversionRequest: Encodable, Sendable {
    public let request_id: String
    public let source: String
    public let target: String
    public let make_primary: Bool
    public init(requestID: UUID, source: String, target: String) {
        request_id = requestID.uuidString; self.source = source; self.target = target; make_primary = target == "PDF"
    }
}
public enum ConversionError: LocalizedError {
    case unavailable, conflict, invalidRequest
    public var errorDescription: String? {
        switch self {
        case .unavailable: return L10n.text("Cloud conversion is unavailable on this server.")
        case .conflict: return L10n.text("A conversion is already pending or the queue is full. Refresh the queue before retrying.")
        case .invalidRequest: return L10n.text("Refresh book formats and try the conversion again.")
        }
    }
}
