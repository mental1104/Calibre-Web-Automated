import Foundation

public struct PDFPageGeometry: Codable, Equatable, Sendable {
    public let width: Double
    public let height: Double
    public let crop_box: [Double]
    public let rotation: Int
    public let coordinate_system: String
    public init(width: Double, height: Double, crop_box: [Double], rotation: Int) {
        self.width = width; self.height = height; self.crop_box = crop_box; self.rotation = rotation
        coordinate_system = "crop-top-left-unrotated-v1"
    }
}
public struct PDFAnnotationDocument: Decodable, Sendable {
    public let book_uuid: String
    public let file_version: String
    public let page_count: Int
    public let pages: [PDFPageGeometry]
}
public struct PDFAnnotationEnvelope: Codable, Sendable {
    public let schema_version: Int
    public let revision: Int
    public let file_version: String
    public let page: Int
    public let geometry: PDFPageGeometry
    public let drawing: Data
    public let svg: String
}
public struct PDFAnnotationUpload: Encodable, Sendable {
    public let schema_version = 1
    public let base_revision: Int
    public let mutation_id: String
    public let geometry: PDFPageGeometry
    public let drawing: Data
    public let svg: String
    public init(baseRevision: Int, mutationID: String, geometry: PDFPageGeometry, drawing: Data, svg: String) {
        base_revision = baseRevision; mutation_id = mutationID; self.geometry = geometry; self.drawing = drawing; self.svg = svg
    }
}
public struct PDFAnnotationIndex: Decodable {
    public struct Entry: Decodable { public let page: Int; public let revision: Int }
    public let pages: [Entry]
}
public enum PDFAnnotationError: LocalizedError {
    case conflict(Int), differentPDF, invalidResponse
    public var errorDescription: String? {
        switch self {
        case .conflict: return L10n.text("Another copy has newer handwriting. Your changes are kept on this iPad.")
        case .differentPDF: return L10n.text("This is a different PDF version. Handwriting is kept locally. Re-download the PDF from book details to sync.")
        case .invalidResponse: return L10n.text("The annotation service returned an invalid response. Your changes are kept locally.")
        }
    }
}

public struct PDFWebItem: Codable, Identifiable, Sendable {
    public let id: String
    public let kind: String
    public let rects: [[Double]]
    public let text: String
    public init(id: UUID, kind: String, rects: [[Double]], text: String) {
        self.id = id.uuidString; self.kind = kind; self.rects = rects; self.text = text
    }
}
public struct PDFWebEnvelope: Codable, Sendable {
    public let revision: Int
    public let file_version: String
    public let page: Int
    public let geometry: PDFPageGeometry
    public let items: [PDFWebItem]
}

public struct PDFWebUpload: Encodable, Sendable {
    public let schema_version = 1
    public let base_revision: Int
    public let mutation_id: String
    public let items: [PDFWebItem]
    public init(baseRevision: Int, mutationID: UUID, items: [PDFWebItem]) {
        base_revision = baseRevision; mutation_id = mutationID.uuidString; self.items = items
    }
}
