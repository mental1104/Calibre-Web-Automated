import SwiftUI
import WebKit
import CryptoKit
import LibraryConnection

private struct EPUBLocalHighlights: Codable {
    var revision=0
    var items: [EPUBHighlight]=[]
    var base: [EPUBHighlight]=[]
    var mutation=UUID().uuidString
    var dirty=false
    var pending: EPUBHighlightUpload? = nil
}

enum EPUBReadingMode:String,CaseIterable { case vertical,horizontal }

@MainActor
final class EPUBReadingModel: ObservableObject {
    @Published var progressSync: ReadingProgressSync?
    private var resumedPosition: String?
    private var recordedOpen=false
    @Published var errorMessage: String?
    @Published var ready=false
    @Published var pagingReady=false
    @Published var turning=false
    @Published var selecting=false
    @Published var controlsVisible=true
    @Published var paginationError:String?
    @Published var chapterTitle=""
    @Published var chapterPage=1
    @Published var chapterPages=1
    @Published var canGoPrevious=false
    @Published var canGoNext=false
    @Published var mode:EPUBReadingMode { didSet { preferences.set(mode.rawValue,forKey:"epub.readingMode") } }
    @Published var paperFontSize:Int { didSet { preferences.set(paperFontSize,forKey:"epub.paperFontSize") } }
    private let preferences:UserDefaults
    var turnPage:((Bool)->Void)?
    var showHighlights:(()->Void)?
    var retryPages:(()->Void)?
    let file: URL
    let context: PDFAnnotationContext
    private var directory: URL?
    private var version=""
    private var local=EPUBLocalHighlights()
    private var opened=false
    private var syncing=false
    private var annotationsReady=false
    private var syncKey: String?
    private var synchronization: Task<Void,Never>?
    private var synchronizeAgain=false
    var didSynchronize: ((Any)->Void)?
    init(file: URL, context: PDFAnnotationContext, preferences:UserDefaults = .standard) {
        self.file=file;self.context=context;self.preferences=preferences
        mode=EPUBReadingMode(rawValue:preferences.string(forKey:"epub.readingMode") ?? "") ?? .vertical
        let font=preferences.integer(forKey:"epub.paperFontSize")
        paperFontSize=(85...175).contains(font) ? font:110
    }
    private var stateFile: URL { directory!.appendingPathComponent("highlights.json") }
    func prepare() async throws {
        guard !opened else { return }
        try await prepareAnnotations()
        let sync=ReadingProgressSync(context:context,format:"EPUB",version:version)
        let fallback=position.map { ReadingLocator(cfi:$0) }
        resumedPosition=sync.openLocally(fallback:fallback)?.cfi
        progressSync=sync
        opened=true
    }
    /// 只恢复批注文件和队列；后台补传不创建阅读进度或改变最近阅读位置。
    func prepareAnnotations() async throws {
        guard !annotationsReady else{return}
        let source=file
        version=try await Task.detached { try PDFHandwritingModel.hashFile(source) }.value
        let identity=context.server.absoluteString+"\n"+context.username+"\n"+context.book.uuid
        let key=SHA256.hash(data:Data(identity.utf8)).map { String(format:"%02x",$0) }.joined()
        directory=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("EPUBHighlights/v1/\(key)/\(version)")
        try FileManager.default.createDirectory(at:directory!,withIntermediateDirectories:true)
        if FileManager.default.fileExists(atPath:stateFile.path) {
            local=try JSONDecoder().decode(EPUBLocalHighlights.self,from:Data(contentsOf:stateFile))
            guard local.items.allSatisfy(\.isValid) else { throw EPUBHighlightError.invalidResponse }
        }
        annotationsReady=true
        syncKey=AnnotationSyncCenter.shared.register(context:context,file:file,format:"EPUB",version:version) { [weak self] in
            guard let self,self.context.client != nil else{return false};_=await self.synchronize();return true
        }
    }
    private func persist() throws { try JSONEncoder().encode(local).write(to:stateFile,options:.atomic) }
    func value(pending: Bool=false) throws -> Any {
        var object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(local)) as! [String:Any]
        object["pending"]=pending || local.dirty
        object["file_version"]=version
        object["syncError"]=errorMessage
        object["syncStatus"]=AnnotationSyncCenter.shared.state(context:context,format:"EPUB")?.message
        return object
    }
    /// 原子保存 items 草稿后立即同步；已有未知结果的上传保持原请求编号。
    func save(_ items: [EPUBHighlight]) async throws -> Any {
        _=try saveLocally(items,startSync:false)
        return await synchronize()
    }
    func saveLocally(_ items:[EPUBHighlight],startSync:Bool=true) throws -> Any {
        guard items.count <= 2000, items.allSatisfy(\.isValid), Set(items.map(\.id)).count==items.count else { throw EPUBHighlightError.invalidResponse }
        var next=local;next.items=items;next.dirty=true;next.mutation=UUID().uuidString
        try JSONEncoder().encode(next).write(to:stateFile,options:.atomic)
        local=next
        AnnotationSyncCenter.shared.edited(syncKey)
        if startSync {Task { _=await synchronize() }}
        return try value(pending:true)
    }
    /// 返回最新本地快照，并等待同一个串行上传任务；网络失败由持久队列恢复。
    func synchronize() async -> Any {
        if let synchronization {synchronizeAgain=true;await synchronization.value;return (try? value()) ?? [:]}
        guard context.client != nil,annotationsReady else{return (try? value(pending:true)) ?? [:]}
        let task=Task {
            defer{self.synchronization=nil}
            repeat {self.synchronizeAgain=false;await self.performSync()} while self.synchronizeAgain
        }
        synchronization=task;await task.value
        let result=(try? value(pending:errorMessage != nil)) ?? [:];didSynchronize?(result);return result
    }
    /// 逐个确认不可变请求；确认期间的新编辑留在 local 中继续排队，不被旧响应覆盖。
    private func performSync() async {
        guard let client=context.client else{return}
        syncing=true;defer{syncing=false}
        var token=AnnotationSyncCenter.shared.begin(syncKey)
        do {
            let metadata=try await client.epubHighlightDocument(bookID:context.book.id)
            guard metadata.book_uuid.lowercased()==context.book.uuid.lowercased(),metadata.file_version==version else { throw EPUBHighlightError.differentFile }
            while true {
                token=AnnotationSyncCenter.shared.begin(syncKey)
                if local.pending == nil {
                    let remote=try await client.epubHighlights(bookID:context.book.id,version:version)
                    if local.dirty {
                        local.items=try EPUBHighlight.merge(base:local.base,local:local.items,remote:remote.items)
                        local.base=remote.items;local.revision=remote.revision
                        local.pending=EPUBHighlightUpload(baseRevision:remote.revision,mutationID:local.mutation,items:local.items)
                        try persist()
                    } else { local.revision=remote.revision;local.items=remote.items;local.base=remote.items;break }
                }
                guard let pending=local.pending else{break}
                let saved: EPUBHighlightSnapshot
                do { saved=try await client.saveEPUBHighlights(bookID:context.book.id,version:version,upload:pending) }
                catch PDFAnnotationError.conflict(_) {
                    // 服务端明确拒绝后才重建请求；断网、超时仍保留原 pending。
                    local.pending=nil;local.mutation=UUID().uuidString;try persist();continue
                }
                let unchanged=local.mutation == pending.mutation_id
                local.pending=nil;local.revision=saved.revision;local.base=saved.items
                if unchanged { local.items=saved.items;local.dirty=false }
                try persist()
                // 下一轮读取当前云端，兼容服务器对旧 mutation 返回历史确认的情况。
            }
            local.dirty=false;try persist();errorMessage=nil
            AnnotationSyncCenter.shared.acknowledged(syncKey,token:token,pending:local.dirty)
        } catch {
            errorMessage=error.localizedDescription
            let blocked:Bool
            switch error {case EPUBHighlightError.conflict, EPUBHighlightError.differentFile:blocked=true;default:blocked=false}
            AnnotationSyncCenter.shared.failed(syncKey,error:error.localizedDescription,conflict:blocked)
        }
    }
    /// 退出阅读时申请有限后台时间补传；本地 JSON 已在每次编辑前持久化。
    func finish() { AnnotationSyncCenter.shared.finish { _=await self.synchronize() } }

    /// 显式解决批注冲突；useCloud 为真采用云端，否则基于最新 revision 重提本机内容。
    func resolveHighlights(useCloud: Bool) async {
        if let synchronization { await synchronization.value }
        guard let client=context.client,let directory else{return}
        do {
            let remote=try await client.epubHighlights(bookID:context.book.id,version:version)
            try JSONEncoder().encode(local).write(to:directory.appendingPathComponent("recovery-\(UUID().uuidString).json"),options:.atomic)
            local.pending=nil;local.base=remote.items;local.revision=remote.revision
            if useCloud { local.items=remote.items;local.dirty=false } else { local.dirty=true;local.mutation=UUID().uuidString }
            try persist();_=await synchronize()
        } catch { AnnotationSyncCenter.shared.failed(syncKey,error:error.localizedDescription) }
    }
    var position: String? { resumedPosition ?? directory.flatMap { try? String(contentsOf:$0.appendingPathComponent("position.txt"),encoding:.utf8) } }
    func savePosition(_ value: String, progress: Double? = nil) {
        guard value.hasPrefix("epubcfi("),value.utf8.count<8192,let directory else{return}
        try? Data(value.utf8).write(to:directory.appendingPathComponent("position.txt"),options:.atomic)
        resumedPosition=value
        progressSync?.record(.init(cfi:value),progress:progress,opened:!recordedOpen)
        recordedOpen=true
    }
}

struct LibraryEPUBReader: View {
    @StateObject private var model: EPUBReadingModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    init(file: URL, context: PDFAnnotationContext, model: EPUBReadingModel? = nil) { _model=StateObject(wrappedValue:model ?? EPUBReadingModel(file:file,context:context)) }
    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                if let error=model.errorMessage { Text(error).font(.caption).foregroundStyle(.orange).padding(8) }
                if let error=model.paginationError {
                    HStack { Text(error).font(.caption);Button(L10n.text("Retry")){model.retryPages?()} }.padding(8)
                }
                ZStack {
                    EPUBWebReader(model:model)
                    if !model.ready && model.errorMessage == nil { ProgressView(L10n.text("Opening EPUB...")) }
                }
                if model.mode == .horizontal {
                    HStack(spacing:16) {
                        Button(L10n.text("Previous page"),systemImage:"chevron.left"){model.turnPage?(false)}.labelStyle(.iconOnly).disabled(!model.pagingReady || !model.canGoPrevious || model.selecting)
                        Text(model.chapterTitle).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                        Text(L10n.format("Page %lld of %lld",Int64(model.chapterPage),Int64(model.chapterPages))).monospacedDigit()
                        Button(L10n.text("Next page"),systemImage:"chevron.right"){model.turnPage?(true)}.labelStyle(.iconOnly).disabled(!model.pagingReady || !model.canGoNext || model.selecting)
                    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal,UIDevice.current.userInterfaceIdiom == .phone ? 12:24).frame(minHeight:44)
                        .opacity(model.controlsVisible ? 1:0).allowsHitTesting(model.controlsVisible).accessibilityHidden(!model.controlsVisible)
                        .background(Color(red:247/255,green:242/255,blue:232/255))
                }
            }
            .safeAreaInset(edge:.top) {
                VStack(spacing:6) {
                    AnnotationSyncBadge(context:model.context,format:"EPUB")
                    if AnnotationSyncCenter.shared.state(context:model.context,format:"EPUB")?.phase == .conflict {
                        HStack {
                            Button(L10n.text("Use cloud annotations")){Task{await model.resolveHighlights(useCloud:true)}}
                            Button(L10n.text("Keep local annotations")){Task{await model.resolveHighlights(useCloud:false)}}
                        }.font(.caption)
                    }
                    if let sync=model.progressSync { ReadingSyncBanner(sync:sync) }
                }.padding(.vertical,4)
            }
            .onDisappear { model.progressSync?.finish();model.finish() }
            .onChange(of:scenePhase) { _, phase in if phase != .active { model.progressSync?.finish();model.finish() } else { Task { _=await model.synchronize();await model.progressSync?.flush() } } }
            .navigationTitle(model.context.book.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.topBarLeading) {
                    Menu {
                        Picker(L10n.text("Reading mode"),selection:$model.mode) {
                            Text(L10n.text("Vertical scroll")).tag(EPUBReadingMode.vertical)
                            Text(L10n.text("Horizontal page turn")).tag(EPUBReadingMode.horizontal)
                        }
                    }label:{Label(L10n.text("Reading mode"),systemImage:"rectangle.on.rectangle")}
                    .disabled(!model.ready || model.turning || model.selecting).accessibilityIdentifier("epubReadingMode")
                }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    if model.mode == .horizontal {
                        Button(L10n.text("Highlights"),systemImage:"highlighter"){model.showHighlights?()}.labelStyle(.iconOnly).disabled(!model.ready || model.turning)
                        Menu {
                            Button(L10n.text("Smaller text")){model.paperFontSize=max(85,model.paperFontSize-10)}.disabled(model.paperFontSize<=85)
                            Button(L10n.text("Larger text")){model.paperFontSize=min(175,model.paperFontSize+10)}.disabled(model.paperFontSize>=175)
                        }label:{Label(L10n.text("Text size"),systemImage:"textformat.size")}.labelStyle(.iconOnly).disabled(!model.pagingReady || model.selecting)
                    }
                    Button(L10n.text("Done")){model.progressSync?.finish();model.finish();dismiss()}
                }
            }
            .toolbar(model.mode == .vertical || model.controlsVisible ? .visible:.hidden,for:.navigationBar)
            .modifier(EPUBPaperChrome(enabled:model.mode == .horizontal))
            .statusBarHidden(model.mode == .horizontal && !model.controlsVisible)
            .accessibilityAction(named:L10n.text("Show reading controls")){model.controlsVisible=true}
        }
    }
}

private struct EPUBPaperChrome:ViewModifier {
    let enabled:Bool
    @ViewBuilder func body(content:Content)->some View {
        if enabled {
            content.toolbarBackground(Color(red:247/255,green:242/255,blue:232/255),for:.navigationBar)
                .toolbarBackground(.visible,for:.navigationBar).preferredColorScheme(.light)
        }else{content}
    }
}

private struct EPUBWebReader: UIViewControllerRepresentable {
    @ObservedObject var model:EPUBReadingModel
    func makeCoordinator()->Coordinator{Coordinator(model)}
    func makeUIViewController(context:Context)->EPUBPageCurlHost {
        let config=WKWebViewConfiguration();config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator,name:"epub")
        config.preferences.javaScriptCanOpenWindowsAutomatically=false
        let web=WKWebView(frame:.zero,configuration:config);web.isOpaque=false;web.accessibilityIdentifier="epubReader"
        let host=EPUBPageCurlHost(model:model,web:web);host.loadViewIfNeeded()
        context.coordinator.view=web;context.coordinator.host=host;web.navigationDelegate=context.coordinator
        model.didSynchronize = { [weak web] value in
            guard let data=try? JSONSerialization.data(withJSONObject:value) else{return}
            web?.evaluateJavaScript("window.epubHighlights?.update(\(String(decoding:data,as:UTF8.self)))",completionHandler:nil)
        }
        host.reloadEngine={ [weak web,weak model] in
            guard let web,let model else{return}
            let asset=model.mode == .horizontal ? EPUBReaderAssets.paper:EPUBReaderAssets.index
            web.loadFileURL(asset,allowingReadAccessTo:asset.deletingLastPathComponent())
        }
        model.turnPage={ [weak host] forward in host?.turn(forward:forward) }
        model.showHighlights={ [weak host] in host?.showHighlights() }
        model.retryPages={ [weak host] in host?.retry() }
        host.update();return host
    }
    func updateUIViewController(_ host:EPUBPageCurlHost,context:Context){host.update()}
    static func dismantleUIViewController(_ host:EPUBPageCurlHost,coordinator:Coordinator){host.close()}

    final class Coordinator: NSObject,WKNavigationDelegate,WKScriptMessageHandler {
        let model: EPUBReadingModel
        weak var view: WKWebView?
        weak var host:EPUBPageCurlHost?
        private var pendingPosition:String?
        init(_ model: EPUBReadingModel){self.model=model}
        func webView(_ webView: WKWebView,decidePolicyFor action: WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void){
            let url=action.request.url
            if action.targetFrame?.isMainFrame == true { decisionHandler([EPUBReaderAssets.index,EPUBReaderAssets.paper].contains(where:{$0==url}) ? .allow:.cancel) }
            else { decisionHandler(["about","blob","file"].contains(url?.scheme ?? "") ? .allow:.cancel) }
        }
        func webView(_ webView: WKWebView,didFinish navigation: WKNavigation!){
            Task { @MainActor in
                do {
                    let asset=webView.url
                    try await model.prepare()
                    guard webView.url==asset else{return}
                    model.progressSync?.restore={ [weak self] location in
                        guard let cfi=location.cfi else{return}
                        self?.restorePosition(cfi)
                    }
                    let size=try model.file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                    guard size>0,size<50_000_000 else{throw EPUBHighlightError.invalidResponse}
                    let config:[String:Any]=["book":try Data(contentsOf:model.file).base64EncodedString(),"zh":L10n.bundle.preferredLocalizations.first?.hasPrefix("zh") == true,"position":model.position as Any? ?? NSNull(),"fontSize":model.paperFontSize]
                    let data=try JSONSerialization.data(withJSONObject:config)
                    webView.evaluateJavaScript("void window.startReader(\(String(decoding:data,as:UTF8.self)))") { _,error in if error != nil { self.model.errorMessage=L10n.text("Could not open this EPUB or its highlights.") } }
                } catch{model.errorMessage=error.localizedDescription}
            }
        }
        func userContentController(_ controller: WKUserContentController,didReceive message: WKScriptMessage){
            guard message.frameInfo.isMainFrame,let body=message.body as? [String:Any],let action=body["action"] as? String,let id=body["id"] as? Int else{return}
            if action=="ready"{model.ready=true;host?.ready();if let pendingPosition{self.pendingPosition=nil;restorePosition(pendingPosition)};return}
            if action=="error"{model.errorMessage=L10n.text("Could not open this EPUB or its highlights.");return}
            if action=="position",let position=body["value"] as? String{model.savePosition(position);host?.relocated(position);return}
            if action=="readingProgress",let value=body["value"] as? [String:Any],let cfi=value["cfi"] as? String {
                model.savePosition(cfi,progress:value["progress"] as? Double);return
            }
            if action=="selection",let selected=body["value"] as? Bool{model.selecting=selected;host?.interactionChanged();return}
            if action=="chrome",model.mode == .horizontal,!model.selecting,!model.turning{model.controlsVisible.toggle();return}
            if action=="painted"{host?.painted();return}
            Task { @MainActor in
                do {
                    let value:Any
                    if action=="load" {value=try model.value(pending:true);Task{_=await model.synchronize()}}
                    else if action=="sync" { value=await model.synchronize() }
                    else if action=="save",let raw=body["value"] as? [String:Any],let items=raw["items"] {
                        value=try model.saveLocally(JSONDecoder().decode([EPUBHighlight].self,from:JSONSerialization.data(withJSONObject:items)))
                    } else { throw EPUBHighlightError.invalidResponse }
                    let data=try JSONSerialization.data(withJSONObject:value)
                    view?.evaluateJavaScript("window.nativeReply(\(id),\(String(decoding:data,as:UTF8.self)),null)", completionHandler: { _,_ in })
                } catch {
                    let data=try? JSONSerialization.data(withJSONObject:[error.localizedDescription])
                    if let data { view?.evaluateJavaScript("window.nativeReply(\(id),null,\(String(decoding:data,as:UTF8.self))[0])", completionHandler: { _,_ in }) }
                }
            }
        }
        private func restorePosition(_ cfi:String) {
            guard model.ready else{pendingPosition=cfi;return}
            guard let data=try? JSONEncoder().encode(cfi) else{return}
            view?.evaluateJavaScript("window.epubRendition.display(\(String(decoding:data,as:UTF8.self)))",completionHandler:nil)
        }
    }
}

#if DEBUG
@MainActor
enum EPUBReadingDeviceCheck {
    static func run(client: LibraryClient,account: LibraryAccount) async {
        let manager=FileManager.default,root=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("epub-highlight-check")
        let preferenceSuite="LibraryPad.epub-check."+UUID().uuidString
        let testPreferences=UserDefaults(suiteName:preferenceSuite)!
        defer{testPreferences.removePersistentDomain(forName:preferenceSuite)}
        var report:[String:Any]=[:],checks:[String:Bool]=[:]
        var host:UIViewController?
        defer{host?.dismiss(animated:false)}
        func save(_ phase:String){report["phase"]=phase;report["checks"]=checks;try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"))}
        func capture(_ name:String){guard let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first,let window=scene.windows.first(where:{$0.isKeyWindow}) else{return};let image=UIGraphicsImageRenderer(bounds:window.bounds).image{_ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true)};try? image.pngData()?.write(to:root.appendingPathComponent(name))}
        func descendants(_ view:UIView)->[UIView]{[view]+view.subviews.flatMap(descendants)}
        func wait(_ model:EPUBReadingModel) async throws {
            for _ in 0..<200 {if model.ready{return};try await Task.sleep(for:.milliseconds(200))}
            throw EPUBHighlightError.invalidResponse
        }
        do {
            try manager.createDirectory(at:root,withIntermediateDirectories:true)
            // Recover only a test UUID recorded by a previously interrupted check.
            if let data=try? Data(contentsOf:root.appendingPathComponent("report.json")),let previous=try? JSONSerialization.jsonObject(with:data) as? [String:Any],previous["phase"] as? String == "failed",let id=previous["testHighlightID"] as? String {
                let metadata=try await client.epubHighlightDocument(bookID:171)
                let old=try await client.epubHighlights(bookID:171,version:metadata.file_version)
                if old.items.contains(where:{$0.id==id}) { _=try await client.saveEPUBHighlights(bookID:171,version:metadata.file_version,upload:.init(baseRevision:old.revision,mutationID:UUID().uuidString,items:old.items.filter{$0.id != id})) }
            }
            save("starting")
            guard let book=try await client.books(query:"Pride and Prejudice",limit:10).rows.first(where:{$0.id==171}),let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first,let parent=scene.windows.first(where:{$0.isKeyWindow})?.rootViewController else{throw EPUBHighlightError.invalidResponse}
            let downloaded=try await client.download(book:book,format:"EPUB"){_ in};defer{try? manager.removeItem(at:downloaded)}
            let file=root.appendingPathComponent("book.epub");try? manager.removeItem(at:file);try manager.copyItem(at:downloaded,to:file)
            let metadata=try await client.epubHighlightDocument(bookID:book.id)
            report["fileVersion"]=metadata.file_version
            checks["epub.originalHashMatches"]=try PDFHandwritingModel.hashFile(file)==metadata.file_version
            let original=try await client.epubHighlights(bookID:book.id,version:metadata.file_version)
            let context=PDFAnnotationContext(book:book,server:account.server,username:account.username+"|epub-qa",client:client)
            let model=EPUBReadingModel(file:file,context:context,preferences:testPreferences)
            let controller=UIHostingController(rootView:LibraryEPUBReader(file:file,context:context,model:model));controller.modalPresentationStyle = .fullScreen
            parent.present(controller,animated:false);host=controller;save("opening-engine")
            do{try await wait(model)}catch{
                report["readerError"]=model.errorMessage as Any? ?? NSNull()
                if let web=descendants(controller.view).compactMap({$0 as? WKWebView}).first { report["engineDiagnostic"]=try? await web.evaluateJavaScript("JSON.stringify({body:document.body.innerText,epub:typeof ePub,zip:typeof JSZip,book:!!window.epubBook,rendition:!!window.epubRendition})") }
                throw error
            }
            guard let web=descendants(controller.view).compactMap({$0 as? WKWebView}).first else{throw EPUBHighlightError.invalidResponse}
            checks["epub.engineReady"]=true;save("selecting-text")
            var selection=""
            let spine=try await web.evaluateJavaScript("epubBook.spine.spineItems.slice(0,12).map(x=>x.href)") as! [String]
            for href in spine {
                let literal=String(decoding:try JSONEncoder().encode(href),as:UTF8.self)
                _=try await web.evaluateJavaScript("void epubRendition.display(\(literal))")
                try await Task.sleep(for:.milliseconds(600))
                selection=(try await web.evaluateJavaScript("""
                (()=>{const content=epubRendition.getContents().find(c=>c.document.body.textContent.trim().length>100);if(!content)return '';const walker=content.document.createTreeWalker(content.document.body,NodeFilter.SHOW_TEXT);let node;while(node=walker.nextNode()){if(node.textContent.trim().length>60&&!node.parentElement.closest('style,script'))break;}if(!node)return '';const range=content.document.createRange();range.setStart(node,0);range.setEnd(node,Math.min(node.textContent.length,55));content.window.getSelection().removeAllRanges();content.window.getSelection().addRange(range);const cfi=content.cfiFromRange(range);epubRendition.emit('selected',cfi,content);return cfi;})()
                """)) as! String
                if !selection.isEmpty {break}
            }
            checks["epub.rangeCFI"]=selection.hasPrefix("epubcfi(")&&selection.contains(",")
            _=try await web.evaluateJavaScript("document.querySelector('[data-color=yellow]').click(); true")
            var saved=original
            for _ in 0..<50 {
                try await Task.sleep(for:.milliseconds(300));saved=try await client.epubHighlights(bookID:book.id,version:metadata.file_version)
                if saved.items.contains(where:{$0.cfi==selection}){break}
            }
            guard let added=saved.items.first(where:{$0.cfi==selection}),!original.items.contains(where:{$0.id==added.id}) else{throw EPUBHighlightError.invalidResponse}
            checks["epub.selectedTextSaved"]=added.color=="yellow" && !added.text.isEmpty
            report["testHighlightID"]=added.id
            _=try await web.evaluateJavaScript("epubRendition.themes.fontSize('140%');true")
            try await Task.sleep(for:.seconds(1));capture("ipad-epub-highlight.png")
            checks["epub.svgLayer"]=((try await web.evaluateJavaScript("document.querySelectorAll('iframe').length>0 && Object.keys(epubRendition.annotations._annotations).length>0")) as? Bool)==true
            controller.dismiss(animated:false);host=nil;save("reopening-offline")
            let offlineContext=PDFAnnotationContext(book:book,server:account.server,username:context.username,client:nil)
            let offline=EPUBReadingModel(file:file,context:offlineContext,preferences:testPreferences)
            let reopened=UIHostingController(rootView:LibraryEPUBReader(file:file,context:offlineContext,model:offline));reopened.modalPresentationStyle = .fullScreen
            parent.present(reopened,animated:false);host=reopened;try await wait(offline)
            guard let offlineWeb=descendants(reopened.view).compactMap({$0 as? WKWebView}).first else{throw EPUBHighlightError.invalidResponse}
            let current=try await offlineWeb.evaluateJavaScript("JSON.stringify(epubHighlights.getState())") as! String
            let restored=try JSONDecoder().decode(EPUBHighlightSnapshot.self,from:Data(current.utf8))
            checks["epub.offlineRestoration"]=restored.items.contains(where:{$0.id==added.id})
            _=try await offlineWeb.evaluateJavaScript("Array.from(document.querySelectorAll('#library-epub-highlights button')).find(b=>b.textContent.startsWith('高亮列表')||b.textContent.startsWith('Highlights')).click();true")
            try await Task.sleep(for:.milliseconds(300));capture("ipad-epub-offline-list.png")
            let idLiteral=String(decoding:try JSONEncoder().encode(added.id),as:UTF8.self)
            _=try await offlineWeb.evaluateJavaScript("Array.from(document.querySelectorAll('[data-highlight-id]')).find(x=>x.dataset.highlightId===\(idLiteral)).querySelector('button:last-child').click();true")
            try await Task.sleep(for:.milliseconds(300))
            let removed=try await offlineWeb.evaluateJavaScript("!epubHighlights.getState().items.some(x=>x.id===\(idLiteral))") as? Bool
            checks["epub.offlineDelete"]=removed==true
            reopened.dismiss(animated:false);host=nil
            let reconnected=EPUBReadingModel(file:file,context:context,preferences:testPreferences);try await reconnected.prepare();_=await reconnected.synchronize()
            let final=try await client.epubHighlights(bookID:book.id,version:metadata.file_version)
            checks["epub.pendingDeleteSynced"] = !final.items.contains(where:{$0.id==added.id})
            checks["epub.otherHighlightsKept"]=original.items.allSatisfy{final.items.contains($0)}
            checks["epub.originalUnchanged"]=try PDFHandwritingModel.hashFile(file)==metadata.file_version
            report["passed"]=checks.values.allSatisfy{$0};save("finished")
        }catch{
            report["error"]=error.localizedDescription;report["passed"]=false
            if let id=report["testHighlightID"] as? String,let version=report["fileVersion"] as? String {
                if let current=try? await client.epubHighlights(bookID:171,version:version),current.items.contains(where:{$0.id==id}) {
                    _=try? await client.saveEPUBHighlights(bookID:171,version:version,upload:.init(baseRevision:current.revision,mutationID:UUID().uuidString,items:current.items.filter{$0.id != id}))
                }
            }
            save("failed")
        }
    }
}
#endif
