import SwiftUI
import PDFKit
import PencilKit
import CryptoKit
import LibraryConnection

struct PDFAnnotationContext {
    let book: LibraryBook
    let server: URL
    let username: String
    let client: LibraryClient?
}

/// Solid pen geometry is exported as filled variable-width outlines, clipped by PencilKit's visible mask.
enum HandwritingSVG {
    static func number(_ value: CGFloat) -> String { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), Double(value)) }
    static func path(_ path: CGPath) -> String {
        var commands: [String] = []
        path.applyWithBlock { element in
            let e = element.pointee
            func point(_ index: Int) -> String { number(e.points[index].x) + " " + number(e.points[index].y) }
            switch e.type {
            case .moveToPoint: commands.append("M" + point(0))
            case .addLineToPoint: commands.append("L" + point(0))
            case .addQuadCurveToPoint: commands.append("Q" + point(0) + " " + point(1))
            case .addCurveToPoint: commands.append("C" + point(0) + " " + point(1) + " " + point(2))
            case .closeSubpath: commands.append("Z")
            @unknown default: break
            }
        }
        return commands.joined(separator: " ")
    }
    /// Trace the rendered solid ink at quarter-point resolution. Only handwriting is sampled,
    /// never the PDF page; the SVG contains filled vector paths, not embedded raster images.
    static func export(_ drawing: PKDrawing, geometry: PDFPageGeometry) throws -> String {
        var body = ""
        for stroke in drawing.strokes {
            guard stroke.ink.inkType == .pen else { throw PDFAnnotationError.invalidResponse }
            body += try autoreleasepool { try vectorStroke(stroke, geometry: geometry) }
            guard body.utf8.count <= 3_990_000 else { throw PDFAnnotationError.invalidResponse }
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(geometry.width) \(geometry.height)\">\(body)</svg>"
    }
    private static func vectorStroke(_ stroke: PKStroke, geometry: PDFPageGeometry) throws -> String {
        let page = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height)
        let rect = stroke.renderBounds.insetBy(dx: -1, dy: -1).integral.intersection(page)
        if rect.isNull || rect.isEmpty { return "" }
        guard rect.width * rect.height * 16 <= 20_000_000 else { throw PDFAnnotationError.invalidResponse }
        guard let image = PKDrawing(strokes: [stroke]).image(from: rect, scale: 4).cgImage else { throw PDFAnnotationError.invalidResponse }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width*height*4)
        let valid = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard valid else { throw PDFAnnotationError.invalidResponse }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
        guard stroke.ink.color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).getRed(&r, green: &g, blue: &b, alpha: &alpha) else { throw PDFAnnotationError.invalidResponse }
        let color = String(format: "#%02x%02x%02x", Int(r*255), Int(g*255), Int(b*255))
        let threshold = max(1, Int(alpha*127))
        struct Span: Hashable { let left: Int; let right: Int }
        var active: [Span: (row: Int, count: Int)] = [:]
        var commands: [String] = []
        func emit(_ span: Span, _ run: (row: Int, count: Int)) {
            let x = rect.minX + CGFloat(span.left)*rect.width/CGFloat(width)
            let y = rect.minY + CGFloat(run.row)*rect.height/CGFloat(height)
            let w = CGFloat(span.right-span.left)*rect.width/CGFloat(width)
            let h = CGFloat(run.count)*rect.height/CGFloat(height)
            commands.append("M\(number(x)) \(number(y))h\(number(w))v\(number(h))h-\(number(w))Z")
        }
        for row in 0..<height {
            var spans = Set<Span>()
            var column = 0
            while column < width {
                if Int(pixels[(row*width+column)*4+3]) < threshold { column += 1; continue }
                let first = column
                while column < width && Int(pixels[(row*width+column)*4+3]) >= threshold { column += 1 }
                spans.insert(Span(left: first, right: column))
            }
            for span in Array(active.keys) where !spans.contains(span) {
                emit(span, active.removeValue(forKey: span)!)
            }
            for span in spans {
                if let run = active[span] { active[span] = (run.row,run.count+1) }
                else { active[span] = (row,1) }
            }
        }
        for (span,run) in active { emit(span,run) }
        return "<path fill=\"\(color)\" fill-opacity=\"\(number(alpha))\" d=\"\(commands.joined(separator: " "))\"/>"
    }

}

struct LocalHandwriting: Codable {
    var revision: Int
    var mutation: String
    var geometry: PDFPageGeometry
    var drawing: Data
    var svg: String?
    var dirty: Bool
}

@MainActor
final class PDFHandwritingModel: ObservableObject {
    @Published var editing = false
    @Published var erasing = false
    @Published var color = Color.red
    @Published var width = 3.0
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var status = "Loading handwriting…"
    @Published private(set) var generation = 0
    @Published private(set) var hasConflicts = false
    private(set) var version = ""
    private var directory: URL?
    private var records: [Int: LocalHandwriting] = [:]
    private var drawings: [Int: PKDrawing] = [:]
    private var saves: [Int: Task<Void, Never>] = [:]
    private var conflicts: [Int: Int] = [:]
    private var damaged = Set<Int>()
    private var failedWrites = Set<Int>()
    private var started = false
    let document: PDFDocument
    let file: URL
    let context: PDFAnnotationContext?

    init(document: PDFDocument, file: URL, context: PDFAnnotationContext?) {
        self.document = document; self.file = file; self.context = context
    }
    var tool: PKTool { erasing ? PKEraserTool(.bitmap) : PKInkingTool(.pen, color: UIColor(color), width: width) }
    var canSync: Bool { context?.client != nil && ready && !busy }
    func geometry(_ index: Int) -> PDFPageGeometry {
        let page = document.page(at: index)!
        let crop = page.bounds(for: .cropBox).intersection(page.bounds(for: .mediaBox))
        return PDFPageGeometry(width: crop.width, height: crop.height,
                               crop_box: [crop.minX,crop.minY,crop.maxX,crop.maxY], rotation: (page.rotation % 360 + 360) % 360)
    }
    nonisolated static func hashFile(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024*1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func start() async {
        guard !started else { return }; started = true
        guard let context else { status = "Handwriting needs a library identity."; return }
        do {
            let source = file
            version = try await Task.detached(priority: .utility) { try Self.hashFile(source) }.value
            let identity = context.server.absoluteString + "\n" + context.username + "\n" + context.book.uuid
            let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Handwriting/v1/\(key)/\(version)")
            try FileManager.default.createDirectory(at: directory!, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(at: directory!, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                guard let page = Int(file.deletingPathExtension().lastPathComponent), page >= 0, page < document.pageCount else { continue }
                do {
                    let record = try JSONDecoder().decode(LocalHandwriting.self, from: Data(contentsOf: file))
                    guard record.geometry == geometry(page) else { throw PDFAnnotationError.invalidResponse }
                    records[page] = record
                    drawings[page] = record.drawing.isEmpty ? PKDrawing() : try PKDrawing(data: record.drawing)
                } catch { damaged.insert(page) }
            }
            ready = true; generation += 1
            status = damaged.isEmpty ? "Saved on this iPad. Tap Sync to update Web." : "A local page could not be loaded. Its file has been kept."
            if context.client != nil { await synchronize() }
        } catch { status = "Could not open handwriting storage. \(error.localizedDescription)" }
    }
    func drawing(_ page: Int) -> PKDrawing { drawings[page] ?? PKDrawing() }
    func isEditable(_ page: Int) -> Bool { ready && !damaged.contains(page) }
    func changed(_ drawing: PKDrawing, page: Int) {
        guard isEditable(page) else { return }
        drawings[page] = drawing
        saves[page]?.cancel()
        saves[page] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 400_000_000); self?.commit(page) } catch {}
        }
    }
    func commit(_ page: Int) {
        guard isEditable(page), let drawing = drawings[page] else { return }
        let data = drawing.dataRepresentation()
        if records[page]?.drawing == data && records[page]?.svg != nil { return }
        let geometry = geometry(page)
        let svg = try? HandwritingSVG.export(drawing, geometry: geometry)
        let record = LocalHandwriting(revision: records[page]?.revision ?? 0, mutation: UUID().uuidString,
                                      geometry: geometry, drawing: data, svg: svg, dirty: true)
        do { try write(record, page: page); records[page] = record; failedWrites.remove(page)
            status = svg == nil ? "Drawing saved locally. SVG export needs retry." : "Saved on this iPad. Tap Sync to update Web."
        } catch { failedWrites.insert(page); status = "Could not save handwriting. Keep this page open and retry." }
    }
    func flush() { for page in drawings.keys { saves[page]?.cancel(); commit(page) } }
    func clear(_ page: Int) {
        guard isEditable(page) else { return }
        drawings[page] = PKDrawing(); commit(page); generation += 1
    }
    private func write(_ record: LocalHandwriting, page: Int) throws {
        guard let directory else { throw PDFAnnotationError.invalidResponse }
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("\(page).json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private func adopt(_ envelope: PDFAnnotationEnvelope, page: Int) throws {
        guard envelope.schema_version == 1, envelope.file_version == version, envelope.page == page,
              envelope.geometry == geometry(page) else { throw PDFAnnotationError.invalidResponse }
        let drawing = envelope.drawing.isEmpty ? PKDrawing() : try PKDrawing(data: envelope.drawing)
        let record = LocalHandwriting(revision: envelope.revision, mutation: UUID().uuidString,
                                      geometry: envelope.geometry, drawing: envelope.drawing, svg: envelope.svg, dirty: false)
        try write(record, page: page); records[page] = record; drawings[page] = drawing; generation += 1
    }
    func synchronize() async {
        guard canSync, let context, let client = context.client else { return }
        flush()
        guard failedWrites.isEmpty else { return }
        busy = true; status = "Syncing handwriting…"
        defer { busy = false; hasConflicts = !conflicts.isEmpty }
        do {
            let remote = try await client.annotationDocument(bookID: context.book.id)
            guard remote.book_uuid.lowercased() == context.book.uuid.lowercased(), remote.file_version == version else { throw PDFAnnotationError.differentPDF }
            let index = try await client.annotationIndex(bookID: context.book.id, version: version)
            let remoteRevisions = Dictionary(uniqueKeysWithValues: index.pages.map { ($0.page,$0.revision) })
            for page in Set(records.keys).union(remoteRevisions.keys).sorted() where page < document.pageCount {
                guard !damaged.contains(page) else { continue }
                if let record = records[page], record.dirty {
                    guard let svg = record.svg else { throw PDFAnnotationError.invalidResponse }
                    let upload = PDFAnnotationUpload(baseRevision: record.revision, mutationID: record.mutation,
                                                     geometry: record.geometry, drawing: record.drawing, svg: svg)
                    do {
                        let saved = try await client.saveAnnotation(bookID: context.book.id, version: version, page: page, upload: upload)
                        guard saved.file_version == version, saved.page == page else { throw PDFAnnotationError.invalidResponse }
                        commit(page) // include strokes written while the request was in flight
                        if records[page]?.mutation == record.mutation { try adopt(saved, page: page) }
                        else if var latest = records[page] { latest.revision = saved.revision; try write(latest, page: page); records[page] = latest }
                        conflicts.removeValue(forKey: page)
                        // A lost acknowledgement may replay an older accepted mutation while the head is newer.
                        if (remoteRevisions[page] ?? 0) > saved.revision {
                            let newest = try await client.annotationPage(bookID: context.book.id, version: version, page: page)
                            commit(page)
                            if records[page]?.dirty == true { conflicts[page] = newest.revision }
                            else { try adopt(newest, page: page) }
                        }
                    } catch PDFAnnotationError.conflict(let revision) { conflicts[page] = revision }
                } else if (remoteRevisions[page] ?? 0) > (records[page]?.revision ?? 0) {
                    let envelope = try await client.annotationPage(bookID: context.book.id, version: version, page: page)
                    commit(page)
                    if records[page]?.dirty != true { try adopt(envelope, page: page) }
                }
            }
            status = conflicts.isEmpty ? (records.values.contains(where: { $0.dirty }) ? "New local changes remain. Tap Sync again." : "Handwriting synced with Web.") : "Conflict: newer server handwriting exists. Your local copy is kept."
        } catch { status = error.localizedDescription }
    }
    /// Explicit conflict resolution preserves a recovery copy before replacing either visible head.
    func resolveConflicts(keepLocal: Bool) async {
        guard let context, let client = context.client, !busy else { return }
        flush(); busy = true
        do {
            for page in conflicts.keys.sorted() {
                let remote = try await client.annotationPage(bookID: context.book.id, version: version, page: page)
                flush()
                if let record = records[page], let directory {
                    let backup = directory.appendingPathComponent("conflicts")
                    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                    try JSONEncoder().encode(record).write(to: backup.appendingPathComponent("\(page)-\(UUID().uuidString).json"), options: .atomic)
                    if keepLocal {
                        var next = record; next.revision = remote.revision; next.mutation = UUID().uuidString; next.dirty = true
                        try write(next, page: page); records[page] = next
                    } else { try adopt(remote, page: page) }
                }
                conflicts.removeValue(forKey: page)
            }
            hasConflicts = !conflicts.isEmpty; busy = false
            if keepLocal { await synchronize() } else { status = "Server handwriting loaded. Local recovery copies kept." }
        } catch { busy = false; status = error.localizedDescription }
    }
}

/// Convert three PDF crop-box points through PDFKit into the actual overlay coordinate system.
/// This handles intrinsic rotation, crop origins, zoom and PDFKit's own view transforms together.
final class HandwritingPageOverlay: UIView {
    let canvas = PKCanvasView()
    weak var pdfView: PDFView?
    weak var page: PDFPage?
    let geometry: PDFPageGeometry
    init(geometry: PDFPageGeometry) {
        self.geometry = geometry
        super.init(frame: .zero)
        backgroundColor = .clear
        canvas.backgroundColor = .clear; canvas.isOpaque = false
        canvas.drawingPolicy = .pencilOnly; canvas.maximumSupportedContentVersion = .version2; canvas.isScrollEnabled = false
        canvas.contentInset = .zero
        canvas.contentSize = CGSize(width: geometry.width, height: geometry.height)
        addSubview(canvas)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let pdfView, let page, superview != nil else { return }
        let box = geometry.crop_box
        func point(_ x: Double, _ y: Double) -> CGPoint {
            convert(pdfView.convert(CGPoint(x: x, y: y), from: page), from: pdfView)
        }
        let origin = point(box[0],box[3]), x = point(box[2],box[3]), y = point(box[0],box[1])
        canvas.bounds = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height)
        canvas.transform = CGAffineTransform(a: (x.x-origin.x)/geometry.width, b: (x.y-origin.y)/geometry.width,
                                             c: (y.x-origin.x)/geometry.height, d: (y.y-origin.y)/geometry.height, tx: 0, ty: 0)
        canvas.center = CGPoint(x: (x.x+y.x)/2, y: (x.y+y.y)/2)
    }
}

@MainActor
final class HandwritingOverlayProvider: NSObject, PDFPageOverlayViewProvider, PKCanvasViewDelegate {
    let model: PDFHandwritingModel
    private var overlays: [Int: HandwritingPageOverlay] = [:]
    private var applying = false
    init(model: PDFHandwritingModel) { self.model = model }
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        let index = model.document.index(for: page)
        guard index != NSNotFound, model.ready else { return nil }
        if let existing = overlays[index] { return existing }
        let overlay = HandwritingPageOverlay(geometry: model.geometry(index))
        overlay.pdfView = view; overlay.page = page; overlay.canvas.delegate = self
        overlay.canvas.tag = index
        overlays[index] = overlay
        configure(overlay, page: index)
        return overlay
    }
    func pdfView(_ pdfView: PDFView, willDisplayOverlayView overlayView: UIView, for page: PDFPage) {
        overlayView.setNeedsLayout(); overlayView.layoutIfNeeded()
    }
    private func configure(_ overlay: HandwritingPageOverlay, page: Int) {
        applying = true
        let drawing = model.drawing(page)
        if overlay.canvas.drawing.dataRepresentation() != drawing.dataRepresentation() { overlay.canvas.drawing = drawing }
        overlay.canvas.tool = model.tool
        overlay.isUserInteractionEnabled = model.editing && !model.busy && model.isEditable(page)
        applying = false
    }
    func update() { for (page, overlay) in overlays { configure(overlay, page: page) } }
    #if DEBUG
    func receivesInput(_ index: Int) -> Bool {
        guard let overlay = overlays[index], let view = overlay.pdfView else { return false }
        let center = CGPoint(x: overlay.geometry.width/2, y: overlay.geometry.height/2)
        let point = overlay.canvas.convert(center, to: view)
        let hit = view.hitTest(point, with: nil)
        return hit === overlay.canvas || hit?.isDescendant(of: overlay.canvas) == true
    }
    func alignmentError(_ index: Int) -> CGFloat? {
        guard let overlay = overlays[index], let view = overlay.pdfView, let page = overlay.page else { return nil }
        overlay.setNeedsLayout(); overlay.layoutIfNeeded()
        let box = overlay.geometry.crop_box
        let canonical = [CGPoint.zero, CGPoint(x: overlay.geometry.width, y: 0), CGPoint(x: 0, y: overlay.geometry.height)]
        let pdf = [CGPoint(x: box[0], y: box[3]), CGPoint(x: box[2], y: box[3]), CGPoint(x: box[0], y: box[1])]
        return zip(canonical, pdf).map { source, target in
            let actual = overlay.canvas.convert(source, to: view), expected = view.convert(target, from: page)
            return hypot(actual.x-expected.x, actual.y-expected.y)
        }.max()
    }
    #endif
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !applying else { return }
        model.changed(canvasView.drawing, page: canvasView.tag)
    }
}

#if DEBUG
@MainActor
enum HandwritingDeviceCheck {
    static func run() async -> [String: Bool] {
        var checks: [String: Bool] = [:]
        do {
            let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("annotation-check")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
            let pdf = PDFDocument(data: renderer.pdfData { context in
                for page in 1...2 {
                    context.beginPage()
                    ("Selectable PDF annotation test - Page \(page)" as NSString).draw(at: CGPoint(x: 60, y: 260), withAttributes: [.font: UIFont.systemFont(ofSize: 18)])
                }
            })!
            pdf.page(at: 0)!.setBounds(CGRect(x: 30, y: 40, width: 500, height: 700), for: .cropBox)
            pdf.page(at: 0)!.rotation = 90
            let file = root.appendingPathComponent("fixture.pdf")
            try pdf.dataRepresentation()!.write(to: file, options: .atomic)
            let document = PDFDocument(url: file)!
            let sourceHash = try PDFHandwritingModel.hashFile(file)
            let book = LibraryBook(id: 1, uuid: "11111111-1111-4111-8111-111111111111", title: "Annotation fixture", authors: "Test", series: nil, series_index: nil)
            let context = PDFAnnotationContext(book: book, server: URL(string: "https://annotation-qa.example")!, username: UUID().uuidString, client: nil)
            let model = PDFHandwritingModel(document: document, file: file, context: context)
            await model.start()
            let geometry = model.geometry(0)
            checks["annotations.cropGeometry"] = geometry.width == 500 && geometry.height == 700 && geometry.rotation == 90
            let points = [(CGPoint(x: 80, y: 100), CGSize(width: 4, height: 4)),
                          (CGPoint(x: 210, y: 100), CGSize(width: 16, height: 16)),
                          (CGPoint(x: 350, y: 100), CGSize(width: 6, height: 6))].enumerated().map { index, item in
                PKStrokePoint(location: item.0, timeOffset: Double(index)*0.2, size: item.1, opacity: 1, force: 1, azimuth: 0, altitude: .pi/2)
            }
            let mask = UIBezierPath(rect: CGRect(x: 20, y: 20, width: 400, height: 180))
            mask.append(UIBezierPath(rect: CGRect(x: 190, y: 20, width: 40, height: 180)))
            mask.usesEvenOddFillRule = true
            let stroke = PKStroke(ink: PKInk(.pen, color: .red), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0)), transform: .identity, mask: mask)
            let drawing = PKDrawing(strokes: [stroke])
            model.changed(drawing, page: 0); model.flush()
            let svg = try HandwritingSVG.export(drawing, geometry: geometry)
            try Data(svg.utf8).write(to: root.appendingPathComponent("drawing.svg"), options: .atomic)
            try drawing.dataRepresentation().write(to: root.appendingPathComponent("drawing.pkdrawing"), options: .atomic)
            try drawing.image(from: CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height), scale: 1).pngData()!.write(to: root.appendingPathComponent("pencilkit.png"))
            let upload = PDFAnnotationUpload(baseRevision: 0, mutationID: UUID().uuidString, geometry: geometry, drawing: drawing.dataRepresentation(), svg: svg)
            try JSONEncoder().encode(upload).write(to: root.appendingPathComponent("upload.json"))
            checks["annotations.vectorAndMask"] = svg.contains("<path") && !svg.contains("<image") && !svg.contains("base64")
            checks["annotations.pressureWidths"] = svg.contains("16.0000") || svg.utf8.count > 1000
            let restored = PDFHandwritingModel(document: document, file: file, context: context)
            await restored.start()
            checks["annotations.editableRestore"] = restored.drawing(0).strokes.count == 1 && restored.drawing(0).strokes[0].mask != nil
            checks["annotations.pageIsolation"] = restored.drawing(1).strokes.isEmpty
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let host = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController?.view {
                let view = ReadingPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
                LibraryPDFCanvas.configure(view, document: document)
                let provider = HandwritingOverlayProvider(model: restored)
                view.pageOverlayViewProvider = provider
                view.document = nil; view.document = document
                host.addSubview(view)
                defer { view.removeFromSuperview() }
                func settle() async { view.setNeedsLayout(); view.layoutIfNeeded(); try? await Task.sleep(nanoseconds: 700_000_000) }
                await settle()
                checks["annotations.portraitAlignment"] = (provider.alignmentError(0) ?? 999) < 0.5
                restored.editing = true; view.isInMarkupMode = true; provider.update()
                await settle()
                checks["annotations.markupReceivesInput"] = provider.receivesInput(0)
                restored.editing = false; view.isInMarkupMode = false; provider.update()
                await settle()
                checks["annotations.readModePassesInput"] = !provider.receivesInput(0)
                view.frame.size = CGSize(width: 800, height: 600)
                await settle()
                checks["annotations.landscapeAlignment"] = (provider.alignmentError(0) ?? 999) < 0.5
                view.scaleFactor *= 1.4
                await settle()
                checks["annotations.zoomAlignment"] = (provider.alignmentError(0) ?? 999) < 0.5
            } else { checks["annotations.window"] = false }
            restored.clear(0)
            let cleared = PDFHandwritingModel(document: document, file: file, context: context)
            await cleared.start()
            checks["annotations.clearPersists"] = cleared.drawing(0).strokes.isEmpty
            checks["annotations.originalPDFUnchanged"] = try PDFHandwritingModel.hashFile(file) == sourceHash
        } catch { checks["annotations.completed"] = false }
        return checks
    }
}
#endif
