#if DEBUG
import Foundation
import LibraryConnection
import SwiftUI
import PDFKit

private final class SlowOfflineProtocol:URLProtocol {
    private var work:DispatchWorkItem?
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        let work=DispatchWorkItem{[weak self] in guard let self else{return};self.client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet))}
        self.work=work;DispatchQueue.global().asyncAfter(deadline:.now()+5,execute:work)
    }
    override func stopLoading(){work?.cancel()}
}

@MainActor
enum OfflineIndexDeviceCheck {
    static func verifyCurrent(_ account:LibraryAccount) async {
        var report:[String:Any]=[:]
        do {
            let index=try LocalLibraryStore(file:LocalLibraryStore.location(server:account.server,username:account.username))
            for _ in 0..<60 {
                if let state=try await index.state() {report["books"]=state.count;report["categories"]=state.categories.categories.count;report["covers"]=try await index.coverCount();report["passed"]=state.count>0;break}
                try await Task.sleep(for:.seconds(1))
            }
        } catch {report["passed"]=false;report["error"]=error.localizedDescription}
        let file=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("live-index-check.json")
        try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:file)
    }
    static func run() async {
        let root=FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("offline-index-check")
        var checks:[String:Bool]=[:]
        let login=LoginModel()
        defer{LibraryUITestProtocol.indexNetwork(offline:false);login.disconnect()}
        do {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            login.address="https://library.example";login.username="offline-index-"+UUID().uuidString;login.password="fixture-password"
            await login.signIn()
            guard let account=login.account,let client=login.client else {throw LibraryReadError.invalidResponse}
            let file=LocalLibraryStore.location(server:account.server,username:account.username)
            let index=try LocalLibraryStore(file:file)
            let model=LibraryModel(client:client,account:account,offline:OfflineLibraryModel(),onExpired:{},index:index)
            await model.load();await model.waitForCoversForCheck()
            checks["snapshot.allMetadataDownloaded"]=(try await index.state())?.count==3
            guard let book=model.books.first else {throw LibraryReadError.invalidResponse}
            checks["covers.persistedBeforeOffline"]=await model.cover(id:book.id) != nil
            LibraryUITestProtocol.indexNetwork(offline:true)
            model.selectCategory(.scores);await model.load()
            checks["offline.categoryAndOrdinaryShelf"]=model.books.first?.id==2 && model.shelves.first?.title=="Cached score shelf"
            if let shelf=model.shelves.first {model.selectShelf(shelf);await model.load();checks["offline.shelfMembership"]=model.books.count==1 && model.books.first?.id==2}
            model.selectCategory(.books);await model.load()
            if let smart=model.smartLists.first {
                model.selectShelf(smart);await model.load();checks["offline.smartListMembership"]=model.books.first?.id==1
            }
            model.search="ORBIT";await model.load();checks["offline.localSearch"]=model.books.count==1
            let detail=try await model.detail(for:book)
            checks["offline.completeDetail"]=detail.description.contains("Cached metadata") && detail.formats.count==2
            let reopened=try LocalLibraryStore(file:file)
            let again=LibraryModel(client:client,account:account,offline:OfflineLibraryModel(),onExpired:{},index:reopened)
            await again.load()
            checks["offline.reopenedDatabase"]=again.books.count==1 && again.books.first?.uuid==book.uuid
            await again.loadFavorite(book);await again.toggleFavorite(book)
            checks["offline.favoriteQueued"]=(try await reopened.mutations(favorites:true)).count==1
            await again.recordAccess(book)
            checks["offline.accessQueued"]=(try await reopened.mutations(favorites:false)).count==1
            let restartedLogin=LoginModel();await restartedLogin.restoreAndSignIn()
            checks["offline.savedLoginOpensCatalog"]=restartedLogin.account?.username==account.username && restartedLogin.client != nil
            LibraryUITestProtocol.indexNetwork(offline:false)
            await again.synchronizeMetadata(force:true)
            checks["reconnect.favoriteAcknowledged"]=(try await reopened.mutations(favorites:true)).isEmpty
            checks["reconnect.accessAcknowledged"]=(try await reopened.mutations(favorites:false)).isEmpty
            checks["reconnect.metadataRetained"]=(try await reopened.state())?.count==3
            let pdf=try await client.download(book:book,format:"PDF"){_ in}
            let epub=try await client.download(book:book,format:"EPUB"){_ in}
            defer{try? FileManager.default.removeItem(at:pdf);try? FileManager.default.removeItem(at:epub)}
            let slow=try LibraryClient(address:"https://slow-index.example",testProtocol:SlowOfflineProtocol.self)
            let context=PDFAnnotationContext(book:book,server:URL(string:"https://slow-index.example")!,username:UUID().uuidString,client:slow)
            let reading=PDFReadingController();var started=CFAbsoluteTimeGetCurrent()
            await reading.prepare(file:pdf,context:context,pageCount:PDFDocument(url:pdf)!.pageCount)
            checks["offline.pdfDoesNotWaitForServer"]=reading.prepared && CFAbsoluteTimeGetCurrent()-started<0.5
            let preferences=UserDefaults(suiteName:"offline-reader-"+UUID().uuidString)!
            let epubModel=EPUBReadingModel(file:epub,context:context,preferences:preferences)
            started=CFAbsoluteTimeGetCurrent();try await epubModel.prepare()
            checks["offline.epubMetadataDoesNotWaitForServer"]=CFAbsoluteTimeGetCurrent()-started<0.5
            if let scene=UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene}).first,
               let parent=scene.windows.first(where:{$0.isKeyWindow})?.rootViewController {
                let host=UIHostingController(rootView:LibraryEPUBReader(file:epub,context:context,model:epubModel));host.modalPresentationStyle = .fullScreen
                started=CFAbsoluteTimeGetCurrent();parent.present(host,animated:false)
                for _ in 0..<60 {if epubModel.ready{break};try await Task.sleep(for:.milliseconds(50))}
                checks["offline.epubEngineDoesNotWaitForServer"]=epubModel.ready && CFAbsoluteTimeGetCurrent()-started<3
                host.dismiss(animated:false)
            }
        } catch {checks["unexpectedFailure"]=false;try? Data(error.localizedDescription.utf8).write(to:root.appendingPathComponent("error.txt"))}
        let report:[String:Any]=["checks":checks,"passed":!checks.isEmpty && checks.values.allSatisfy{$0}]
        try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("result.json"))
    }
}
#endif
