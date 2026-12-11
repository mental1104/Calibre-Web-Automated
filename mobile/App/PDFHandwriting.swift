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

/// Export PencilKit's rendered ink and eraser mask, including translucent marker and pencil texture.
enum HandwritingSVG {
    static func number(_ value: CGFloat) -> String {
        // Keep identical four-decimal precision without wasting upload budget on trailing zeroes.
        var result=String(format:"%.4f",locale:Locale(identifier:"en_US_POSIX"),Double(value))
        while result.last == "0" {result.removeLast()}
        if result.last == "." {result.removeLast()}
        return result == "-0" ? "0" : result
    }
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
    /// 将 drawing 按 geometry 导出惰性矢量 SVG；为密集笔迹保留上限，正文与笔迹归档合计仍受 16 MB 请求限制。
    static func export(_ drawing: PKDrawing, geometry: PDFPageGeometry) throws -> String {
        var body = ""
        for stroke in drawing.strokes {
            try Task.checkCancellation()
            guard [.pen, .pencil, .marker].contains(stroke.ink.inkType) else { throw PDFAnnotationError.invalidResponse }
            body += try autoreleasepool { try vectorStroke(stroke, geometry: geometry) }
            guard body.utf8.count <= 11_990_000 else { throw PDFAnnotationError.invalidResponse }
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(geometry.width) \(geometry.height)\">\(body)</svg>"
    }
    fileprivate static func vectorStroke(_ stroke: PKStroke, geometry: PDFPageGeometry) throws -> String {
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
        // Alpha belongs to the rendered pixel, not just the ink color. Thresholding a
        // marker against the color alpha can discard its entire translucent stroke.
        func opacity(_ row: Int, _ column: Int) -> Int { (Int(pixels[(row*width+column)*4+3])+8)/17 }
        struct Span: Hashable { let left: Int; let right: Int; let opacity: Int }
        var active: [Span: (row: Int, count: Int)] = [:]
        var commands: [Int: [String]] = [:]
        func emit(_ span: Span, _ run: (row: Int, count: Int)) {
            let x = rect.minX + CGFloat(span.left)*rect.width/CGFloat(width)
            let y = rect.minY + CGFloat(run.row)*rect.height/CGFloat(height)
            let w = CGFloat(span.right-span.left)*rect.width/CGFloat(width)
            let h = CGFloat(run.count)*rect.height/CGFloat(height)
            commands[span.opacity, default: []].append("M\(number(x)) \(number(y))h\(number(w))v\(number(h))h-\(number(w))Z")
        }
        for row in 0..<height {
            var spans = Set<Span>()
            var column = 0
            while column < width {
                let level = opacity(row, column)
                if level == 0 { column += 1; continue }
                let first = column
                while column < width && opacity(row, column) == level { column += 1 }
                spans.insert(Span(left: first, right: column, opacity: level))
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
        return commands.keys.sorted().map { level in
            "<path fill=\"\(color)\" fill-opacity=\"\(number(CGFloat(level)/15))\" d=\"\(commands[level]!.joined(separator: " "))\"/>"
        }.joined()
    }

}

struct LocalHandwriting: Codable {
    var revision: Int
    var mutation: String
    var geometry: PDFPageGeometry
    var drawing: Data
    var svg: String?
    var dirty: Bool
    var pending: PDFAnnotationUpload? = nil
}

/// PencilKit drawings are immutable snapshots. Expensive image/vector conversion stays off the UI actor.
private actor HandwritingRenderer {
    private var cache: [String:String] = [:]
    private var bytes = 0
    /// 复用逐笔缓存导出 drawing；geometry 为页面坐标，返回 SVG，超出有界正文预算时抛错。
    func render(_ drawing: PKDrawing, geometry: PDFPageGeometry) throws -> String {
        var body = ""
        let shape = try JSONEncoder().encode(geometry)
        for stroke in drawing.strokes {
            try Task.checkCancellation()
            guard [.pen,.pencil,.marker].contains(stroke.ink.inkType) else { throw PDFAnnotationError.invalidResponse }
            var data = PKDrawing(strokes:[stroke]).dataRepresentation();data.append(shape)
            let key = SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
            let path: String
            if let saved = cache[key] {path=saved}
            else {
                path = try autoreleasepool {try HandwritingSVG.vectorStroke(stroke,geometry:geometry)}
                if bytes + path.utf8.count > 8_000_000 {cache.removeAll(keepingCapacity:true);bytes=0}
                cache[key]=path;bytes += path.utf8.count
            }
            body += path
            guard body.utf8.count <= 11_990_000 else {throw PDFAnnotationError.invalidResponse}
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(geometry.width) \(geometry.height)\">\(body)</svg>"
    }
}

/// 管理本机手写快照、不可变待传请求及云端版本；同步不修改 PDF 原件。
@MainActor
final class PDFHandwritingModel: ObservableObject {
    enum Ink: String, CaseIterable, Identifiable {
        case pen = "Pen", pencil = "Pencil", marker = "Highlighter"
        var id: Self { self }
        var type: PKInkingTool.InkType { switch self { case .pen: .pen; case .pencil: .pencil; case .marker: .marker } }
    }
    @Published var editing = false
    @Published var erasing = false
    @Published var ink: Ink = .pen
    @Published var ruler = false
    @Published var color = Color.red
    @Published var width = 3.0
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var status = L10n.text("Loading handwriting…")
    @Published private(set) var generation = 0
    @Published private(set) var hasConflicts = false
    private(set) var version = ""
    private var directory: URL?
    private var records: [Int: LocalHandwriting] = [:]
    @Published private(set) var webPages: [Int: PDFWebEnvelope] = [:]
    private var drawings: [Int: PKDrawing] = [:]
    private var persistedDrawings: [Int: PKDrawing] = [:]
    private var saves: [Int: Task<Void, Never>] = [:]
    private var exports: [Int: Task<Void, Never>] = [:]
    private var exportMutations: [Int:String] = [:]
    private let renderer = HandwritingRenderer()
    private var automaticSync: Task<Void, Never>?
    private var synchronization: Task<Void, Never>?
    private var synchronizeAgain=false
    private var syncKey: String?
    private var conflicts: [Int: Int] = [:]
    private var conflictRetries: [Int: Int] = [:]
    private var damaged = Set<Int>()
    private var failedWrites = Set<Int>()
    private var started = false
    let document: PDFDocument
    let file: URL
    let context: PDFAnnotationContext?

    init(document: PDFDocument, file: URL, context: PDFAnnotationContext?) {
        self.document = document; self.file = file; self.context = context
    }
    var tool: PKTool { erasing ? PKEraserTool(.bitmap) : PKInkingTool(ink.type, color: UIColor(color), width: ink == .marker ? width*4 : width) }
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
        guard let context else { status = L10n.text("Handwriting needs a library identity."); return }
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
                    persistedDrawings[page] = drawings[page]
                } catch { damaged.insert(page) }
            }
            for page in 0..<document.pageCount {
                let cached = directory!.appendingPathComponent("web-\(page).json")
                if let data = try? Data(contentsOf: cached), let value = try? JSONDecoder().decode(PDFWebEnvelope.self, from: data), value.file_version == version, value.geometry == geometry(page) { webPages[page] = value }
            }
            ready = true; generation += 1
            syncKey=AnnotationSyncCenter.shared.register(context:context,file:file,format:"PDF",version:version) { [weak self] in
                guard let self,self.context?.client != nil else{return false};await self.synchronize();return true
            }
            status = damaged.isEmpty ? L10n.text("Annotations saved locally · pending upload") : L10n.text("A local page could not be loaded. Its file has been kept.")
            if context.client != nil { await synchronize() }
        } catch { status = L10n.format("Could not open handwriting storage. %@", error.localizedDescription) }
    }
    func drawing(_ page: Int) -> PKDrawing { drawings[page] ?? PKDrawing() }
    func isEditable(_ page: Int) -> Bool { ready && !damaged.contains(page) }
    func changed(_ drawing: PKDrawing, page: Int) {
        guard isEditable(page), drawings[page] != drawing else { return }
        drawings[page] = drawing
        AnnotationSyncCenter.shared.editing(syncKey)
        saves[page]?.cancel()
        saves[page] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 400_000_000); self?.commit(page) } catch {}
        }
    }
    /// 将 page 的笔迹先原子落盘，再计划上传；失败时保留当前页面并显示错误。
    func commit(_ page: Int) {
        guard isEditable(page), let drawing = drawings[page] else { return }
        // Archive bytes may differ after decoding an unchanged PKDrawing.
        if persistedDrawings[page] == drawing {
            if let record=records[page],record.svg == nil,exportMutations[page] != record.mutation {export(drawing,record:record,page:page)}
            return
        }
        let geometry = geometry(page)
        let data = drawing.dataRepresentation()
        let record = LocalHandwriting(revision: records[page]?.revision ?? 0, mutation: UUID().uuidString,
                                      geometry: geometry, drawing: data, svg: nil, dirty: true, pending:records[page]?.pending)
        do { try write(record, page: page); records[page] = record; persistedDrawings[page] = drawing; failedWrites.remove(page)
            AnnotationSyncCenter.shared.edited(syncKey)
            status = L10n.text("Annotations saved locally · pending upload")
            export(drawing,record:record,page:page)
        } catch { failedWrites.insert(page); status = L10n.text("Could not save handwriting. Keep this page open and retry.");AnnotationSyncCenter.shared.failed(syncKey,error:status) }
    }
    private func export(_ drawing:PKDrawing,record:LocalHandwriting,page:Int) {
        let mutation=record.mutation,geometry=record.geometry,renderer=renderer
        exports[page]?.cancel();exportMutations[page]=mutation
        exports[page]=Task { [weak self] in
            do {
                let svg=try await renderer.render(drawing,geometry:geometry)
                guard let self else{return}
                while let current=self.records[page],current.mutation == mutation {
                    try Task.checkCancellation()
                    var latest=current;latest.svg=svg
                    let encoded=try await Task.detached(priority:.utility) {try JSONEncoder().encode(latest)}.value
                    guard let head=self.records[page],head.mutation == mutation else{return}
                    // A network acknowledgement can advance the revision while encoding.
                    guard head.revision==current.revision,head.pending?.mutation_id==current.pending?.mutation_id,head.dirty==current.dirty else{continue}
                    guard let directory=self.directory else{throw PDFAnnotationError.invalidResponse}
                    try encoded.write(to:directory.appendingPathComponent("\(page).json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                    self.records[page]=latest;self.exportMutations.removeValue(forKey:page)
                    if !self.busy {self.scheduleSync()}
                    return
                }
            } catch {
                guard let self,self.records[page]?.mutation == mutation else{return}
                self.exportMutations.removeValue(forKey:page)
                self.status=L10n.text("Drawing saved locally. SVG export needs retry.")
            }
        }
    }
    /// Await the current exports before restoring another model or constructing an upload.
    func flushAndWait() async {
        flush()
        let pending=Array(exports.values)
        for task in pending {await task.value}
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
        try write(record, page: page); records[page] = record; drawings[page] = drawing; persistedDrawings[page] = drawing; generation += 1
    }
    /// 停笔后合并短时间内的编辑；定时任务不依赖阅读视图的 task 生命周期。
    private func scheduleSync() {
        automaticSync?.cancel()
        automaticSync=Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(750));try Task.checkCancellation() } catch{return}
            await self?.synchronize()
        }
    }
    /// 阅读结束时先落盘，再使用有限后台时间补传；上传失败仍可由书库恢复。
    func finish() {
        flush();automaticSync?.cancel()
        AnnotationSyncCenter.shared.finish { await self.flushAndWait();await self.synchronize() }
    }
    /// 复用正在进行的网络任务，并持续排空上传期间产生的新草稿；无返回值。
    func synchronize() async {
        if let synchronization {synchronizeAgain=true;await synchronization.value;return}
        let task=Task {
            defer{self.synchronization=nil}
            self.conflictRetries.removeAll()
            repeat {
                self.synchronizeAgain=false
                while await self.performSync() {}
            } while self.synchronizeAgain
        }
        synchronization=task;await task.value
    }
    /// 执行一轮双向交换；返回是否还有可继续上传的新草稿，冲突和错误返回 false。
    private func performSync() async -> Bool {
        await flushAndWait()
        guard canSync, let context, let client = context.client else { return false }
        busy = true
        defer { busy = false; hasConflicts = !conflicts.isEmpty }
        guard failedWrites.isEmpty else { AnnotationSyncCenter.shared.failed(syncKey,error:status);return false }
        let token=AnnotationSyncCenter.shared.begin(syncKey)
        status = L10n.text("Syncing handwriting…")
        do {
            let remote = try await client.annotationDocument(bookID: context.book.id)
            #if DEBUG
            PencilViewportTrace.shared.syncMetadata(["localVersion":version,"remoteVersion":remote.file_version,
                "sameBook":remote.book_uuid.lowercased() == context.book.uuid.lowercased(),"localPages":document.pageCount,
                "remotePages":remote.page_count,"sameGeometry":remote.page_count == document.pageCount && remote.pages.enumerated().allSatisfy { $0.offset < document.pageCount && $0.element == geometry($0.offset) }])
            #endif
            guard remote.book_uuid.lowercased() == context.book.uuid.lowercased(), remote.file_version == version else { throw PDFAnnotationError.differentPDF }
            let index = try await client.annotationIndex(bookID: context.book.id, version: version)
            let remoteRevisions = Dictionary(uniqueKeysWithValues: index.pages.map { ($0.page,$0.revision) })
            for page in Set(records.keys).union(remoteRevisions.keys).sorted() where page < document.pageCount {
                guard !damaged.contains(page) else { continue }
                if let record = records[page], record.dirty {
                    let upload: PDFAnnotationUpload
                    if let pending=record.pending { upload=pending }
                    else {
                        guard let svg=record.svg else {
                            if exportMutations[page] != nil {continue}
                            throw PDFAnnotationError.invalidResponse
                        }
                        upload=PDFAnnotationUpload(baseRevision:record.revision,mutationID:record.mutation,
                                                   geometry:record.geometry,drawing:record.drawing,svg:svg)
                        var staged=record;staged.pending=upload
                        try write(staged,page:page);records[page]=staged
                    }
                    do {
                        let saved = try await client.saveAnnotation(bookID: context.book.id, version: version, page: page, upload: upload)
                        guard saved.file_version == version, saved.page == page, saved.revision > upload.base_revision else { throw PDFAnnotationError.invalidResponse }
                        commit(page) // include strokes written while the request was in flight
                        if records[page]?.mutation == upload.mutation_id { try adopt(saved, page: page) }
                        else if var latest = records[page] { latest.revision = saved.revision;latest.pending=nil; try write(latest, page: page); records[page] = latest }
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
            // The owner requested local handwriting to win on revision conflicts.
            // Rebase only after a definite rejection; uncertain writes retain their mutation ID.
            for page in conflicts.keys.sorted() {
                guard (conflictRetries[page] ?? 0) < 3 else { continue }
                try await rebaseLocalConflict(page)
                conflictRetries[page,default:0] += 1
            }
            // Desktop objects have their own revision stream; never decode them as PencilKit drawings.
            let webIndex = try await client.webAnnotationIndex(bookID: context.book.id, version: version)
            for entry in webIndex.pages where entry.page >= 0 && entry.page < document.pageCount {
                if webPages[entry.page]?.revision == entry.revision { continue }
                let value = try await client.webAnnotationPage(bookID: context.book.id, version: version, page: entry.page)
                guard value.geometry == geometry(entry.page) else { throw PDFAnnotationError.invalidResponse }
                if let directory { try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("web-\(entry.page).json"), options: .atomic) }
                webPages[entry.page] = value
            }
            generation += 1
            if !damaged.isEmpty || !failedWrites.isEmpty {
                status=L10n.text("A local page could not be loaded. Its file has been kept.")
                AnnotationSyncCenter.shared.failed(syncKey,error:status);return false
            }
            status = conflicts.isEmpty ? (records.values.contains(where: { $0.dirty }) ? L10n.text("New local changes remain. Tap Sync again.") : L10n.text("Handwriting synced with Web.")) : L10n.text("Conflict: newer server handwriting exists. Your local copy is kept.")
            if conflicts.isEmpty {
                let pending=records.values.contains(where:{$0.dirty})
                AnnotationSyncCenter.shared.acknowledged(syncKey,token:token,pending:pending)
                return pending
            }
            AnnotationSyncCenter.shared.failed(syncKey,error:status,conflict:true)
        } catch {
            status = error.localizedDescription
            let blocked: Bool
            switch error { case PDFAnnotationError.differentPDF, PDFAnnotationError.conflict(_):blocked=true;default:blocked=false }
            AnnotationSyncCenter.shared.failed(syncKey,error:status,conflict:blocked)
        }
        return false
    }
    #if DEBUG
    func busyForCheck(_ value:Bool) {busy=value}
    func mutationForCheck(_ page: Int) -> String? { records[page]?.mutation }
    #endif
    /// Keep both recovery copies, then submit the latest local drawing against the fresh cloud head.
    private func rebaseLocalConflict(_ page: Int) async throws {
        guard let context, let client=context.client, let directory else { throw PDFAnnotationError.invalidResponse }
        let remote=try await client.annotationPage(bookID:context.book.id,version:version,page:page)
        guard remote.file_version == version, remote.page == page, remote.geometry == geometry(page) else { throw PDFAnnotationError.differentPDF }
        await flushAndWait()
        guard failedWrites.isEmpty, var next=records[page], next.dirty else { throw PDFAnnotationError.invalidResponse }
        let backup=directory.appendingPathComponent("conflicts")
        try FileManager.default.createDirectory(at:backup,withIntermediateDirectories:true)
        let identifier="\(page)-\(UUID().uuidString)"
        try JSONEncoder().encode(next).write(to:backup.appendingPathComponent(identifier+"-local.json"),options:.atomic)
        try JSONEncoder().encode(remote).write(to:backup.appendingPathComponent(identifier+"-cloud.json"),options:.atomic)
        next.revision=remote.revision;next.mutation=UUID().uuidString;next.pending=nil;next.dirty=true
        try write(next,page:page);records[page]=next;conflicts.removeValue(forKey:page)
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
                        var next = record; next.revision = remote.revision; next.mutation = UUID().uuidString; next.dirty = true;next.pending=nil
                        try write(next, page: page); records[page] = next
                    } else { try adopt(remote, page: page) }
                }
                conflicts.removeValue(forKey: page)
            }
            hasConflicts = !conflicts.isEmpty; busy = false
            await synchronize()
        } catch { busy = false; status = error.localizedDescription }
    }
}

#if DEBUG
/// On-device Pencil diagnostics contain viewport geometry only, never stroke points or credentials.
@MainActor
final class PencilViewportTrace {
    static let shared = PencilViewportTrace()
    private weak var canvas: PKCanvasView?
    private weak var pdfView: PDFView?
    private var timer: Timer?
    private var stop: Task<Void,Never>?
    private var rows: [[String:Any]] = []
    private var started = Date()
    private var output: URL { FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("pencil-viewport.json") }
    func begin(_ canvas: PKCanvasView, view: PDFView?) {
        guard ProcessInfo.processInfo.arguments.contains("--trace-pencil") else {return}
        stop?.cancel();timer?.invalidate()
        self.canvas=canvas;self.pdfView=view
        if rows.isEmpty { started=Date() }
        record("pencil.begin")
        timer=Timer.scheduledTimer(withTimeInterval:1.0/60,repeats:true) { [weak self] _ in self?.record("frame") }
    }
    func end() {
        record("pencil.end")
        stop=Task { [weak self] in
            do {try await Task.sleep(for:.milliseconds(800));try Task.checkCancellation()} catch{return}
            guard let self else{return};self.timer?.invalidate();self.timer=nil;self.record("settled")
            try? JSONSerialization.data(withJSONObject:self.rows,options:[.sortedKeys]).write(to:self.output,options:.atomic)
        }
    }
    func record(_ event: String) {
        guard let canvas, let pdfView else {return}
        func rect(_ value:CGRect) -> [Double] { [value.minX,value.minY,value.width,value.height].map(Double.init) }
        func point(_ value:CGPoint) -> [Double] { [Double(value.x),Double(value.y)] }
        var ancestors:[[String:Any]]=[]
        var ancestor=canvas.superview
        while let node=ancestor {
            if let scroll=node as? UIScrollView {ancestors.append(["type":String(describing:type(of:scroll)),"offset":point(scroll.contentOffset),"bounds":rect(scroll.bounds)])}
            ancestor=node.superview
        }
        let row:[String:Any] = ["t":Date().timeIntervalSince(started),"event":event,"page":canvas.tag,
            "canvasOffset":point(canvas.contentOffset),"canvasBounds":rect(canvas.bounds),"canvasFrame":rect(canvas.frame),
            "canvasWindowFrame":rect(canvas.convert(canvas.bounds,to:nil)),"pdfWindowFrame":rect(pdfView.convert(pdfView.bounds,to:nil)),
            "canvasPresentation":rect(canvas.layer.presentation()?.frame ?? canvas.frame),
            "pdfPresentation":rect(pdfView.layer.presentation()?.frame ?? pdfView.frame),
            "pdfBounds":rect(pdfView.bounds),"scale":pdfView.scaleFactor,"ancestors":ancestors,"firstResponder":canvas.isFirstResponder]
        rows.append(row);if rows.count>1800 {rows.removeFirst(rows.count-1800)}
    }
    func syncMetadata(_ value:[String:Any]) {
        let file=output.deletingLastPathComponent().appendingPathComponent("pencil-sync.json")
        try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]).write(to:file,options:.atomic)
    }
}
#endif

/// Convert three PDF crop-box points through PDFKit into the actual overlay coordinate system.
/// This handles intrinsic rotation, crop origins, zoom and PDFKit's own view transforms together.
final class HandwritingPageOverlay: UIView {
    var toolState: String?
    let canvas = PKCanvasView()
    let webLayer = UIView()
    private var webItems: [PDFWebItem] = []
    weak var pdfView: PDFView?
    weak var page: PDFPage?
    let geometry: PDFPageGeometry
    init(geometry: PDFPageGeometry) {
        self.geometry = geometry
        super.init(frame: .zero)
        backgroundColor = .clear
        canvas.backgroundColor = .clear; canvas.isOpaque = false
        canvas.drawingPolicy = UIDevice.current.userInterfaceIdiom == .phone ? .anyInput : .pencilOnly; canvas.maximumSupportedContentVersion = .version2; canvas.isScrollEnabled = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.contentInset = .zero
        canvas.contentSize = CGSize(width: geometry.width, height: geometry.height)
        webLayer.isUserInteractionEnabled = false
        addSubview(webLayer)
        addSubview(canvas)
    }
    func setWebItems(_ items: [PDFWebItem]) {
        webLayer.layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        for item in items {
            for rect in item.rects where rect.count == 4 {
                let bounds = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
                let shape = CAShapeLayer()
                if item.kind == "highlight" {
                    shape.path = UIBezierPath(rect: bounds).cgPath; shape.fillColor = UIColor.systemYellow.withAlphaComponent(0.32).cgColor
                } else if item.kind == "underline" {
                    let path = UIBezierPath(); path.move(to: CGPoint(x: bounds.minX, y: bounds.maxY)); path.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY))
                    shape.path = path.cgPath; shape.strokeColor = UIColor.systemRed.cgColor; shape.lineWidth = 1.5
                } else {
                    shape.path = UIBezierPath(roundedRect: CGRect(x: bounds.minX, y: bounds.minY, width: 14, height: 14), cornerRadius: 2).cgPath
                    shape.fillColor = UIColor.systemBlue.cgColor
                }
                webLayer.layer.addSublayer(shape)
            }
        }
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
        webLayer.bounds = canvas.bounds; webLayer.transform = canvas.transform; webLayer.center = canvas.center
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
        overlay.canvas.accessibilityIdentifier = "handwritingCanvas-\(index)"
        overlay.canvas.accessibilityLabel = L10n.text("Handwriting canvas")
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
        if overlay.canvas.drawing != drawing { overlay.canvas.drawing = drawing }
        overlay.setWebItems(model.webPages[page]?.items ?? [])
        let toolState="\(model.erasing)|\(model.ink.rawValue)|\(model.color)|\(model.width)"
        if overlay.toolState != toolState {overlay.canvas.tool=model.tool;overlay.toolState=toolState}
        if overlay.canvas.isRulerActive != (model.editing && model.ruler) {overlay.canvas.isRulerActive=model.editing && model.ruler}
        overlay.canvas.isAccessibilityElement = model.editing
        overlay.canvas.accessibilityElementsHidden = !model.editing
        overlay.canvas.accessibilityValue = L10n.format("%lld strokes",Int64(drawing.strokes.count))
        overlay.isUserInteractionEnabled = model.editing && model.isEditable(page)
        applying = false
        overlay.setNeedsLayout()
    }
    func layoutOverlays() {
        for overlay in overlays.values { overlay.setNeedsLayout(); overlay.layoutIfNeeded() }
    }
    func update() { for (page, overlay) in overlays { configure(overlay, page: page) } }
    #if DEBUG
    var rulerIsActive: Bool { !overlays.isEmpty && overlays.values.allSatisfy { $0.canvas.isRulerActive } }
    func receivesInput(_ index: Int) -> Bool {
        guard let overlay = overlays[index], let view = overlay.pdfView else { return false }
        let center = CGPoint(x: overlay.geometry.width/2, y: overlay.geometry.height/2)
        let point = overlay.canvas.convert(center, to: view)
        let hit = view.hitTest(point, with: nil)
        return hit === overlay.canvas || hit?.isDescendant(of: overlay.canvas) == true
    }
    func alignmentError(_ index: Int) -> CGFloat? {
        guard let overlay = overlays[index], let view = overlay.pdfView, let page = overlay.page else { return nil }
        let box = overlay.geometry.crop_box
        let canonical = [CGPoint.zero, CGPoint(x: overlay.geometry.width, y: 0), CGPoint(x: 0, y: overlay.geometry.height)]
        let pdf = [CGPoint(x: box[0], y: box[3]), CGPoint(x: box[2], y: box[3]), CGPoint(x: box[0], y: box[1])]
        return zip(canonical, pdf).map { source, target in
            let actual = overlay.canvas.convert(source, to: view), expected = view.convert(target, from: page)
            return hypot(actual.x-expected.x, actual.y-expected.y)
        }.max()
    }
    #endif
    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        (overlays[canvasView.tag]?.pdfView as? ReadingPDFView)?.pencilBegan()
        #if DEBUG
        PencilViewportTrace.shared.begin(canvasView,view:overlays[canvasView.tag]?.pdfView)
        #endif
    }
    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        (overlays[canvasView.tag]?.pdfView as? ReadingPDFView)?.pencilEnded()
        #if DEBUG
        PencilViewportTrace.shared.end()
        #endif
    }
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !applying else { return }
        #if DEBUG
        PencilViewportTrace.shared.record("drawing.changed")
        #endif
        model.changed(canvasView.drawing, page: canvasView.tag)
        canvasView.accessibilityValue = L10n.format("%lld strokes",Int64(canvasView.drawing.strokes.count))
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
            model.changed(drawing, page: 0); await model.flushAndWait()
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
            let unchangedMutation = restored.mutationForCheck(0)
            await restored.flushAndWait()
            checks["annotations.noOpRestoreFlush"] = unchangedMutation == restored.mutationForCheck(0)
            checks["annotations.archiveRoundTripEquality"] = drawing == (try PKDrawing(data:drawing.dataRepresentation()))
            checks["annotations.editableRestore"] = restored.drawing(0).strokes.count == 1 && restored.drawing(0).strokes[0].mask != nil
            checks["annotations.pageIsolation"] = restored.drawing(1).strokes.isEmpty
            let marker = PKStroke(ink: PKInk(.marker,color:UIColor.yellow.withAlphaComponent(0.35)),path:PKStrokePath(controlPoints:points,creationDate:Date()))
            let pencil = PKStroke(ink: PKInk(.pencil,color:.blue),path:PKStrokePath(controlPoints:points,creationDate:Date()))
            let mixed = PKDrawing(strokes:[marker,pencil])
            let markerSVG = try HandwritingSVG.export(PKDrawing(strokes:[marker]),geometry:geometry)
            let pencilSVG = try HandwritingSVG.export(PKDrawing(strokes:[pencil]),geometry:geometry)
            try Data(markerSVG.utf8).write(to:root.appendingPathComponent("marker.svg"),options:.atomic)
            try Data(pencilSVG.utf8).write(to:root.appendingPathComponent("pencil.svg"),options:.atomic)
            try PKDrawing(strokes:[marker]).image(from:CGRect(x:0,y:0,width:geometry.width,height:geometry.height),scale:1).pngData()!.write(to:root.appendingPathComponent("marker.png"))
            try PKDrawing(strokes:[pencil]).image(from:CGRect(x:0,y:0,width:geometry.width,height:geometry.height),scale:1).pngData()!.write(to:root.appendingPathComponent("pencil.png"))
            checks["annotations.translucentMarkerExport"] = markerSVG.contains("<path") && !markerSVG.contains("fill-opacity=\"1.0000\"")
            checks["annotations.pencilTextureExport"] = pencilSVG.contains("<path") && pencilSVG.contains("fill-opacity")
            restored.changed(mixed,page:1);await restored.flushAndWait()
            let mixedRestore = PDFHandwritingModel(document:document,file:file,context:context)
            await mixedRestore.start()
            checks["annotations.additionalInksRestore"] = mixedRestore.drawing(1).strokes.map(\.ink.inkType) == [.marker,.pencil]
            restored.ink = .marker
            checks["annotations.markerTool"] = (restored.tool as? PKInkingTool)?.inkType == .marker
            restored.ink = .pencil
            checks["annotations.pencilTool"] = (restored.tool as? PKInkingTool)?.inkType == .pencil
            restored.ink = .pen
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
                restored.ruler = true; provider.update()
                checks["annotations.rulerEnabled"] = provider.rulerIsActive
                restored.ruler = false; provider.update()
                checks["annotations.rulerDisabled"] = !provider.rulerIsActive
                await settle()
                checks["annotations.markupReceivesInput"] = provider.receivesInput(0)
                restored.busyForCheck(true);provider.update()
                checks["annotations.inputDuringUpload"] = provider.receivesInput(0)
                restored.busyForCheck(false)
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
            // Exercise the complete SwiftUI reader with its navigation and bottom bars.
            // The standalone PDFView checks above cannot reveal a late page-controller offset.
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               let parent = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
                let hosting = UIHostingController(rootView: LibraryPDFReader(file: file, title: "Annotation layout check", annotationContext: context, annotationModel: restored))
                hosting.modalPresentationStyle = .fullScreen
                parent.present(hosting, animated: false)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
                let view = descendants(hosting.view).compactMap { $0 as? ReadingPDFView }.first
                let provider = view?.pageOverlayViewProvider as? HandwritingOverlayProvider
                checks["annotations.navigationLayout"] = (provider?.alignmentError(0) ?? 999) < 0.5
                restored.editing = true
                try? await Task.sleep(for: .seconds(1))
                if let view {
                    func scrollViews(_ node: UIView) -> [UIScrollView] {
                        if node is PKCanvasView { return [] }
                        return (node as? UIScrollView).map { [$0] + node.subviews.flatMap(scrollViews) } ?? node.subviews.flatMap(scrollViews)
                    }
                    let scrolls = scrollViews(view)
                    checks["annotations.iPadMarkupAllowsFingerBetweenStrokes"] = scrolls.contains { $0.isScrollEnabled }
                    view.pencilBegan()
                    checks["annotations.iPadPencilLocksNavigation"] = !scrolls.isEmpty && scrolls.allSatisfy { !$0.isScrollEnabled && $0.pinchGestureRecognizer?.isEnabled != true }
                    view.pencilEnded()
                    try? await Task.sleep(for:.milliseconds(100))
                    checks["annotations.palmGracePeriod"] = scrolls.allSatisfy { !$0.isScrollEnabled }
                    view.pencilBegan();view.pencilEnded()
                    try? await Task.sleep(for:.milliseconds(450))
                    checks["annotations.fingerNavigationResumesAfterLift"] = scrolls.contains { $0.isScrollEnabled }
                    let countBefore=view.pageNavigationCount
                    let anchorBefore=view.snapshot()
                    var maxDrift=0.0
                    for editing in [false,true,false,true] {
                        restored.editing=editing
                        for _ in 0..<20 {
                            try? await Task.sleep(for:.milliseconds(16))
                            if let before=anchorBefore,let after=view.snapshot(),before.page == after.page {maxDrift=max(maxDrift,abs(before.y-after.y))}
                        }
                    }
                    checks["annotations.modeSwitchDoesNotJumpToPageTop"] = view.pageNavigationCount == countBefore
                    checks["annotations.modeSwitchKeepsVisualAnchor"] = maxDrift < 0.02
                    if let sync=view.reading?.progressSync {
                        let initialFrame=view.convert(view.bounds,to:nil)
                        var maxDelta:CGFloat=0
                        for message in [nil,L10n.text("Saved on this device · waiting to sync"),nil,"Viewport regression: retry sync",nil] as [String?] {
                            sync.messageForViewportCheck(message)
                            for _ in 0..<15 {
                                try? await Task.sleep(for:.milliseconds(16))
                                let frame=view.convert(view.bounds,to:nil)
                                maxDelta=max(maxDelta,abs(frame.minY-initialFrame.minY),abs(frame.height-initialFrame.height))
                            }
                        }
                        checks["annotations.readingSyncBannerKeepsViewport"] = maxDelta < 0.5
                    }
                    let initialSize = view.bounds.size
                    let initialScale = view.scaleFactor
                    var sizes: [String] = []
                    var maxHeightDelta: CGFloat = 0
                    var maxScaleDelta: CGFloat = 0
                    let center = AnnotationSyncCenter.shared
                    let key = center.register(context:context,file:file,format:"PDF",version:sourceHash,retry:{false})
                    for _ in 0..<3 {
                        center.editing(key)
                        for _ in 0..<12 {
                            try? await Task.sleep(for:.milliseconds(16))
                            maxHeightDelta = max(maxHeightDelta,abs(view.bounds.height-initialSize.height))
                            maxScaleDelta = max(maxScaleDelta,abs(view.scaleFactor-initialScale))
                            if sizes.last != "\(view.bounds.size)" {sizes.append("\(view.bounds.size)")}
                        }
                        center.edited(key)
                        let token = center.begin(key)
                        for _ in 0..<12 {
                            try? await Task.sleep(for:.milliseconds(16))
                            maxHeightDelta = max(maxHeightDelta,abs(view.bounds.height-initialSize.height))
                            maxScaleDelta = max(maxScaleDelta,abs(view.scaleFactor-initialScale))
                            if sizes.last != "\(view.bounds.size)" {sizes.append("\(view.bounds.size)")}
                        }
                        center.acknowledged(key,token:token,pending:false)
                        try? await Task.sleep(for:.milliseconds(200))
                    }
                    checks["annotations.syncKeepsViewportSize"] = maxHeightDelta < 0.5
                    checks["annotations.syncKeepsZoom"] = maxScaleDelta < 0.001
                    let report: [String:Any] = ["sizes":sizes,"initialSize":"\(initialSize)","maxHeightDelta":maxHeightDelta,"maxScaleDelta":maxScaleDelta]
                    try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("viewport-diagnostic.json"))
                    restored.editing = false
                    try? await Task.sleep(for:.milliseconds(500))
                    checks["annotations.readRestoresNavigation"] = scrollViews(view).contains { $0.isScrollEnabled }
                    view.setFingerDrawing(isPhone:true,editing:true)
                    checks["annotations.phoneTwoFingerNavigation"] = scrollViews(view).allSatisfy { $0.panGestureRecognizer.minimumNumberOfTouches == 2 }
                    view.setFingerDrawing(isPhone:true,editing:false)
                    checks["annotations.phoneReadRestoresNavigation"] = scrollViews(view).contains { $0.panGestureRecognizer.minimumNumberOfTouches == 1 }
                }
                hosting.dismiss(animated: false)
            } else { checks["annotations.navigationLayout"] = false }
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

#if DEBUG
/// An opt-in walkthrough on an untouched page of a real library PDF. No credentials are exported.
@MainActor
enum LiveAnnotationExperience {
    static func run(client: LibraryClient, account: LibraryAccount) async {
        let manager = FileManager.default
        let root = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("real-annotation-experience")
        var state: [String: Any] = ["phase": "starting", "physicalPencilExercised": false]
        var lastRevision = 0
        var chosenPage = 20
        var selected: LibraryBook?
        var version = ""
        var temporary: URL?
        var controller: UIViewController?
        var model: PDFHandwritingModel?
        func saveState(_ phase: String) {
            state["phase"] = phase
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys, .prettyPrinted]) {
                try? data.write(to: root.appendingPathComponent("state.json"), options: .atomic)
            }
        }
        func pause(_ stage: Int) async {
            let signal = root.appendingPathComponent("advance-\(stage).json")
            for _ in 0..<360 {
                if manager.fileExists(atPath: signal.path) { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        func settle() async { try? await Task.sleep(nanoseconds: 800_000_000) }
        func allViews(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(allViews) }
        func capture(_ name: String) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: { $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try? image.pngData()?.write(to: root.appendingPathComponent(name), options: .atomic)
        }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            for stage in 1...3 {
                let signal = root.appendingPathComponent("advance-\(stage).json")
                if manager.fileExists(atPath: signal.path) { try manager.removeItem(at: signal) }
            }
            saveState("selecting-document")
            let books = try await client.books(query: "The C Programming Language", limit: 30)
            guard let book = books.rows.first(where: { $0.id == 138 }) else { throw LibraryReadError.missingBook }
            selected = book
            let metadata = try await client.annotationDocument(bookID: book.id)
            version = metadata.file_version
            state["bookID"] = book.id; state["title"] = book.title; state["pageCount"] = metadata.page_count
            state["sourceHeaders"] = try await client.experiencePDFHeaders(bookID: book.id)
            guard metadata.page_count > chosenPage else { throw PDFAnnotationError.invalidResponse }
            var pristine = false
            for page in chosenPage..<min(chosenPage+10, metadata.page_count) {
                let envelope = try await client.annotationPage(bookID: book.id, version: version, page: page)
                if envelope.revision == 0 && envelope.drawing.isEmpty { chosenPage = page; pristine = true; break }
            }
            guard pristine else { throw PDFAnnotationError.invalidResponse }
            state["page"] = chosenPage + 1
            saveState("downloading-original-pdf")
            let downloaded = try await client.download(book: book, format: "PDF") { _ in }
            temporary = downloaded
            guard try PDFHandwritingModel.hashFile(downloaded) == version else { throw PDFAnnotationError.differentPDF }
            let file = root.appendingPathComponent("book.pdf")
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            try manager.copyItem(at: downloaded, to: file)
            try Data(try await client.experienceReaderHTML(bookID: book.id)).write(to: root.appendingPathComponent("reader.html"))
            guard let document = PDFDocument(url: file), !document.isLocked else { throw BookDownloadError.invalidFile }
            state["downloadAndOriginalHash"] = true
            state["pageHasSelectableText"] = !(document.page(at: chosenPage)?.string?.isEmpty ?? true)
            let context = PDFAnnotationContext(book: book, server: account.server,
                                               username: account.username + "|isolated-live-experience|" + UUID().uuidString, client: client)
            let handwriting = PDFHandwritingModel(document: document, file: file, context: context)
            model = handwriting
            await handwriting.start()
            state["modelReady"] = handwriting.ready; state["modelStatus"] = handwriting.status
            state["initialLocalStrokes"] = handwriting.drawing(chosenPage).strokes.count
            saveState("opening-real-reader")
            guard handwriting.ready, handwriting.drawing(chosenPage).strokes.isEmpty else { throw PDFAnnotationError.invalidResponse }
            let reader = LibraryPDFReader(file: file, title: book.title, annotationContext: context, annotationModel: handwriting)
            let hosting = UIHostingController(rootView: reader)
            hosting.modalPresentationStyle = .fullScreen
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let parent = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { throw PDFAnnotationError.invalidResponse }
            parent.present(hosting, animated: false); controller = hosting
            await settle()
            state["readerPresented"] = hosting.presentingViewController != nil
            state["readerViewCount"] = allViews(hosting.view).count
            saveState("locating-reader-canvas")
            guard let pdfView = allViews(hosting.view).compactMap({ $0 as? ReadingPDFView }).first else { throw PDFAnnotationError.invalidResponse }
            pdfView.go(to: document.page(at: chosenPage)!)
            await settle()
            handwriting.editing = true
            await settle()
            var targetOverlay: HandwritingPageOverlay?
            for _ in 0..<12 {
                targetOverlay = allViews(hosting.view).compactMap({ $0 as? HandwritingPageOverlay }).first(where: { $0.canvas.tag == chosenPage })
                if targetOverlay != nil { break }
                await settle()
            }
            state["overlayPages"] = allViews(hosting.view).compactMap({ $0 as? HandwritingPageOverlay }).map { $0.canvas.tag }
            state["visiblePage"] = pdfView.currentPage.map { pdfView.document?.index(for: $0) ?? -1 } ?? -1
            state["providerInstalled"] = pdfView.pageOverlayViewProvider != nil
            guard let overlay = targetOverlay else { throw PDFAnnotationError.invalidResponse }
            state["actualReaderOnTargetPage"] = pdfView.currentPage.map { pdfView.document?.index(for: $0) == chosenPage } ?? false
            state["markupInputEnabled"] = pdfView.isInMarkupMode && overlay.isUserInteractionEnabled
            let geometry = handwriting.geometry(chosenPage)
            let w = geometry.width, h = geometry.height
            func stroke(_ positions: [CGPoint], color: UIColor, width: Double, mask: UIBezierPath? = nil) -> PKStroke {
                let points = positions.enumerated().map { index, point in
                    PKStrokePoint(location: point, timeOffset: Double(index)*0.05,
                                  size: CGSize(width: width, height: width), opacity: 1, force: 1, azimuth: 0, altitude: .pi/2)
                }
                return PKStroke(ink: PKInk(.pen, color: color), path: PKStrokePath(controlPoints: points, creationDate: Date()), transform: .identity, mask: mask)
            }
            let underline = (0...20).map { value in CGPoint(x: w*(0.12+Double(value)*0.027), y: h*0.12 + sin(Double(value)*0.4)*2) }
            let circle = (0...36).map { value in CGPoint(x: w*0.5 + cos(Double(value)*2 * .pi/36)*w*0.15, y: h*0.32 + sin(Double(value)*2 * .pi/36)*h*0.055) }
            let red = stroke(underline, color: .red, width: 4)
            let blue = stroke(circle, color: .blue, width: 3)
            saveState("injecting-strokes")
            overlay.canvas.drawing = PKDrawing(strokes: [red,blue])
            await settle(); handwriting.flush()
            state["injectedLocalStrokes"] = handwriting.drawing(chosenPage).strokes.count
            saveState("checking-injected-strokes")
            guard handwriting.drawing(chosenPage).strokes.count == 2 else { throw PDFAnnotationError.invalidResponse }
            await handwriting.synchronize()
            func exportStage(_ stage: Int) async throws -> PDFAnnotationEnvelope {
                let envelope = try await client.annotationPage(bookID: book.id, version: version, page: chosenPage)
                let index = try await client.annotationIndex(bookID: book.id, version: version)
                let pages = try JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata.pages))
                let meta: [String: Any] = ["book_uuid": metadata.book_uuid, "file_version": version, "page_count": metadata.page_count, "pages": pages]
                try JSONSerialization.data(withJSONObject: meta).write(to: root.appendingPathComponent("metadata.json"), options: .atomic)
                let listing: [String: Any] = ["pages": index.pages.map { ["page":$0.page,"revision":$0.revision] }]
                try JSONSerialization.data(withJSONObject: listing).write(to: root.appendingPathComponent("stage-\(stage)-index.json"), options: .atomic)
                try JSONEncoder().encode(envelope).write(to: root.appendingPathComponent("stage-\(stage)-page.json"), options: .atomic)
                capture("ipad-stage-\(stage).png")
                let diagnostic = allViews(overlay).map { "\(type(of:$0)) frame=\($0.frame) bounds=\($0.bounds)" }.joined(separator: "\n")
                try diagnostic.write(to: root.appendingPathComponent("overlay-layout.txt"), atomically: true, encoding: .utf8)
                state["canvasOffset"] = "\(overlay.canvas.contentOffset)"
                state["canvasInset"] = "\(overlay.canvas.adjustedContentInset)"
                state["overlayFrame"] = "\(overlay.frame)"
                state["overlayBounds"] = "\(overlay.bounds)"
                state["canvasTransform"] = "\(overlay.canvas.transform)"
                state["canvasCenterInPDF"] = "\(overlay.canvas.convert(CGPoint(x:w*0.5,y:h*0.32),to:pdfView))"
                state["expectedCenterInPDF"] = "\(pdfView.convert(CGPoint(x:geometry.crop_box[0]+w*0.5,y:geometry.crop_box[3]-h*0.32),from:document.page(at:chosenPage)!))"
                return envelope
            }
            saveState("exporting-first-sync")
            let first = try await exportStage(1)
            state["observedRevision"] = first.revision
            state["observedServerStrokes"] = try PKDrawing(data: first.drawing).strokes.count
            saveState("checking-first-sync")
            guard first.revision == 1, (try PKDrawing(data: first.drawing)).strokes.count == 2 else { throw PDFAnnotationError.invalidResponse }
            lastRevision = first.revision
            state["firstSyncRevision"] = first.revision; state["twoStrokesReachedServer"] = true
            handwriting.editing = false
            let unchangedLocal = handwriting.drawing(chosenPage).dataRepresentation()
            saveState("stage-1-ready"); await pause(1)
            guard handwriting.drawing(chosenPage).dataRepresentation() == unchangedLocal,
                  try await client.annotationPage(bookID: book.id, version: version, page: chosenPage).revision == lastRevision else { throw PDFAnnotationError.conflict(lastRevision) }
            let mask = UIBezierPath(rect: CGRect(x: 0, y: 0, width: w, height: h))
            mask.append(UIBezierPath(rect: CGRect(x: w*0.37, y: h*0.08, width: w*0.07, height: h*0.08)))
            mask.usesEvenOddFillRule = true
            let erased = PKStroke(ink: red.ink, path: red.path, transform: red.transform, mask: mask)
            overlay.canvas.drawing = PKDrawing(strokes: [erased,blue])
            await settle(); handwriting.flush(); await handwriting.synchronize()
            let second = try await exportStage(2)
            guard second.revision == 2, (try PKDrawing(data: second.drawing)).strokes.first?.mask != nil else { throw PDFAnnotationError.invalidResponse }
            lastRevision = second.revision
            state["eraseSyncRevision"] = second.revision; state["editableMaskReachedServer"] = true
            let expectedSecond = handwriting.drawing(chosenPage).dataRepresentation()
            saveState("stage-2-ready"); await pause(2)
            guard handwriting.drawing(chosenPage).dataRepresentation() == expectedSecond,
                  try await client.annotationPage(bookID: book.id, version: version, page: chosenPage).revision == lastRevision else { throw PDFAnnotationError.conflict(lastRevision) }
            handwriting.clear(chosenPage); await handwriting.synchronize()
            let third = try await exportStage(3)
            guard third.revision == 3, (try PKDrawing(data: third.drawing)).strokes.isEmpty, !third.svg.contains("<path") else { throw PDFAnnotationError.invalidResponse }
            lastRevision = third.revision
            state["clearSyncRevision"] = third.revision; state["testInkCleared"] = true
            state["originalPDFUnchanged"] = try PDFHandwritingModel.hashFile(file) == version
            state["pageTextStillSelectable"] = !(document.page(at: chosenPage)?.string?.isEmpty ?? true)
            saveState("stage-3-ready"); await pause(3)
            hosting.dismiss(animated: false); await settle()
            let normalContext = PDFAnnotationContext(book: book, server: account.server, username: account.username, client: client)
            let normalReader = UIHostingController(rootView: LibraryPDFReader(file: file, title: book.title, annotationContext: normalContext))
            normalReader.modalPresentationStyle = .fullScreen
            parent.present(normalReader, animated: false); controller = normalReader
            await settle()
            if let view = allViews(normalReader.view).compactMap({ $0 as? ReadingPDFView }).first, let page = view.document?.page(at: chosenPage) { view.go(to: page) }
            saveState("complete")
        } catch {
            state["error"] = error.localizedDescription
            capture("failure.png")
            // Never overwrite a concurrent edit. Recovery is restricted to our known last revision.
            if let selected, !version.isEmpty, lastRevision > 0, let model,
               let latest = try? await client.annotationPage(bookID: selected.id, version: version, page: chosenPage), latest.revision == lastRevision {
                model.clear(chosenPage); await model.synchronize()
                state["cleanupAttempted"] = true
            }
            controller?.dismiss(animated: false)
            saveState("failed")
        }
        if let temporary { try? manager.removeItem(at: temporary) }
    }
}
#endif

#if DEBUG
@MainActor
enum HandwritingLatencyDeviceCheck {
    static func run() async {
        let root=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("handwriting-latency-check")
        var report:[String:Any]=[:]
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            let file=root.appendingPathComponent("fixture.pdf")
            try UIGraphicsPDFRenderer(bounds:CGRect(x:0,y:0,width:612,height:792)).pdfData{ctx in ctx.beginPage()}.write(to:file)
            let document=PDFDocument(url:file)!
            let book=LibraryBook(id:1,uuid:UUID().uuidString,title:"Latency fixture",authors:"Fixture",series:nil,series_index:nil)
            let context=PDFAnnotationContext(book:book,server:URL(string:"https://latency.example")!,username:UUID().uuidString,client:nil)
            let model=PDFHandwritingModel(document:document,file:file,context:context);await model.start()
            var strokes:[PKStroke]=[]
            for line in 0..<12 {
                var points:[PKStrokePoint]=[]
                for n in 0..<24 {
                    let x:CGFloat=40+CGFloat(line%5)*100+CGFloat(n)*2
                    let y:CGFloat=40+CGFloat(line/5)*45+CGFloat(sin(Double(n)*0.6))*12
                    points.append(PKStrokePoint(location:CGPoint(x:x,y:y),timeOffset:Double(n)*0.01,size:CGSize(width:3,height:3),opacity:1,force:1,azimuth:0,altitude:.pi/2))
                }
                strokes.append(PKStroke(ink:PKInk(.pen,color:.blue),path:PKStrokePath(controlPoints:points,creationDate:Date())))
            }
            let drawing=PKDrawing(strokes:strokes),geometry=model.geometry(0)
            var start=CFAbsoluteTimeGetCurrent();_ = try HandwritingSVG.export(drawing,geometry:geometry)
            report["previousSynchronousExportMS"]=(CFAbsoluteTimeGetCurrent()-start)*1000
            model.changed(drawing,page:0);start=CFAbsoluteTimeGetCurrent();model.flush()
            report["mainActorCommitMS"]=(CFAbsoluteTimeGetCurrent()-start)*1000
            var finished=false,maxGap=0.0,ticks=0
            let worker=Task {await model.flushAndWait();finished=true}
            while !finished {
                let before=CFAbsoluteTimeGetCurrent();try await Task.sleep(for:.milliseconds(8))
                maxGap=max(maxGap,(CFAbsoluteTimeGetCurrent()-before)*1000);ticks += 1
            }
            await worker.value
            report["maxMainActorProbeIntervalMS"]=maxGap;report["probeTicks"]=ticks
            let restored=PDFHandwritingModel(document:document,file:file,context:context);await restored.start()
            report["allStrokesRestored"]=restored.drawing(0).strokes.count==12
            report["passed"]=(report["mainActorCommitMS"] as! Double)<50 && maxGap<100 && ticks>0 && restored.drawing(0).strokes.count==12
        } catch {report["passed"]=false;report["error"]=error.localizedDescription}
        try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("result.json"))
    }
}

/// 真机隔离验收：运行真实 PencilKit、本机队列和 LibraryClient，HTTP 由测试协议接管。
@MainActor
enum AnnotationAutosyncDeviceCheck {
    /// 等待 condition 成为真，最多十秒；超时抛出测试错误，不把计划执行当成通过。
    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 { if condition(){return};try await Task.sleep(for:.milliseconds(100)) }
        throw NSError(domain:"AnnotationAutosyncCheck",code:1,userInfo:[NSLocalizedDescriptionKey:"Timed out waiting for annotation state"])
    }
    /// 构造一条位于 offset 水平坐标的可导出笔迹，返回独立的 PencilKit stroke。
    private static func stroke(_ offset: CGFloat) -> PKStroke {
        let points=(0..<4).map { index in PKStrokePoint(location:CGPoint(x:offset+CGFloat(index)*10,y:70),timeOffset:Double(index)*0.05,size:CGSize(width:3,height:3),opacity:1,force:1,azimuth:0,altitude:.pi/2) }
        return PKStroke(ink:PKInk(.pen,color:.red),path:PKStrokePath(controlPoints:points,creationDate:Date()))
    }
    /// 使用独立测试账号和缓存文件验证自动上传、退出补传、释放阅读器后的恢复及幂等重放。
    static func run() async {
        let root=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("annotation-autosync-check")
        var checks:[String:Bool]=[:]
        var observations:[String:Any]=[:]
        func checkpoint(_ phase:String) {
            let value:[String:Any]=["phase":phase,"checks":checks,"observations":observations]
            try? JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("result.json"))
        }
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            checkpoint("started")
            let client=try LibraryClient(address:"https://library.example",testProtocol:LibraryUITestProtocol.self)
            _=try await client.signIn(username:"reader",password:"fixture-password")
            let book=LibraryBook(id:1,uuid:"11111111-1111-4111-8111-111111111111",title:"Autosync fixture",authors:"Fixture",series:nil,series_index:nil)
            let account=LibraryAccount(server:URL(string:"https://library.example")!,username:"annotation-check-"+UUID().uuidString,bookCount:1)
            let context=PDFAnnotationContext(book:book,server:account.server,username:account.username,client:client)
            AnnotationSyncCenter.shared.connect(account:account,client:client)
            let downloaded=try await client.download(book:book,format:"PDF") { _ in }
            let pdfFile=root.appendingPathComponent("fixture.pdf")
            if FileManager.default.fileExists(atPath:pdfFile.path){try FileManager.default.removeItem(at:pdfFile)}
            try FileManager.default.moveItem(at:downloaded,to:pdfFile)
            var pdf:PDFHandwritingModel?=PDFHandwritingModel(document:PDFDocument(url:pdfFile)!,file:pdfFile,context:context)
            await pdf!.start()
            checkpoint("reader-started")
            pdf!.changed(PKDrawing(strokes:[stroke(40)]),page:0)
            try await wait { AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .synced }
            let version=try PDFHandwritingModel.hashFile(pdfFile)
            let first=try await client.annotationPage(bookID:1,version:version,page:0)
            checks["pdf.autosavesWithoutSyncButton"]=(try PKDrawing(data:first.drawing)).strokes.count == 1
            checkpoint("first-upload")
            LibraryUITestProtocol.annotationNetwork(offline:true)
            pdf!.changed(PKDrawing(strokes:[stroke(40),stroke(90)]),page:0);pdf!.finish()
            try await wait { AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .failed }
            checks["pdf.exitKeepsFailureVisible"]=true
            observations["mutationsBefore"]=LibraryUITestProtocol.submittedAnnotationMutations()
            weak var released=pdf
            pdf=nil
            observations["modelStillAlive"]=released != nil
            checkpoint("before-retry")
            LibraryUITestProtocol.annotationNetwork(offline:false)
            await AnnotationSyncCenter.shared.retry()
            let second=try await client.annotationPage(bookID:1,version:version,page:0)
            observations["mutationsAfter"]=LibraryUITestProtocol.submittedAnnotationMutations()
            observations["afterRetryServerStrokes"]=try PKDrawing(data:second.drawing).strokes.count
            observations["afterRetryPhase"]=AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase.rawValue ?? "none"
            checks["pdf.libraryRecoversAfterReaderReleased"]=(try PKDrawing(data:second.drawing)).strokes.count == 2
            checkpoint("retried")
            let replay=PDFHandwritingModel(document:PDFDocument(url:pdfFile)!,file:pdfFile,context:context)
            await replay.start();LibraryUITestProtocol.annotationNetwork(offline:false,loseAck:true)
            replay.changed(PKDrawing(strokes:[stroke(40),stroke(90),stroke(140)]),page:0);replay.finish()
            try await wait { AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .failed }
            let original=LibraryUITestProtocol.submittedAnnotationMutations().last!
            await replay.synchronize()
            checks["pdf.uncertainWriteReplaysMutation"]=LibraryUITestProtocol.submittedAnnotationMutations().last == original
            checks["pdf.confirmationShowsSynced"]=AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .synced
            // A second client advances the cloud head while the first client still has its old base.
            let head=try await client.annotationPage(bookID:1,version:version,page:0)
            let cloudDrawing=PKDrawing(strokes:[stroke(220)])
            let cloudUpload=PDFAnnotationUpload(baseRevision:head.revision,mutationID:UUID().uuidString,geometry:replay.geometry(0),drawing:cloudDrawing.dataRepresentation(),svg:try HandwritingSVG.export(cloudDrawing,geometry:replay.geometry(0)))
            let cloud=try await client.saveAnnotation(bookID:1,version:version,page:0,upload:cloudUpload)
            let localDrawing=PKDrawing(strokes:[stroke(40),stroke(90),stroke(140),stroke(190)])
            replay.changed(localDrawing,page:0)
            await replay.synchronize()
            let resolved=try await client.annotationPage(bookID:1,version:version,page:0)
            checks["pdf.conflictAutomaticallyKeepsLocal"] = (try PKDrawing(data:resolved.drawing)) == localDrawing && resolved.revision > cloud.revision
            checks["pdf.conflictClearsAfterConfirmation"] = !replay.hasConflicts && AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .synced
            let obsolete=AnnotationSyncCenter.shared.register(context:context,file:pdfFile,format:"PDF",version:"obsolete-version",retry:{false})
            AnnotationSyncCenter.shared.failed(obsolete,error:"Retained old PDF recovery",conflict:true)
            _=AnnotationSyncCenter.shared.register(context:context,file:pdfFile,format:"PDF",version:version,retry:{false})
            checks["pdf.oldVersionDoesNotMaskCurrentReceipt"] = AnnotationSyncCenter.shared.state(context:context,format:"PDF")?.phase == .synced
            let epubDownload=try await client.download(book:book,format:"EPUB") { _ in }
            let epubFile=root.appendingPathComponent("fixture.epub")
            if FileManager.default.fileExists(atPath:epubFile.path){try FileManager.default.removeItem(at:epubFile)}
            try FileManager.default.moveItem(at:epubDownload,to:epubFile)
            var epub:EPUBReadingModel?=EPUBReadingModel(file:epubFile,context:context)
            try await epub!.prepareAnnotations()
            let highlight=EPUBHighlight(id:UUID(),cfi:"epubcfi(/6/2!/4/2,/1:0,/1:4)",text:"First",color:"yellow")
            _=try await epub!.save([highlight])
            checks["epub.autosavesWithoutSyncButton"]=AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.phase == .synced
            LibraryUITestProtocol.annotationNetwork(offline:true)
            let another=EPUBHighlight(id:UUID(),cfi:"epubcfi(/6/2!/4/4,/1:0,/1:4)",text:"Offline",color:"green")
            _=try await epub!.save([highlight,another]);epub!.finish()
            try await wait { AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.phase == .failed }
            weak var releasedEPUB=epub
            epub=nil
            try await wait {releasedEPUB == nil}
            checks["epub.readerReleasedBeforeRecovery"]=true
            LibraryUITestProtocol.annotationNetwork(offline:false)
            await AnnotationSyncCenter.shared.retry()
            let restored=try await client.epubHighlights(bookID:1,version:PDFHandwritingModel.hashFile(epubFile))
            observations["epubItemsAfter"]=restored.items.count
            observations["epubPhase"]=AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.phase.rawValue ?? "none"
            observations["epubError"]=AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.detail ?? "none"
            checks["epub.libraryRecoversAfterReaderReleased"]=restored.items.count == 2
            checks["epub.confirmationShowsSynced"]=AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.phase == .synced
        } catch { checks["unexpectedFailure"]=false;try? Data(error.localizedDescription.utf8).write(to:root.appendingPathComponent("error.txt")) }
        let report:[String:Any]=["passed":!checks.isEmpty && checks.values.allSatisfy{$0},"checks":checks,"observations":observations]
        if let data=try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]) {try? data.write(to:root.appendingPathComponent("result.json"),options:.atomic)}
    }
}
#endif

#if DEBUG
/// 只读重放本机真实笔迹，验证 SVG 大小与压缩；不会写入笔迹、发起上传或记录账号。
@MainActor
enum RealHandwritingExportCheck {
    /// 从已保留的原始归档生成独立诊断文件；错误保留在报告中，不修改来源。
    static func run() async {
        let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        let folder=base.appendingPathComponent("Handwriting/v1/7b890a10fbf911feb268b3df124a4077ed4bef2a48dfd41138d9ea7fabf520f7/2a2d0717654d48da7fb6ca44070c1716dd9d3c01403cbbb2cd31b21954e44765")
        var report:[String:Any]=[:]
        for page in [18,19] {
            do {
                let record=try JSONDecoder().decode(LocalHandwriting.self,from:Data(contentsOf:folder.appendingPathComponent("\(page).json")))
                let drawing=try PKDrawing(data:record.drawing),geometry=record.geometry
                let svg=try await Task.detached(priority:.utility) {try HandwritingSVG.export(drawing,geometry:geometry)}.value
                let packed=try AnnotationCompression.gzip(Data(svg.utf8))
                report[String(page)]=["strokes":drawing.strokes.count,"svgBytes":svg.utf8.count,"gzipBytes":packed.count,"exceededPreviousLimit":svg.utf8.count>3_990_000]
            } catch {report[String(page)]=["error":error.localizedDescription]}
        }
        let file=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("real-handwriting-export.json")
        try? JSONSerialization.data(withJSONObject:report,options:.sortedKeys).write(to:file,options:.atomic)
    }
}
#endif
