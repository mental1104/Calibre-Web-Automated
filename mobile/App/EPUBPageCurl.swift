import UIKit
import WebKit
import LibraryConnection

struct EPUBPaperLocation: Decodable, Equatable {
    let cfi: String
    let atStart: Bool
    let atEnd: Bool
    let page: Int
    let total: Int
    let title: String
    var progress: Double? = nil
}

/// A live page supports selection. Only adjacent pages use snapshots during UIKit's curl.
final class EPUBPaperPage: UIViewController {
    var location: EPUBPaperLocation
    let imageView=UIImageView()
    init(_ location: EPUBPaperLocation, image: UIImage?) {
        self.location=location
        super.init(nibName:nil,bundle:nil)
        imageView.image=image
    }
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    override func loadView(){
        view=UIView();view.backgroundColor=EPUBPageCurlHost.paper
        imageView.contentMode = .scaleToFill;imageView.isUserInteractionEnabled=true
        view.addSubview(imageView)
    }
    override func viewDidLayoutSubviews(){super.viewDidLayoutSubviews();imageView.frame=view.bounds;for child in view.subviews where child !== imageView{child.frame=view.bounds}}
    func embed(_ web:WKWebView){loadViewIfNeeded();web.removeFromSuperview();view.insertSubview(web,belowSubview:imageView);web.frame=view.bounds}
    func cover(_ image:UIImage?){imageView.image=image;imageView.isHidden=false;view.bringSubviewToFront(imageView)}
    func uncover(){imageView.isHidden=true}
}

@MainActor
final class EPUBPageCurlHost: UIViewController,UIPageViewControllerDataSource,UIPageViewControllerDelegate {
    static let paper=UIColor(red:247/255,green:242/255,blue:232/255,alpha:1)
    let model:EPUBReadingModel
    let web:WKWebView
    var reloadEngine:(()->Void)?
    private(set) var pager:UIPageViewController?
    private(set) var current:EPUBPaperPage?
    private(set) var previousPage:EPUBPaperPage?
    private(set) var nextPage:EPUBPaperPage?
    private var mode:EPUBReadingMode?
    private var fontSize=110
    private var engineReady=false
    private var preparing=false
    private var animating=false
    private var dirty=true
    private var reflow=false
    private var appliedFont=110
    private var lastSize=CGSize.zero
    private var epoch=0
    private var renderTask:Task<Void,Never>?
    init(model:EPUBReadingModel,web:WKWebView){self.model=model;self.web=web;super.init(nibName:nil,bundle:nil)}
    required init?(coder:NSCoder){fatalError("init(coder:) has not been implemented")}
    override func loadView(){view=UIView();view.backgroundColor = .clear}
    override func viewDidLayoutSubviews(){
        super.viewDidLayoutSubviews()
        if mode != model.mode {update();return}
        if let pager {
            let width=min(view.bounds.width,820)
            pager.view.frame=CGRect(x:(view.bounds.width-width)/2,y:0,width:width,height:view.bounds.height)
            if current?.view.superview != nil {current?.view.layoutIfNeeded()}
            if engineReady,lastSize != pager.view.bounds.size,pager.view.bounds.width>0 {
                lastSize=pager.view.bounds.size;invalidate(reflow:true)
            }
        }else{web.frame=view.bounds}
    }
    func update(){
        guard view.bounds.width>0,view.bounds.height>0 else{view.setNeedsLayout();return}
        guard mode != model.mode else {
            if fontSize != model.paperFontSize {fontSize=model.paperFontSize;invalidate(reflow:true)}
            updateGestures();return
        }
        epoch+=1;renderTask?.cancel();renderTask=nil
        engineReady=false;preparing=false;animating=false;dirty=true;reflow=false;lastSize = .zero
        mode=model.mode;fontSize=model.paperFontSize;appliedFont=fontSize
        model.ready=false;model.pagingReady=false;model.paginationError=nil;model.selecting=false
        web.removeFromSuperview()
        if let pager {pager.delegate=nil;pager.dataSource=nil;pager.willMove(toParent:nil);pager.view.removeFromSuperview();pager.removeFromParent()}
        pager=nil;current=nil;previousPage=nil;nextPage=nil
        if model.mode == .horizontal {
            let paging=UIPageViewController(transitionStyle:.pageCurl,navigationOrientation:.horizontal,options:[.spineLocation:UIPageViewController.SpineLocation.min.rawValue])
            let initial=EPUBPaperLocation(cfi:"",atStart:true,atEnd:false,page:1,total:1,title:"")
            let page=EPUBPaperPage(initial,image:nil);current=page
            // Supply the required page before UIKit loads or asks about the curl spine.
            paging.isDoubleSided=false
            let width=min(view.bounds.width,820)
            paging.view.frame=CGRect(x:(view.bounds.width-width)/2,y:0,width:width,height:view.bounds.height)
            paging.view.layoutIfNeeded()
            page.loadViewIfNeeded();page.view.frame=paging.view.bounds
            paging.setViewControllers([page],direction:.forward,animated:false)
            paging.dataSource=self;paging.delegate=self
            paging.view.backgroundColor=Self.paper;paging.view.clipsToBounds=true
            addChild(paging);view.addSubview(paging.view);paging.didMove(toParent:self);pager=paging
            page.loadViewIfNeeded();page.embed(web);page.uncover()
            view.backgroundColor=UIColor(red:233/255,green:227/255,blue:216/255,alpha:1)
            web.scrollView.isScrollEnabled=false;web.scrollView.bounces=false
            web.backgroundColor=Self.paper
        }else{
            view.backgroundColor = .clear;view.addSubview(web)
            web.scrollView.isScrollEnabled=true;web.scrollView.bounces=true;web.backgroundColor = .white
        }
        view.setNeedsLayout();view.layoutIfNeeded();updateGestures()
        reloadEngine?()
    }
    func ready(){engineReady=true;if model.mode == .horizontal {invalidate(reflow:false)}}
    func relocated(_ cfi:String){if cfi != current?.location.cfi && !preparing && !animating && engineReady {invalidate(reflow:false)}}
    func painted(){if model.mode == .horizontal {invalidate(reflow:false)}}
    func interactionChanged(){updateGestures();if !model.selecting{schedule()}}
    func showHighlights(){web.evaluateJavaScript("window.epubHighlights?.toggleList()",completionHandler:{_,_ in})}
    func retry(){invalidate(reflow:true)}
    private func invalidate(reflow:Bool){dirty=true;self.reflow=self.reflow||reflow;model.pagingReady=false;schedule()}
    private func updateGestures(){
        if animating{return}
        for gesture in pager?.gestureRecognizers ?? [] {
            // Middle-page taps belong to reader chrome; selection owns long presses and drag handles.
            gesture.isEnabled=gesture is UIPanGestureRecognizer && engineReady && !preparing && !animating && !model.selecting && model.pagingReady
        }
    }
    private func location(_ script:String,arguments:[String:Any]=[:]) async throws -> EPUBPaperLocation {
        let raw=try await web.callAsyncJavaScript(script,arguments:arguments,in:nil,contentWorld:.page)
        guard let raw,JSONSerialization.isValidJSONObject(raw) else{throw EPUBHighlightError.invalidResponse}
        let value=try JSONDecoder().decode(EPUBPaperLocation.self,from:JSONSerialization.data(withJSONObject:raw))
        guard !value.cfi.isEmpty,value.page>0,value.total>=value.page else{throw EPUBHighlightError.invalidResponse}
        return value
    }
    private func snapshot() async throws -> UIImage {
        let options=WKSnapshotConfiguration();options.afterScreenUpdates=true
        return try await web.takeSnapshot(configuration:options)
    }
    private func suspend(_ value:Bool) async throws {_ = try await web.callAsyncJavaScript("window.epubPaging.suspended=value",arguments:["value":value],in:nil,contentWorld:.page)}
    private func schedule(){
        guard model.mode == .horizontal,engineReady,dirty,!preparing,!animating,!model.selecting,web.bounds.width>0 else{updateGestures();return}
        preparing=true;dirty=false;model.turning=true;model.pagingReady=false;updateGestures()
        let token=epoch,needsReflow=reflow;reflow=false
        renderTask=Task{[weak self] in
            guard let self else{return}
            var anchor:EPUBPaperLocation?
            do{
                try await suspend(true)
                var here=try await location("return window.epubPaging.location()")
                anchor=here
                let cover=try await snapshot();current?.cover(cover)
                if needsReflow {
                    if appliedFont != fontSize {here=try await location("return await window.epubPaging.font(size)",arguments:["size":fontSize]);appliedFont=fontSize}
                    here=try await location("return await window.epubPaging.resize()")
                }
                guard epoch==token,!Task.isCancelled else{return}
                anchor=here
                current?.location=here
                let currentImage=needsReflow ? try await snapshot():cover;current?.cover(currentImage)
                var following:EPUBPaperPage?,preceding:EPUBPaperPage?
                if !here.atEnd {
                    let after=try await location("return await window.epubPaging.move('next')")
                    guard epoch==token,!Task.isCancelled else{return}
                    if after.cfi != here.cfi {following=EPUBPaperPage(after,image:try await snapshot())}
                    _=try await location("return await window.epubPaging.display(cfi)",arguments:["cfi":here.cfi])
                }
                if !here.atStart {
                    let before=try await location("return await window.epubPaging.move('prev')")
                    guard epoch==token,!Task.isCancelled else{return}
                    if before.cfi != here.cfi {preceding=EPUBPaperPage(before,image:try await snapshot())}
                }
                _=try await location("return await window.epubPaging.display(cfi)",arguments:["cfi":here.cfi])
                guard epoch==token,!Task.isCancelled else{return}
                previousPage=preceding;nextPage=following;publish(here)
                try await suspend(false)
                current?.uncover();model.paginationError=nil
                pager?.dataSource=nil;pager?.dataSource=self
                model.pagingReady = !dirty
            }catch{
                guard epoch==token else{return}
                if let anchor {_ = try? await location("return await window.epubPaging.display(cfi)",arguments:["cfi":anchor.cfi])}
                try? await suspend(false);current?.uncover()
                model.paginationError=L10n.text("Could not prepare page turns. Tap Retry.")
            }
            guard epoch==token else{return}
            preparing=false;model.turning=false;updateGestures()
            if dirty{schedule()}
        }
    }
    private func publish(_ location:EPUBPaperLocation){
        model.chapterTitle=location.title;model.chapterPage=location.page;model.chapterPages=location.total
        model.canGoPrevious=previousPage != nil;model.canGoNext=nextPage != nil
        model.savePosition(location.cfi,progress:location.progress)
    }
    func turn(forward:Bool,animated:Bool=true){
        guard model.pagingReady,!model.selecting,!preparing,!animating,let target=forward ? nextPage:previousPage,let pager else{return}
        animating=true;model.turning=true;updateGestures()
        pager.setViewControllers([target],direction:forward ? .forward:.reverse,animated:animated){[weak self] finished in
            guard let self else{return}
            if let visible=self.pager?.viewControllers?.first as? EPUBPaperPage,visible !== self.current{self.land(on:visible)}else{self.animating=false;self.model.turning=false;self.updateGestures()}
        }
    }
    private func land(on target:EPUBPaperPage){
        current=target;target.embed(web);target.cover(target.imageView.image)
        let token=epoch
        renderTask=Task{[weak self] in
            guard let self else{return}
            do{
                try await suspend(true)
                let here=try await location("return await window.epubPaging.display(cfi)",arguments:["cfi":target.location.cfi])
                guard epoch==token else{return}
                target.location=here;try await suspend(false);target.uncover();model.savePosition(here.cfi,progress:here.progress)
            }catch{if epoch==token{model.paginationError=L10n.text("Could not prepare page turns. Tap Retry.")}}
            guard epoch==token else{return}
            animating=false;model.turning=false;dirty=true;schedule()
        }
    }
    func pageViewController(_ pageViewController:UIPageViewController,viewControllerBefore viewController:UIViewController)->UIViewController?{model.pagingReady ? (viewController === current ? previousPage:(viewController === nextPage ? current:nil)):nil}
    func pageViewController(_ pageViewController:UIPageViewController,viewControllerAfter viewController:UIViewController)->UIViewController?{model.pagingReady ? (viewController === current ? nextPage:(viewController === previousPage ? current:nil)):nil}
    func pageViewController(_ pageViewController:UIPageViewController,willTransitionTo pendingViewControllers:[UIViewController]){animating=true;model.turning=true}
    func pageViewController(_ pageViewController:UIPageViewController,didFinishAnimating finished:Bool,previousViewControllers:[UIViewController],transitionCompleted completed:Bool){
        if completed,let target=pageViewController.viewControllers?.first as? EPUBPaperPage{land(on:target)}
        else{animating=false;model.turning=false;updateGestures();if dirty{schedule()}}
    }
    func close(){pager?.delegate=nil;pager?.dataSource=nil;epoch+=1;renderTask?.cancel();web.configuration.userContentController.removeScriptMessageHandler(forName:"epub");web.stopLoading()}
}

#if DEBUG
import SwiftUI

@MainActor
enum EPUBPageCurlDeviceCheck {
    static func run(client:LibraryClient,account:LibraryAccount) async {
        let files=FileManager.default,root=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("epub-curl-check")
        let suite="LibraryPad.paper-check."+UUID().uuidString
        let preferences=UserDefaults(suiteName:suite)!
        defer{preferences.removePersistentDomain(forName:suite)}
        var checks:[String:Bool]=[:],report:[String:Any]=[:]
        var presented:UIViewController?,reading:EPUBReadingModel?
        defer{presented?.dismiss(animated:false)}
        func save(_ phase:String){report["phase"]=phase;report["checks"]=checks;if let reading{report["mode"]=reading.mode.rawValue;report["turning"]=reading.turning;report["pagingReady"]=reading.pagingReady;report["errorMessage"]=reading.errorMessage as Any? ?? NSNull();report["paginationError"]=reading.paginationError as Any? ?? NSNull()};try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"))}
        func capture(_ name:String,updates:Bool=true){guard let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first,let window=scene.windows.first(where:{$0.isKeyWindow})else{return};let image=UIGraphicsImageRenderer(bounds:window.bounds).image{_ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:updates)};try? image.pngData()?.write(to:root.appendingPathComponent(name))}
        func wait(_ condition:()->Bool) async throws {
            for _ in 0..<300{if condition(){return};try await Task.sleep(for:.milliseconds(100))}
            throw EPUBHighlightError.invalidResponse
        }
        func controllers(_ controller:UIViewController)->[UIViewController]{[controller]+controller.children.flatMap(controllers)}
        do{
            try files.createDirectory(at:root,withIntermediateDirectories:true);save("downloading")
            guard let book=try await client.books(query:"Pride and Prejudice",limit:10).rows.first(where:{$0.id==171}),let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first,let parent=scene.windows.first(where:{$0.isKeyWindow})?.rootViewController else{throw EPUBHighlightError.invalidResponse}
            let downloaded=try await client.download(book:book,format:"EPUB"){_ in};defer{try? files.removeItem(at:downloaded)}
            let file=root.appendingPathComponent("book.epub");try? files.removeItem(at:file);try files.copyItem(at:downloaded,to:file)
            let digest=try PDFHandwritingModel.hashFile(file)
            let context=PDFAnnotationContext(book:book,server:account.server,username:account.username+"|paper-check|"+UUID().uuidString,client:nil)
            var model=EPUBReadingModel(file:file,context:context,preferences:preferences);reading=model
            var controller=UIHostingController(rootView:LibraryEPUBReader(file:file,context:context,model:model));controller.modalPresentationStyle = .fullScreen
            parent.present(controller,animated:false);presented=controller
            save("vertical-baseline");try await wait{model.ready}
            guard let initialHost=controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).first else{throw EPUBHighlightError.invalidResponse}
            var host=initialHost
            checks["paper.verticalStillScrolls"]=(try await host.web.evaluateJavaScript("!window.epubPaging && document.getElementById('size')!==null && epubRendition.settings.flow==='scrolled-doc'") as? Bool)==true
            capture("ipad-vertical-unchanged.png")
            model.mode = .horizontal;save("preparing-curl");try await wait{model.ready && model.pagingReady && !model.turning}
            guard let horizontalHost=controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).first(where:{$0.web.url==EPUBReaderAssets.paper}) else{throw EPUBHighlightError.invalidResponse}
            host=horizontalHost
            checks["paper.nativePageCurl"]=host.pager?.transitionStyle == .pageCurl
            checks["paper.firstPageHasNoPrevious"]=host.current?.location.atStart == true && host.previousPage == nil
            let old=host.current?.location.cfi
            _=try await host.web.evaluateJavaScript("void epubRendition.display(epubBook.spine.spineItems[4].href)")
            try await wait{model.pagingReady && !model.turning && host.current?.location.cfi != old}
            checks["paper.paginatedFlow"]=(try await host.web.evaluateJavaScript("epubRendition.settings.flow==='paginated' && document.getElementById('size')===null") as? Bool)==true
            checks["paper.liveSelectablePage"]=host.web.superview === host.current?.view && host.current?.imageView.isHidden == true
            checks["paper.adjacentPagePrepared"]=host.nextPage?.imageView.image != nil
            checks["paper.panEnabled"]=host.pager?.gestureRecognizers.contains(where:{$0 is UIPanGestureRecognizer && $0.isEnabled}) == true
            capture("ipad-horizontal-paper.png")
            let anchor=host.current!.location.cfi
            let flipStarted=Date.timeIntervalSinceReferenceDate
            save("animating-forward");host.turn(forward:true)
            try await Task.sleep(for:.milliseconds(60));capture("ipad-native-page-curl.png",updates:false)
            try await Task.sleep(for:.milliseconds(50));capture("ipad-native-page-curl-late.png",updates:false)
            try await wait{model.pagingReady && !model.turning && host.current?.location.cfi != anchor}
            report["forwardAndPreloadSeconds"]=Date.timeIntervalSinceReferenceDate-flipStarted
            checks["paper.nextPageChangesAnchor"]=host.current?.location.cfi != anchor
            save("animating-back");host.turn(forward:false)
            try await wait{model.pagingReady && !model.turning && host.current?.location.cfi == anchor}
            checks["paper.previousReturnsToAnchor"]=host.current?.location.cfi == anchor
            let oldPages=model.chapterPages
            model.paperFontSize=140;save("font-reflow")
            try await wait{model.pagingReady && !model.turning && model.chapterPages != oldPages}
            checks["paper.fontReflows"]=model.chapterPages>oldPages
            checks["paper.fontKeepsSection"]=host.current?.location.cfi.split(separator:"!").first == anchor.split(separator:"!").first
            let cfi=try await host.web.evaluateJavaScript("""
            (()=>{const content=epubRendition.getContents()[0],walker=content.document.createTreeWalker(content.document.body,NodeFilter.SHOW_TEXT);let node;while(node=walker.nextNode()){if(node.textContent.trim().length>60&&!node.parentElement.closest('script,style'))break;}if(!node)throw new Error('no text');const range=content.document.createRange();range.setStart(node,0);range.setEnd(node,40);content.window.getSelection().removeAllRanges();content.window.getSelection().addRange(range);const cfi=content.cfiFromRange(range);epubRendition.emit('selected',cfi,content);return cfi;})()
            """) as! String
            try await wait{model.selecting}
            checks["paper.selectionDisablesCurl"]=host.pager?.gestureRecognizers.allSatisfy{!$0.isEnabled} == true
            _=try await host.web.evaluateJavaScript("document.querySelector('[data-color=yellow]').click();true")
            try await wait{!model.selecting && model.pagingReady && !model.turning}
            checks["paper.highlightPersists"]=(try await host.web.evaluateJavaScript("epubHighlights.getState().items.length===1") as? Bool)==true
            report["highlightCFI"]=cfi
            capture("ipad-paper-highlight.png")
            save("compact-viewport")
            controller.dismiss(animated:false);presented=nil
            model=EPUBReadingModel(file:file,context:context,preferences:preferences);reading=model
            controller=UIHostingController(rootView:LibraryEPUBReader(file:file,context:context,model:model))
            controller.modalPresentationStyle = .formSheet;controller.preferredContentSize=CGSize(width:540,height:740)
            parent.present(controller,animated:false);presented=controller
            try await wait{model.ready && model.pagingReady && !model.turning}
            guard let compactHost=controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).first else{throw EPUBHighlightError.invalidResponse}
            host=compactHost
            checks["paper.compactViewportReflow"]=host.web.bounds.width<700 && host.current?.imageView.isHidden == true
            checks["paper.highlightSurvivesReopen"]=(try await host.web.evaluateJavaScript("epubHighlights.getState().items.length===1") as? Bool)==true
            capture("ipad-paper-compact.png")
            controller.dismiss(animated:false);presented=nil
            model=EPUBReadingModel(file:file,context:context,preferences:preferences);reading=model
            controller=UIHostingController(rootView:LibraryEPUBReader(file:file,context:context,model:model));controller.modalPresentationStyle = .fullScreen
            parent.present(controller,animated:false);presented=controller
            try await wait{model.ready && model.pagingReady && !model.turning}
            guard let wideHost=controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).first else{throw EPUBHighlightError.invalidResponse}
            host=wideHost
            checks["paper.wideViewportReflow"]=host.web.bounds.width>=800 && host.current?.imageView.isHidden == true
            save("immersive-controls");model.controlsVisible=false
            try await Task.sleep(for:.milliseconds(300));try await wait{model.pagingReady && !model.turning}
            checks["paper.immersiveKeepsPage"]=host.current?.location.cfi.split(separator:"!").first == anchor.split(separator:"!").first
            capture("ipad-paper-immersive.png")
            model.controlsVisible=true
            let restored=EPUBReadingModel(file:file,context:context,preferences:preferences)
            checks["paper.preferenceRestored"]=restored.mode == .horizontal && restored.paperFontSize==140
            model.mode = .vertical;save("restoring-vertical");try await wait{model.ready && controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).contains(where:{$0.pager==nil && $0.web.url==EPUBReaderAssets.index})}
            guard let verticalHost=controllers(controller).compactMap({$0 as? EPUBPageCurlHost}).first(where:{$0.pager==nil && $0.web.url==EPUBReaderAssets.index}) else{throw EPUBHighlightError.invalidResponse}
            host=verticalHost
            checks["paper.verticalRestored"]=(try await host.web.evaluateJavaScript("!window.epubPaging && document.getElementById('size')!==null && epubRendition.settings.flow==='scrolled-doc'") as? Bool)==true
            checks["paper.originalUnchanged"]=try PDFHandwritingModel.hashFile(file)==digest
            report["passed"]=checks.values.allSatisfy{$0};save("finished")
        }catch{report["failure"]=String(describing:error);report["passed"]=false;save("failed")}
    }
}
#endif
