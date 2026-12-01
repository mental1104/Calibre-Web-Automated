import SwiftUI
import PDFKit
import LibraryConnection

struct PDFOutlineRow: Identifiable {
    let id: String
    let title: String
    let depth: Int
    let page: Int?
    let location: PDFReadingLocation?
}
struct PDFSearchHit: Identifiable {
    let id = UUID()
    let page: Int
    let ranges: [NSRange]
    let bounds: CGRect
    let excerpt: String
}
/// A separate PDF instance owns each asynchronous search, so cancelled queries cannot publish stale hits.
@MainActor
private final class PDFSearchSession: NSObject, PDFDocumentDelegate {
    let document: PDFDocument
    weak var owner: PDFNavigationModel?
    var hits: [PDFSearchHit] = []
    init(document: PDFDocument, owner: PDFNavigationModel) { self.document = document; self.owner = owner; super.init(); document.delegate = self }
    func didMatchString(_ selection: PDFSelection) {
        guard owner?.accepts(self) == true, let page = selection.pages.first else { return }
        let index = document.index(for:page)
        guard index != NSNotFound else { return }
        let ranges = (0..<selection.numberOfTextRanges(on:page)).map { selection.range(at:$0,on:page) }.filter {
            $0.location != NSNotFound && $0.location <= page.numberOfCharacters && $0.length <= page.numberOfCharacters-$0.location
        }
        guard !ranges.isEmpty else { return }
        let text = page.string ?? ""
        let length = (text as NSString).length
        let start = min(length,max(0,(ranges.first?.location ?? 0)-45))
        let end = min(length,(ranges.last.map { NSMaxRange($0) } ?? start)+70)
        let excerpt = start <= end ? (text as NSString).substring(with:NSRange(location:start,length:end-start)).split(whereSeparator: { $0.isWhitespace }).joined(separator:" ") : (selection.string ?? "")
        hits.append(PDFSearchHit(page:index,ranges:ranges,bounds:selection.bounds(for:page),excerpt:excerpt))
        if hits.count == 1 || hits.count % 25 == 0 { owner?.publish(self,finished:false) }
        if hits.count >= 500 { owner?.publish(self,finished:true,limited:true); document.cancelFindString() }
    }
    func documentDidEndDocumentFind(_ notification: Notification) { owner?.publish(self,finished:true) }
    func cancel() { document.delegate = nil; document.cancelFindString() }
}

actor PDFThumbnailRenderer {
    private let file: URL
    private var document: PDFDocument?
    private let cache = NSCache<NSNumber,UIImage>()
    init(file:URL) { self.file = file; cache.countLimit = 48; cache.totalCostLimit = 24*1024*1024 }
    func thumbnail(_ index:Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cache.object(forKey:NSNumber(value:index)) { return image }
        if document == nil { document = PDFDocument(url:file) }
        guard let page = document?.page(at:index), !Task.isCancelled else { return nil }
        let image = page.thumbnail(of:CGSize(width:180,height:240),for:.cropBox)
        cache.setObject(image,forKey:NSNumber(value:index),cost:Int(image.size.width*image.size.height*image.scale*image.scale*4))
        return image
    }
}

@MainActor
final class PDFNavigationModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable { case contents = "Contents", pages = "Pages", bookmarks = "Bookmarks", search = "Search"; var id:Self { self }; var title:String { L10n.text(rawValue) } }
    @Published var tab: Tab = .contents
    @Published var query = ""
    @Published private(set) var outline: [PDFOutlineRow] = []
    @Published private(set) var bookmarks: [PDFBookmark] = []
    @Published private(set) var hits: [PDFSearchHit] = []
    @Published private(set) var searching = false
    @Published private(set) var limited = false
    @Published private(set) var searchError: String?
    let document: PDFDocument
    let file: URL
    let thumbnails: PDFThumbnailRenderer
    private weak var reading: PDFReadingController?
    private let store: PDFBookmarkStore
    private var session: PDFSearchSession?
    private var loaded = false
    init(document:PDFDocument,file:URL,store:PDFBookmarkStore = PDFBookmarkStore()) {
        self.document = document; self.file = file; self.store = store; thumbnails = PDFThumbnailRenderer(file:file)
    }
    func prepare(_ reading:PDFReadingController) {
        self.reading = reading
        guard !loaded else { return }; loaded = true
        bookmarks = store.load(identity:reading.identity,pageCount:document.pageCount)
        var rows: [PDFOutlineRow] = [], seen = Set<ObjectIdentifier>()
        func visit(_ node:PDFOutline,path:String,depth:Int) {
            guard depth < 32, rows.count < 10000, seen.insert(ObjectIdentifier(node)).inserted else { return }
            let destination = node.destination
            let page = destination?.page.flatMap { page -> Int? in let index = document.index(for:page); return index == NSNotFound ? nil : index }
            var location:PDFReadingLocation?
            if let page, let point = destination?.point, point.x.isFinite, point.y.isFinite,
               abs(point.x) < 1e9, abs(point.y) < 1e9, let pdfPage = document.page(at:page) {
                let box = pdfPage.bounds(for:.cropBox).intersection(pdfPage.bounds(for:.mediaBox))
                if box.width > 0 && box.height > 0 { location = .init(page:page,x:min(1,max(0,(point.x-box.minX)/box.width)),y:min(1,max(0,(point.y-box.minY)/box.height))) }
            }
            rows.append(.init(id:path,title:node.label?.isEmpty == false ? node.label! : L10n.text("Untitled section"),depth:depth,page:page,location:location))
            for child in 0..<node.numberOfChildren { if let next = node.child(at:child) { visit(next,path:path+".\(child)",depth:depth+1) } }
        }
        if let root = document.outlineRoot { for index in 0..<root.numberOfChildren { if let child = root.child(at:index) { visit(child,path:String(index),depth:0) } } }
        outline = rows
    }
    func isBookmarked(_ page:Int) -> Bool { bookmarks.contains { $0.location.page == page } }
    func toggleBookmark() {
        guard let reading, !reading.identity.isEmpty, let location = reading.view?.snapshot() else { return }
        if let existing = bookmarks.first(where: { $0.location.page == location.page }) { remove(existing) }
        else { bookmarks.append(PDFBookmark(location:location,title:"Page \(location.page+1)",automaticTitle:true)); saveBookmarks() }
    }
    func rename(_ bookmark:PDFBookmark,to title:String) {
        let title = String(title.trimmingCharacters(in:.whitespacesAndNewlines).prefix(120))
        guard !title.isEmpty, let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) else { return }
        bookmarks[index].title = title; bookmarks[index].automaticTitle = false; saveBookmarks()
    }
    func remove(_ bookmark:PDFBookmark) { bookmarks.removeAll { $0.id == bookmark.id }; saveBookmarks() }
    private func saveBookmarks() {
        guard let reading else { return }
        bookmarks.sort { $0.location.page < $1.location.page }
        _ = store.save(bookmarks,identity:reading.identity,pageCount:document.pageCount)
    }
    func select(_ bookmark:PDFBookmark) { reading?.navigate(to:bookmark.location) }
    func select(_ item:PDFOutlineRow) {
        if let location = item.location { reading?.navigate(to:location) }
        else if let page = item.page { reading?.jump(page+1) }
    }
    func select(_ hit:PDFSearchHit) {
        guard let page = document.page(at:hit.page) else { return }
        let box = page.bounds(for:.cropBox).intersection(page.bounds(for:.mediaBox))
        guard box.width > 0 && box.height > 0 else { return }
        let location = PDFReadingLocation(page:hit.page,x:min(1,max(0,(hit.bounds.midX-box.minX)/box.width)),y:min(1,max(0,(hit.bounds.midY-box.minY)/box.height)))
        let selection = PDFSelection(document:document)
        for range in hit.ranges where range.location != NSNotFound && range.location <= page.numberOfCharacters && range.length <= page.numberOfCharacters-range.location {
            if let part = page.selection(for:range) { selection.add(part) }
        }
        selection.color = UIColor.systemYellow.withAlphaComponent(0.5)
        reading?.navigate(to:location,highlight:selection)
    }
    func search(_ text:String) {
        cancelSearch(); hits = []; limited = false; searchError = nil
        reading?.view?.highlightedSelections = nil
        let query = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        guard let copy = PDFDocument(url:file), !copy.isLocked else { searchError = L10n.text("This PDF could not be searched."); return }
        searching = true
        let current = PDFSearchSession(document:copy,owner:self); session = current
        copy.beginFindString(query,withOptions:[.caseInsensitive])
    }
    func invalidateSearch() { cancelSearch(); hits = []; limited = false; searchError = nil }
    func cancelSearch() { let old = session; session = nil; old?.cancel(); searching = false }
    fileprivate func accepts(_ candidate:PDFSearchSession) -> Bool { session === candidate && !limited }
    fileprivate func publish(_ candidate:PDFSearchSession,finished:Bool,limited:Bool = false) {
        guard session === candidate else { return }
        hits = candidate.hits
        if limited { self.limited = true }
        if finished { searching = false }
    }
}

private struct PDFThumbnailCell: View {
    let page:Int
    let current:Bool
    let renderer:PDFThumbnailRenderer
    @State private var image:UIImage?
    var body: some View {
        VStack(spacing:8) {
            Group {
                if let image { Image(uiImage:image).resizable().scaledToFit() }
                else { Rectangle().fill(.quaternary).overlay { ProgressView() } }
            }.frame(height:190).frame(maxWidth:.infinity).clipShape(RoundedRectangle(cornerRadius:4))
            Text("\(page+1)").font(.caption.monospacedDigit()).foregroundStyle(current ? Color.accentColor : .secondary)
        }.padding(8).background(current ? Color.accentColor.opacity(0.15) : .clear,in:RoundedRectangle(cornerRadius:10))
            .task(id:page) { let rendered = await renderer.thumbnail(page); if !Task.isCancelled { image = rendered } }
    }
}

struct PDFNavigationPanel: View {
    @ObservedObject var model:PDFNavigationModel
    @ObservedObject var reading:PDFReadingController
    let choose: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var renaming:PDFBookmark?
    @State private var bookmarkTitle = ""
    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                Picker(L10n.text("Document navigation"),selection:$model.tab) { ForEach(PDFNavigationModel.Tab.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).padding()
                content
            }
            .navigationTitle(L10n.text("Navigate PDF")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button(L10n.text("Done")) { dismiss() } } }
            .onDisappear { model.cancelSearch() }
            .onChange(of:model.tab) { _,tab in if tab != .search { model.cancelSearch() } }
            .alert(L10n.text("Rename bookmark"),isPresented:Binding(get:{renaming != nil},set:{ if !$0 { renaming = nil } })) {
                TextField(L10n.text("Title"),text:$bookmarkTitle)
                Button(L10n.text("Save")) { if let renaming { model.rename(renaming,to:bookmarkTitle) }; renaming = nil }.disabled(bookmarkTitle.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                Button(L10n.text("Cancel"),role:.cancel) { renaming = nil }
            }
        }.presentationDetents([.large]).presentationDragIndicator(.visible)
    }
    @ViewBuilder private var content: some View {
        switch model.tab {
        case .contents:
            if model.outline.isEmpty {
                ContentUnavailableView { Label(L10n.text("No embedded contents"),systemImage:"list.bullet") } description: { Text(L10n.text("Browse page thumbnails to find a section.")) } actions: { Button(L10n.text("Browse pages")) { model.tab = .pages } }
            } else {
                List(model.outline) { item in
                    Button { model.select(item); choose(); dismiss() } label: {
                        HStack { Text(item.title).multilineTextAlignment(.leading); Spacer(); if let page = item.page { Text("\(page+1)").foregroundStyle(.secondary).monospacedDigit() } }
                            .padding(.leading,CGFloat(min(item.depth,5))*14)
                    }.disabled(item.page == nil)
                }.listStyle(.plain)
            }
        case .pages:
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:135,maximum:190))],spacing:12) {
                        ForEach(0..<model.document.pageCount,id:\.self) { page in
                            Button { reading.jump(page+1); choose(); dismiss() } label: { PDFThumbnailCell(page:page,current:page+1 == reading.currentPage,renderer:model.thumbnails) }
                                .buttonStyle(.plain).id(page).accessibilityLabel(L10n.format("Page %lld", Int64(page+1)))
                        }
                    }.padding()
                }.onAppear { scroll.scrollTo(max(0,reading.currentPage-1),anchor:.center) }
            }
        case .bookmarks:
            List {
                Button(model.isBookmarked(reading.currentPage-1) ? L10n.text("Remove bookmark from this page") : L10n.text("Bookmark this page"),systemImage:"bookmark") { model.toggleBookmark() }
                if model.bookmarks.isEmpty { Text(L10n.text("Saved pages will appear here.")).foregroundStyle(.secondary) }
                ForEach(model.bookmarks) { bookmark in
                    Button { model.select(bookmark); choose(); dismiss() } label: {
                        HStack { Text(bookmark.displayTitle); Spacer(); Text("\(bookmark.location.page+1)").foregroundStyle(.secondary).monospacedDigit() }
                    }.contextMenu {
                        Button(L10n.text("Rename"),systemImage:"pencil") { bookmarkTitle = bookmark.displayTitle; renaming = bookmark }
                        Button(L10n.text("Remove bookmark"),systemImage:"trash",role:.destructive) { model.remove(bookmark) }
                    }.swipeActions { Button(L10n.text("Remove"),role:.destructive) { model.remove(bookmark) } }
                }
            }.listStyle(.plain)
        case .search:
            VStack {
                HStack { Image(systemName:"magnifyingglass"); TextField(L10n.text("Search PDF text"),text:$model.query).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("pdfSearchQuery"); if !model.query.isEmpty { Button(L10n.text("Clear"),systemImage:"xmark.circle.fill") { model.query = "" }.labelStyle(.iconOnly) } }
                    .padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:10)).padding(.horizontal)
                HStack { if model.searching { ProgressView().controlSize(.small) }; Text(model.limited ? L10n.text("500+ matches · refine your search") : L10n.matches(model.hits.count)).font(.caption).foregroundStyle(.secondary); Spacer() }.padding(.horizontal)
                if let error = model.searchError { ContentUnavailableView(error,systemImage:"exclamationmark.magnifyingglass") }
                else if model.hits.isEmpty && !model.searching {
                    ContentUnavailableView(model.query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? L10n.text("Search this document") : L10n.text("No matching text"),systemImage:"doc.text.magnifyingglass",description:Text(L10n.text("Searches the PDF text layer. Scanned pages need OCR before they can be searched.")))
                } else {
                    List(model.hits) { hit in
                        Button { model.select(hit); choose(); dismiss() } label: {
                            VStack(alignment:.leading,spacing:6) { Text(L10n.format("Page %lld", Int64(hit.page+1))).font(.caption).foregroundStyle(.secondary); Text(hit.excerpt).font(.body).foregroundStyle(.primary).lineLimit(3).multilineTextAlignment(.leading) }
                        }
                    }.listStyle(.plain)
                }
            }.onChange(of:model.query) { _,_ in model.invalidateSearch() }
            .task(id:model.query) {
                do { try await Task.sleep(nanoseconds:300_000_000); try Task.checkCancellation(); model.search(model.query) } catch {}
            }
        }
    }
}

#if DEBUG
@MainActor
enum PDFNavigationDeviceCheck {
    static func run() async -> [String:Bool] {
        var checks: [String:Bool] = [:]
        let manager = FileManager.default
        let root = manager.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("navigation-check")
        let suite = "LibraryPad.navigation-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        var controller:UIViewController?
        defer { controller?.dismiss(animated:false) }
        func settle() async { try? await Task.sleep(nanoseconds:900_000_000) }
        func waitSearch(_ model:PDFNavigationModel) async {
            for _ in 0..<300 { if !model.searching { return }; try? await Task.sleep(nanoseconds:100_000_000) }
        }
        func capture(_ name:String) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: { $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds:window.bounds).image { _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
            try? image.pngData()?.write(to:root.appendingPathComponent(name),options:.atomic)
        }
        do {
            try manager.createDirectory(at:root,withIntermediateDirectories:true)
            let file = root.appendingPathComponent("textbook.pdf")
            let source = manager.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("real-annotation-experience/book.pdf")
            if manager.fileExists(atPath:file.path) { try manager.removeItem(at:file) }
            try manager.copyItem(at:source,to:file)
            guard let document = PDFDocument(url:file), document.pageCount >= 30,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let parent = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { throw PDFAnnotationError.invalidResponse }
            let digest = try PDFHandwritingModel.hashFile(file)
            let context = PDFAnnotationContext(book:LibraryBook(id:138,uuid:"navigation-check",title:"The C Programming Language, Second Edition",authors:"",series:nil,series_index:nil),server:URL(string:"https://navigation-check.example")!,username:UUID().uuidString,client:nil)
            let readingStore = PDFReadingStateStore(defaults:defaults)
            let reading = PDFReadingController(store:readingStore)
            await reading.prepare(file:file,context:context,pageCount:document.pageCount)
            let handwriting = PDFHandwritingModel(document:document,file:file,context:context)
            await handwriting.start()
            let navigation = PDFNavigationModel(document:document,file:file,store:PDFBookmarkStore(defaults:defaults))
            navigation.prepare(reading)
            let hosting = UIHostingController(rootView:LibraryPDFReader(file:file,title:context.book.title,annotationContext:context,annotationModel:handwriting,readingController:reading))
            hosting.modalPresentationStyle = .fullScreen; parent.present(hosting,animated:false); controller = hosting
            await settle()
            guard let view = reading.view else { throw PDFAnnotationError.invalidResponse }
            reading.navigate(to:.init(page:25,x:0.5,y:0.35)); await settle()
            checks["navigation.realOutlineLoaded"] = !navigation.outline.isEmpty && navigation.outline.contains { $0.page != nil }
            if let item = navigation.outline.first(where: { ($0.page ?? 0) > 30 }) {
                navigation.select(item); await settle()
                checks["navigation.outlineJump"] = view.snapshot()?.page == item.page
                reading.returnToPreviousPosition(); await settle()
                checks["navigation.outlineReturnKeepsSection"] = view.snapshot()?.page == 25 && abs((view.snapshot()?.y ?? 0)-0.35) < 0.04
            } else { checks["navigation.outlineJump"] = false }
            let thumbnail = await navigation.thumbnails.thumbnail(25)
            checks["navigation.thumbnailRendered"] = (thumbnail?.cgImage?.width ?? 0) > 0
            navigation.toggleBookmark()
            checks["navigation.bookmarkAdded"] = navigation.isBookmarked(25)
            if let bookmark = navigation.bookmarks.first {
                navigation.rename(bookmark,to:"Revisit word counting")
                let restored = PDFNavigationModel(document:document,file:file,store:PDFBookmarkStore(defaults:defaults)); restored.prepare(reading)
                checks["navigation.bookmarkRestored"] = restored.bookmarks.first?.title == "Revisit word counting"
                reading.jump(40); await settle()
                restored.select(restored.bookmarks[0]); await settle()
                checks["navigation.bookmarkJumpKeepsSection"] = view.snapshot()?.page == 25 && abs((view.snapshot()?.y ?? 0)-0.35) < 0.04
                restored.remove(restored.bookmarks[0])
                let removed = PDFNavigationModel(document:document,file:file,store:PDFBookmarkStore(defaults:defaults)); removed.prepare(reading)
                checks["navigation.bookmarkRemovalPersists"] = removed.bookmarks.isEmpty
            }
            navigation.tab = .contents
            let panel = UIHostingController(rootView:PDFNavigationPanel(model:navigation,reading:reading,choose:{}))
            panel.modalPresentationStyle = .pageSheet
            hosting.present(panel,animated:false); await settle(); capture("ipad-contents.png")
            navigation.tab = .pages; await settle(); capture("ipad-thumbnails.png")
            navigation.tab = .bookmarks; await settle(); capture("ipad-bookmarks.png")
            panel.dismiss(animated:false); await settle()
            navigation.search("printf"); await waitSearch(navigation)
            checks["navigation.textSearchFoundMatches"] = !navigation.searching && !navigation.hits.isEmpty
            checks["navigation.searchExcerpt"] = navigation.hits.first?.excerpt.lowercased().contains("printf") == true
            if let hit = navigation.hits.first(where: { $0.page != 25 }) {
                let before = view.snapshot()!
                navigation.select(hit); await settle()
                checks["navigation.searchJump"] = view.snapshot()?.page == hit.page
                checks["navigation.searchHighlight"] = view.highlightedSelections?.first?.string?.lowercased().contains("printf") == true
                capture("ipad-search-highlight.png")
                reading.returnToPreviousPosition(); await settle()
                checks["navigation.searchReturnKeepsSection"] = view.snapshot()?.page == before.page && abs((view.snapshot()?.y ?? 0)-before.y) < 0.04
                checks["navigation.returnClearsHighlight"] = view.highlightedSelections?.isEmpty != false
            }
            navigation.query = "printf"; navigation.tab = .search
            hosting.present(panel,animated:false); await settle(); await waitSearch(navigation); capture("ipad-search.png")
            panel.dismiss(animated:false); await settle()
            navigation.search("the"); navigation.search("zz-no-such-pdf-word-581931")
            await waitSearch(navigation)
            checks["navigation.cancelledSearchCannotRefill"] = !navigation.searching && navigation.hits.isEmpty
            navigation.search("the"); await waitSearch(navigation)
            checks["navigation.searchLimit"] = navigation.limited && navigation.hits.count == 500
            navigation.search(" ")
            checks["navigation.emptyQueryClearsResults"] = !navigation.searching && navigation.hits.isEmpty
            navigation.cancelSearch()
            let origin = view.snapshot()!
            if let page = document.page(at:10) { view.go(to:PDFDestination(page:page,at:CGPoint(x:50,y:600))); await settle() }
            checks["navigation.nativeLinkHistory"] = reading.returnPage == origin.page+1
            reading.returnToPreviousPosition(); await settle()
            checks["navigation.nativeLinkReturn"] = view.snapshot()?.page == origin.page && abs((view.snapshot()?.y ?? 0)-origin.y) < 0.04
            let noOutline = PDFDocument()
            let empty = PDFNavigationModel(document:noOutline,file:file,store:PDFBookmarkStore(defaults:defaults)); empty.prepare(reading)
            checks["navigation.missingOutlineHandled"] = empty.outline.isEmpty
            checks["navigation.sourceUnchanged"] = try PDFHandwritingModel.hashFile(file) == digest
            let report: [String:Any] = ["checks":checks,"outlineRows":navigation.outline.count,"documentPages":document.pageCount,"physicalGesturesExercised":false,"searchResultLimit":500]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"),options:.atomic)
        } catch {
            checks["navigation.completed"] = false
            try? Data(error.localizedDescription.utf8).write(to:root.appendingPathComponent("error.txt"))
        }
        return checks
    }
}
#endif
