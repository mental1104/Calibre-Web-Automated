import SwiftUI
import PDFKit
import PencilKit
import ObjectiveC
import CryptoKit
import LibraryConnection

@MainActor
final class PDFReadingController: ObservableObject {
    @Published var progressSync: ReadingProgressSync?
    @Published var prepared = false
    @Published var currentPage = 1
    @Published var layout: PDFReadingLayout = .continuous
    @Published var fit: PDFReadingFit = .width
    @Published var controlsVisible = true
    @Published private(set) var returnPage: Int?
    private var history = PDFReadingHistory()
    weak var view: ReadingPDFView?
    private(set) var identity = ""
    private(set) var restoredLocation: PDFReadingLocation?
    private var lastSaved: PDFReadingState?
    private let store: PDFReadingStateStore
    init(store: PDFReadingStateStore = PDFReadingStateStore()) { self.store = store }

    func prepare(file: URL, context: PDFAnnotationContext?, pageCount: Int) async {
        guard !prepared else { return }
        let digest = (try? await Task.detached(priority: .utility) { try PDFHandwritingModel.hashFile(file) }.value) ?? ""
        // Never persist a temporary URL as identity. The same download can move between launches.
        let scope = context.map { $0.server.absoluteString + "\n" + $0.username + "\n" + $0.book.uuid } ?? "local-pdf"
        if !digest.isEmpty {
            identity = SHA256.hash(data: Data((scope + "\n" + digest).utf8)).map { String(format: "%02x", $0) }.joined()
            if let state = store.load(identity: identity, pageCount: pageCount) {
                layout = state.layout; fit = state.fit; restoredLocation = state.location; lastSaved = state
                currentPage = state.location.page + 1
            }
        }
        if let context, !digest.isEmpty, pageCount > 0 {
            let sync=ReadingProgressSync(context:context,format:"PDF",version:digest)
            let fallback=restoredLocation.map { ReadingLocator(page:$0.page,pageCount:pageCount,x:$0.x,y:$0.y) } ?? ReadingLocator(page:0,pageCount:pageCount,x:0.5,y:1)
            if let anchor=sync.openLocally(fallback:fallback), anchor.page_count == pageCount,
               let page=anchor.page, let x=anchor.x, let y=anchor.y {
                restoredLocation=PDFReadingLocation(page:page,x:x,y:y);currentPage=page+1
            }
            sync.restore={ [weak self] anchor in
                guard let self, anchor.page_count == pageCount, let page=anchor.page, let x=anchor.x, let y=anchor.y else { return }
                let location=PDFReadingLocation(page:page,x:x,y:y)
                self.restoredLocation=location;self.currentPage=page+1;self.view?.restoreAfterDocumentChange(location)
            }
            progressSync=sync
            let anchor=restoredLocation ?? PDFReadingLocation(page:0,x:0.5,y:1)
            sync.record(.init(page:anchor.page,pageCount:pageCount,x:anchor.x,y:anchor.y),progress:Double(anchor.page+1)/Double(pageCount),opened:true)
        }
        prepared = true
    }
    func persist() { view?.recordProgress(force: true) }
    func record(_ location: PDFReadingLocation, pageCount: Int) {
        guard !identity.isEmpty else { return }
        restoredLocation = location
        let state = PDFReadingState(location: location, layout: layout, fit: fit)
        if state != lastSaved { store.save(state, identity: identity, pageCount: pageCount); lastSaved = state }
        if location.isValid(pageCount:pageCount) {
            progressSync?.record(.init(page:location.page,pageCount:pageCount,x:location.x,y:location.y),progress:Double(location.page+1)/Double(pageCount))
        }
    }
    func rememberCurrentPosition(destination: PDFReadingLocation? = nil) {
        guard let view, !view.isRestoring, let location = view.snapshot() else { return }
        history.remember(location,destination:destination); returnPage = history.locations.last.map { $0.page+1 }
    }
    func jump(_ page: Int) {
        guard let view, let document = view.document, document.pageCount > 0, (1...document.pageCount).contains(page) else { return }
        rememberCurrentPosition(); view.highlightedSelections = nil; view.jump(to:page-1)
    }
    func navigate(to location: PDFReadingLocation, highlight: PDFSelection? = nil) {
        guard let view, let document = view.document, location.isValid(pageCount:document.pageCount) else { return }
        rememberCurrentPosition(destination:location)
        view.highlightedSelections = highlight.map { [$0] }
        view.restoreAfterDocumentChange(location)
    }
    func returnToPreviousPosition() {
        guard let location = history.pop() else { return }
        returnPage = history.locations.last.map { $0.page+1 }
        view?.highlightedSelections = nil; view?.restoreAfterDocumentChange(location)
    }
    func toggleControls() { controlsVisible.toggle() }
}

/// PDFKit remains responsible for rendering, selection, links, zoom and paging.
/// Viewport anchors use crop-box coordinates; rebuilding the view is unnecessary when chrome changes.
private final class PDFChromeTapDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var pdfView: ReadingPDFView?
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let pdfView, !pdfView.isInMarkupMode, pdfView.currentSelection?.string?.isEmpty != false else { return false }
        let point = touch.location(in: pdfView)
        if let page = pdfView.page(for: point, nearest: false), page.annotation(at: pdfView.convert(point, to: page)) != nil { return false }
        return true
    }
}

final class ReadingPDFView: PDFView {
    weak var reading: PDFReadingController?
    private struct ScrollDefaults {
        let view: UIScrollView
        let minimumTouches: Int
        let scrolling: Bool
        let pinchEnabled: Bool?
    }
    private var fingerScrollDefaults: [ObjectIdentifier: ScrollDefaults] = [:]
    private var handwritingNavigation: (isPhone: Bool, editing: Bool)?
    private var pencilIsDown = false
    private var pencilCooldown: Task<Void,Never>?
    #if DEBUG
    private(set) var pageNavigationCount = 0
    #endif
    private var previousSize = CGSize.zero
    private var activeLayout: PDFReadingLayout?
    private var activeFit: PDFReadingFit?
    private var timer: Timer?
    private var reflowing = false
    var isRestoring: Bool { reflowing }
    private var restoreGeneration = 0
    private var pendingAnchor: PDFReadingLocation?
    private let chromeDelegate = PDFChromeTapDelegate()
    private lazy var chromeTap = UITapGestureRecognizer(target: self, action: #selector(tapped))

    override func didMoveToWindow() {
        super.didMoveToWindow()
        timer?.invalidate(); timer = nil
        if window != nil, reading != nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in self?.recordProgress() }
        }
    }
    deinit { timer?.invalidate();pencilCooldown?.cancel() }
    /// iPad fingers navigate between Pencil strokes; protect ink plus a short palm-rejection grace period.
    /// iPhone keeps its established one-finger ink / two-finger navigation policy.
    func setFingerDrawing(isPhone: Bool, editing: Bool) {
        handwritingNavigation = (isPhone, editing)
        if !editing || isPhone {pencilCooldown?.cancel();pencilCooldown=nil;pencilIsDown=false}
        applyHandwritingNavigation()
    }
    func pencilBegan() {
        guard handwritingNavigation?.isPhone == false,handwritingNavigation?.editing == true else {return}
        pencilCooldown?.cancel();pencilCooldown=nil;pencilIsDown=true
        applyHandwritingNavigation()
    }
    func pencilEnded() {
        guard handwritingNavigation?.isPhone == false,handwritingNavigation?.editing == true else {return}
        pencilIsDown=false;pencilCooldown?.cancel()
        pencilCooldown=Task { [weak self] in
            do {try await Task.sleep(for:.milliseconds(350));try Task.checkCancellation()} catch{return}
            guard let self else{return};self.pencilCooldown=nil;self.applyHandwritingNavigation()
        }
    }
    #if DEBUG
    override func go(to page: PDFPage) { pageNavigationCount += 1;super.go(to:page) }
    #endif
    private func applyHandwritingNavigation() {
        guard let policy = handwritingNavigation else { return }
        if !policy.editing || (!policy.isPhone && !pencilIsDown && pencilCooldown == nil) {
            for entry in fingerScrollDefaults.values {
                entry.view.panGestureRecognizer.minimumNumberOfTouches = entry.minimumTouches
                entry.view.isScrollEnabled = entry.scrolling
                if let enabled = entry.pinchEnabled { entry.view.pinchGestureRecognizer?.isEnabled = enabled }
            }
            fingerScrollDefaults.removeAll()
            return
        }
        func visit(_ node: UIView) {
            // PencilKit owns its drawing gestures; only lock PDFKit's navigation containers.
            if node is PKCanvasView { return }
            if let scroll = node as? UIScrollView {
                let key = ObjectIdentifier(scroll)
                if fingerScrollDefaults[key] == nil {
                    fingerScrollDefaults[key] = ScrollDefaults(view:scroll,
                        minimumTouches:scroll.panGestureRecognizer.minimumNumberOfTouches,
                        scrolling:scroll.isScrollEnabled, pinchEnabled:scroll.pinchGestureRecognizer?.isEnabled)
                }
                if policy.isPhone {
                    if scroll.panGestureRecognizer.minimumNumberOfTouches != 2 { scroll.panGestureRecognizer.minimumNumberOfTouches = 2 }
                } else {
                    if scroll.isScrollEnabled { scroll.isScrollEnabled = false }
                    if scroll.pinchGestureRecognizer?.isEnabled == true { scroll.pinchGestureRecognizer?.isEnabled = false }
                }
            }
            for child in node.subviews { visit(child) }
        }
        visit(self)
    }
    func attach(_ controller: PDFReadingController) {
        guard reading !== controller else { return }
        reading = controller; controller.view = self
        chromeTap.cancelsTouchesInView = false; chromeTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        chromeDelegate.pdfView = self; chromeTap.delegate = chromeDelegate; addGestureRecognizer(chromeTap)
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: L10n.text("Toggle reading controls"), target: self, selector: #selector(accessibilityToggle))]
        if window != nil { didMoveToWindow() }
    }
    @objc private func accessibilityToggle() -> Bool { reading?.toggleControls(); return true }
    @objc private func tapped() { reading?.toggleControls() }
    func apply(layout: PDFReadingLayout, fit: PDFReadingFit) {
        guard activeLayout != layout || activeFit != fit else { return }
        let anchor = activeLayout == nil ? reading?.restoredLocation : snapshot()
        reflowing = true
        if activeLayout != layout {
            usePageViewController(layout == .pages, withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 16])
            displayMode = layout == .continuous ? .singlePageContinuous : .singlePage
            displayDirection = layout == .continuous ? .vertical : .horizontal
            displaysPageBreaks = layout == .continuous
        }
        activeLayout = layout; activeFit = fit
        restore(anchor, fit: true)
    }
    override func layoutSubviews() {
        let oldSize = previousSize
        let changed = bounds.size != previousSize && bounds.width > 0 && bounds.height > 0
        let oldAnchor = changed && previousSize != .zero ? snapshot(viewport: previousSize) : nil
        let oldPage = currentPage
        previousSize = bounds.size
        super.layoutSubviews()
        if changed, document != nil {
            if reading != nil {
                if !reflowing,oldSize != .zero,abs(oldSize.width-bounds.width)<0.5,activeFit != nil,
                   let anchor=oldAnchor,let page=document?.page(at:anchor.page) {
                    // Toolbars change viewport height, not the PDF's fitted scale or destination.
                    // Re-center synchronously; go(to:) would flash the page's top for 150 ms.
                    UIView.performWithoutAnimation {center(anchor,on:page)}
                } else {restore(pendingAnchor ?? oldAnchor ?? reading?.restoredLocation,fit:true)}
            }
            else { autoScales = true; if let oldPage { go(to: oldPage) } }
        }
        applyHandwritingNavigation()
        (pageOverlayViewProvider as? HandwritingOverlayProvider)?.layoutOverlays()
        // Preserve native double-tap zoom; a single tap should wait for it to fail.
        func requireDoubleTap(_ view: UIView) {
            for recognizer in view.gestureRecognizers ?? [] {
                if let tap = recognizer as? UITapGestureRecognizer, tap !== chromeTap, tap.numberOfTapsRequired == 2 {
                    chromeTap.require(toFail: tap)
                }
            }
            for child in view.subviews { requireDoubleTap(child) }
        }
        if reading != nil { requireDoubleTap(self) }
    }
    func snapshot(viewport: CGSize? = nil) -> PDFReadingLocation? {
        guard let document else { return nil }
        let size = viewport ?? bounds.size
        let center = CGPoint(x: bounds.minX + size.width/2, y: bounds.minY + size.height/2)
        guard let page = page(for: center, nearest: true) else { return nil }
        let index = document.index(for: page), crop = page.bounds(for: .cropBox).intersection(page.bounds(for: .mediaBox))
        guard index != NSNotFound, crop.width > 0, crop.height > 0 else { return nil }
        let point = convert(center, to: page)
        return PDFReadingLocation(page: index, x: min(1,max(0,(point.x-crop.minX)/crop.width)), y: min(1,max(0,(point.y-crop.minY)/crop.height)))
    }
    private func fitPage(_ page: PDFPage) {
        let box = page.bounds(for: displayBox)
        let rotated = ((page.rotation % 360 + 360) % 180) != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0, bounds.width > 16, bounds.height > 16 else { return }
        let width = (bounds.width - 16)/size.width
        let scale = activeFit == .width ? width : min(width, (bounds.height - 16)/size.height)
        autoScales = false
        minScaleFactor = min(0.1, scale); maxScaleFactor = max(8, scale*4)
        scaleFactor = scale
    }
    override func go(to destination: PDFDestination) {
        if !reflowing { reading?.rememberCurrentPosition(); highlightedSelections = nil }
        super.go(to:destination)
    }
    func jump(to index: Int) {
        guard let page = document?.page(at: index) else { return }
        restore(nil, fit: true, targetPage: page)
    }
    func restoreAfterDocumentChange(_ anchor: PDFReadingLocation?) { restore(anchor, fit: true) }
    private func restore(_ anchor: PDFReadingLocation?, fit: Bool, targetPage: PDFPage? = nil) {
        guard let document else { return }
        #if DEBUG
        PencilViewportTrace.shared.record("pdf.restore")
        #endif
        pendingAnchor = anchor
        reflowing = true; restoreGeneration += 1
        let generation = restoreGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.restoreGeneration else { return }
            let anchor = self.pendingAnchor
            let page = targetPage ?? anchor.flatMap { document.page(at: $0.page) } ?? self.currentPage ?? document.page(at: 0)!
            self.go(to: page)
            if fit { self.fitPage(page) }
            self.layoutDocumentView()
            // Let PDFKit finish its own scroll-to-page before correcting the viewport anchor.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, generation == self.restoreGeneration else { return }
                if let anchor { self.center(anchor, on: page) }
                self.pendingAnchor = nil; self.reflowing = false
                (self.pageOverlayViewProvider as? HandwritingOverlayProvider)?.layoutOverlays()
                self.recordProgress()
            }
        }
    }
    private func center(_ anchor: PDFReadingLocation, on page: PDFPage) {
        let crop = page.bounds(for: .cropBox).intersection(page.bounds(for: .mediaBox))
        let point = CGPoint(x: crop.minX + anchor.x*crop.width, y: crop.minY + anchor.y*crop.height)
        layoutDocumentView()
        var ancestor = documentView?.superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                let actual = convert(point, from: page)
                let delta = CGPoint(x: actual.x-bounds.midX, y: actual.y-bounds.midY)
                let inset = scroll.adjustedContentInset
                let x = min(max(-inset.left,scroll.contentOffset.x+delta.x),max(-inset.left,scroll.contentSize.width-scroll.bounds.width+inset.right))
                let y = min(max(-inset.top,scroll.contentOffset.y+delta.y),max(-inset.top,scroll.contentSize.height-scroll.bounds.height+inset.bottom))
                scroll.setContentOffset(CGPoint(x:x,y:y), animated:false)
                break
            }
            ancestor = view.superview
        }
    }
    func recordProgress(force: Bool = false) {
        guard !reflowing, (window != nil || force), let reading, let document, let location = snapshot() else { return }
        // Page bindings are UI state, never mutate them during UIViewRepresentable updates.
        let page = currentPage.map { document.index(for: $0) + 1 } ?? location.page + 1
        if reading.currentPage != page { reading.currentPage = page }
        reading.record(location, pageCount: document.pageCount)
    }
}

#if DEBUG
@MainActor
enum PDFReadingDeviceCheck {
    static func run() async -> [String: Bool] {
        var checks: [String: Bool] = [:]
        let files = FileManager.default
        let cache = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let root = cache.appendingPathComponent("reading-check")
        let suite = "LibraryPad.reading-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PDFReadingStateStore(defaults: defaults)
        var presented: UIViewController?
        var trace: [[String:Any]] = []
        func checkpoint(_ name: String, _ reading: PDFReadingController) {
            let view = reading.view
            trace.append(["stage":name,"identityLength":reading.identity.count,"prepared":reading.prepared,"restoring":view?.isRestoring ?? false,"hasWindow":view?.window != nil,"layout":reading.layout.rawValue,"fit":reading.fit.rawValue,"actualMode":view?.displayMode.rawValue ?? -1,"pageController":view?.isUsingPageViewController ?? false,"scale":view?.scaleFactor ?? -1,"locationPage":reading.restoredLocation?.page ?? -1,"locationY":reading.restoredLocation?.y ?? -1,"snapshotY":view?.snapshot()?.y ?? -1])
            if let data = try? JSONSerialization.data(withJSONObject:trace,options:[.prettyPrinted,.sortedKeys]) { try? data.write(to:root.appendingPathComponent("trace.json"),options:.atomic) }
        }
        defer { presented?.dismiss(animated: false) }
        func settle() async { try? await Task.sleep(nanoseconds: 900_000_000) }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func capture(_ name: String) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: { $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try? image.pngData()?.write(to: root.appendingPathComponent(name), options: .atomic)
        }
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let original = cache.appendingPathComponent("real-annotation-experience/book.pdf")
            let file = root.appendingPathComponent("reading.pdf")
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            if files.fileExists(atPath: original.path) { try files.copyItem(at: original, to: file) }
            else {
                let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0,y: 0,width: 612,height: 792))
                try renderer.pdfData { context in
                    for page in 1...40 { context.beginPage(); ("Reading check page \(page)" as NSString).draw(at: CGPoint(x:50,y:300),withAttributes:[.font:UIFont.systemFont(ofSize:24)]) }
                }.write(to:file)
            }
            guard let document = PDFDocument(url:file), document.pageCount >= 30,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let parent = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return ["reading.document":false] }
            let digest = try PDFHandwritingModel.hashFile(file)
            let book = LibraryBook(id: 138,uuid: "reading-check",title:"The C Programming Language, Second Edition",authors:"",series:nil,series_index:nil)
            let context = PDFAnnotationContext(book:book,server:URL(string:"https://reading-check.example")!,username:UUID().uuidString,client:nil)
            let handwriting = PDFHandwritingModel(document:document,file:file,context:context)
            await handwriting.start()
            let reading = PDFReadingController(store:store)
            await reading.prepare(file:file,context:context,pageCount:document.pageCount)
            let hosting = UIHostingController(rootView:LibraryPDFReader(file:file,title:book.title,annotationContext:context,annotationModel:handwriting,readingController:reading))
            hosting.modalPresentationStyle = .fullScreen
            parent.present(hosting,animated:false); presented = hosting
            await settle()
            guard let view = reading.view else { throw PDFAnnotationError.invalidResponse }
            // Regression: PDFView's optional touch delegate must stay inherited, not overridden.
            let touchSelector = NSSelectorFromString("gestureRecognizer:shouldReceiveTouch:")
            checks["reading.preservesPDFKitTouchDelegate"] = class_getInstanceMethod(ReadingPDFView.self, touchSelector) == class_getInstanceMethod(PDFView.self, touchSelector)
            if ProcessInfo.processInfo.arguments.contains("--ui-pen-touch-check") { try await Task.sleep(for: .seconds(60)) }
            checkpoint("opened",reading)
            checks["reading.continuousDefault"] = view.displayMode == .singlePageContinuous && view.displayDirection == .vertical && !view.isUsingPageViewController
            checks["reading.widthFit"] = abs(view.scaleFactor * document.page(at:0)!.bounds(for:.cropBox).width - (view.bounds.width-16)) < 2
            reading.jump(26); await settle()
            checks["reading.jumpToPage"] = reading.currentPage == 26
            view.restoreAfterDocumentChange(PDFReadingLocation(page:25,x:0.5,y:0.35)); await settle()
            checkpoint("centered",reading)
            let before = view.snapshot()!
            let normalHeight = view.bounds.height
            capture("ipad-width.png")
            reading.controlsVisible = false; await settle()
            checkpoint("immersive",reading)
            let immersed = view.snapshot()!
            checks["reading.immersiveExpandsViewport"] = view.bounds.height > normalHeight + 20
            checks["reading.immersiveKeepsAnchor"] = before.page == immersed.page && abs(before.y-immersed.y) < 0.035
            capture("ipad-immersive.png")
            reading.controlsVisible = true; await settle()
            reading.fit = .page; await settle()
            checkpoint("fit-page",reading)
            let page = view.currentPage!
            let fitSize = page.bounds(for:.cropBox).size
            checks["reading.fitPage"] = view.scaleFactor*fitSize.height <= view.bounds.height && view.scaleFactor*fitSize.width <= view.bounds.width
            reading.layout = .pages; await settle()
            checkpoint("horizontal",reading)
            checks["reading.horizontalPages"] = view.isUsingPageViewController && view.displayDirection == .horizontal && view.displayMode == .singlePage
            view.goToNextPage(nil); await settle()
            checks["reading.horizontalNext"] = reading.currentPage == 27
            reading.layout = .continuous; reading.fit = .width; await settle()
            view.restoreAfterDocumentChange(PDFReadingLocation(page:25,x:0.5,y:0.35)); await settle()
            let rotationAnchor = view.snapshot()!
            // Resize the real component through portrait/landscape dimensions.
            let originalFrame = view.frame
            view.frame.size = CGSize(width:600,height:800); view.setNeedsLayout(); view.layoutIfNeeded(); await settle()
            let portrait = view.snapshot()!
            view.frame.size = CGSize(width:800,height:600); view.setNeedsLayout(); view.layoutIfNeeded(); await settle()
            let landscape = view.snapshot()!
            checks["reading.resizeKeepsPage"] = portrait.page == rotationAnchor.page && landscape.page == rotationAnchor.page
            checks["reading.resizeKeepsSection"] = abs(portrait.y-rotationAnchor.y) < 0.04 && abs(landscape.y-rotationAnchor.y) < 0.04
            view.frame = originalFrame; view.setNeedsLayout(); view.layoutIfNeeded(); await settle()
            checks["reading.overlayAligned"] = ((view.pageOverlayViewProvider as? HandwritingOverlayProvider)?.alignmentError(view.snapshot()!.page) ?? 999) < 0.5
            reading.persist()
            checkpoint("before-save",reading)
            guard let saved = reading.restoredLocation else { throw PDFAnnotationError.invalidResponse }
            let newFile = root.appendingPathComponent("download-renamed.pdf")
            if files.fileExists(atPath:newFile.path) { try files.removeItem(at:newFile) }
            try files.copyItem(at:file,to:newFile)
            hosting.dismiss(animated:false); presented = nil; await settle()
            let reopened = PDFReadingController(store:store)
            await reopened.prepare(file:newFile,context:context,pageCount:document.pageCount)
            checks["reading.progressRestoredAfterRename"] = reopened.restoredLocation == saved && reopened.layout == .continuous && reopened.fit == .width
            let second = UIHostingController(rootView:LibraryPDFReader(file:newFile,title:book.title,annotationContext:context,readingController:reopened))
            second.modalPresentationStyle = .fullScreen
            parent.present(second,animated:false); presented = second; await settle()
            let restored = reopened.view?.snapshot()
            checks["reading.reopenedAtSameSection"] = restored?.page == saved.page && abs((restored?.y ?? -1)-saved.y) < 0.04
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x:0,y:0,width:612,height:792))
            let rotatedDocument = PDFDocument(data:renderer.pdfData { $0.beginPage() })!
            let rotatedPage = rotatedDocument.page(at:0)!
            rotatedPage.setBounds(CGRect(x:30,y:40,width:500,height:700),for:.cropBox); rotatedPage.rotation = 90
            let rotatedView = ReadingPDFView(frame:CGRect(x:0,y:0,width:600,height:800))
            LibraryPDFCanvas.configure(rotatedView,document:rotatedDocument)
            let rotatedReading = PDFReadingController(store:store)
            rotatedView.attach(rotatedReading); rotatedView.apply(layout:.continuous,fit:.width)
            parent.view.addSubview(rotatedView); await settle()
            let box = rotatedPage.bounds(for:.cropBox)
            let corners = [CGPoint(x:box.minX,y:box.minY),CGPoint(x:box.maxX,y:box.minY),CGPoint(x:box.minX,y:box.maxY),CGPoint(x:box.maxX,y:box.maxY)].map { rotatedView.convert($0,from:rotatedPage) }
            let drawnWidth = corners.map(\.x).max()! - corners.map(\.x).min()!
            checks["reading.rotatedCropFitsWidth"] = abs(drawnWidth - (rotatedView.bounds.width-16)) < 2
            rotatedView.removeFromSuperview()
            checks["reading.textSelectable"] = !(document.page(at:25)?.string?.isEmpty ?? true)
            checks["reading.originalUnchanged"] = try PDFHandwritingModel.hashFile(file) == digest
            capture("ipad-reopened.png")
            let report: [String:Any] = ["checks":checks,"before": ["page":before.page,"y":before.y],"immersive":["page":immersed.page,"y":immersed.y],"rotationAnchor":["page":rotationAnchor.page,"y":rotationAnchor.y],"portrait":["page":portrait.page,"y":portrait.y],"landscape":["page":landscape.page,"y":landscape.y],"saved":["page":saved.page,"y":saved.y],"reopened":["page":restored?.page ?? -1,"y":restored?.y ?? -1]]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"))
        } catch { checks["reading.completed"] = false }
        return checks
    }
}
#endif
