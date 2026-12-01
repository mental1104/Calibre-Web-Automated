#if DEBUG
import SwiftUI
import PDFKit
import LibraryConnection

/// Process-language overrides are used by QA only; normal launch has no language override.
@MainActor
enum LocalizationDeviceCheck {
    static func run() async {
        let files = FileManager.default
        let language = L10n.bundle.preferredLocalizations.first ?? "en"
        let root = files.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("localization-check/\(language)")
        let suite = "LibraryPad.localization-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        var checks:[String:Bool] = [:]
        var presented:UIViewController?
        defer { presented?.dismiss(animated:false) }
        func settle() async { try? await Task.sleep(nanoseconds:1_000_000_000) }
        func capture(_ name:String) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where:{ $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds:window.bounds).image { _ in window.drawHierarchy(in:window.bounds,afterScreenUpdates:true) }
            try? image.pngData()?.write(to:root.appendingPathComponent(name),options:.atomic)
        }
        do {
            try files.createDirectory(at:root,withIntermediateDirectories:true)
            await settle(); capture("ipad-login.png")
            checks["localization.mainDeclaresLanguages"] = Set(["en","zh-Hans","zh-Hant"]).isSubset(of:Set(Bundle.main.localizations))
            checks["localization.systemBundleSelection"] = language == Bundle.main.preferredLocalizations.first
            let signIn = L10n.text("Sign in")
            checks["localization.loginText"] = language == "zh-Hans" ? signIn == "登录" : language == "zh-Hant" ? signIn == "登錄" : signIn == "Sign in"
            checks["localization.counts"] = L10n.books(1) == L10n.format("%lld book",Int64(1)) && L10n.books(2) == L10n.format("%lld books",Int64(2))
            checks["localization.errors"] = LoginError.invalidServer.errorDescription == L10n.text("Enter an HTTPS server address without a query, fragment or embedded credentials.") && PDFAnnotationError.invalidResponse.errorDescription == L10n.text("The annotation service returned an invalid response. Your changes are kept locally.")
            let file = files.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("real-annotation-experience/book.pdf")
            guard let document = PDFDocument(url:file), let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let parent = scene.windows.first(where:{$0.isKeyWindow})?.rootViewController else { throw PDFAnnotationError.invalidResponse }
            let context = PDFAnnotationContext(book:LibraryBook(id:138,uuid:"localization-check",title:"The C Programming Language, Second Edition",authors:"",series:nil,series_index:nil),server:URL(string:"https://localization-check.example")!,username:UUID().uuidString,client:nil)
            let reading = PDFReadingController(store:PDFReadingStateStore(defaults:defaults))
            await reading.prepare(file:file,context:context,pageCount:document.pageCount)
            let handwriting = PDFHandwritingModel(document:document,file:file,context:context)
            await handwriting.start()
            checks["localization.handwritingStatus"] = handwriting.status == L10n.text("Saved on this iPad. Tap Sync to update Web.")
            let reader = UIHostingController(rootView:LibraryPDFReader(file:file,title:context.book.title,annotationContext:context,annotationModel:handwriting,readingController:reading))
            reader.modalPresentationStyle = .fullScreen; reader.overrideUserInterfaceStyle = .dark
            parent.present(reader,animated:false); presented = reader; await settle()
            reading.navigate(to:.init(page:25,x:0.5,y:0.35)); await settle(); capture("ipad-reader.png")
            let navigation = PDFNavigationModel(document:document,file:file,store:PDFBookmarkStore(defaults:defaults))
            navigation.prepare(reading); navigation.toggleBookmark()
            let bookmark = navigation.bookmarks.first!
            checks["localization.automaticBookmarkTitle"] = bookmark.displayTitle == L10n.format("Page %lld",Int64(26)) && bookmark.automaticTitle == true
            navigation.rename(bookmark,to:"My own bookmark")
            checks["localization.customBookmarkPreserved"] = navigation.bookmarks.first?.displayTitle == "My own bookmark"
            checks["localization.documentTitlePreserved"] = context.book.title == "The C Programming Language, Second Edition"
            navigation.query = "printf"; navigation.tab = .search
            let panel = UIHostingController(rootView:PDFNavigationPanel(model:navigation,reading:reading,choose:{}))
            panel.modalPresentationStyle = .pageSheet; panel.overrideUserInterfaceStyle = .dark
            reader.present(panel,animated:false); await settle()
            for _ in 0..<150 { if !navigation.searching && !navigation.hits.isEmpty { break }; try? await Task.sleep(nanoseconds:100_000_000) }
            capture("ipad-search.png")
            checks["localization.dynamicSearchResults"] = navigation.hits.count == 199
            navigation.cancelSearch(); panel.dismiss(animated:false)
            let report:[String:Any] = ["language":language,"mainLanguages":Bundle.main.localizations,"preferredLanguages":Locale.preferredLanguages,"checks":checks,"sampleTexts":["signIn":signIn,"matches":L10n.matches(199),"page":L10n.format("Page %lld",Int64(26)),"bookmark":bookmark.displayTitle,"appName":Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] as? String ?? ""],"physicalGesturesExercised":false]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("report.json"),options:.atomic)
        } catch { try? Data(error.localizedDescription.utf8).write(to:root.appendingPathComponent("error.txt")) }
    }
}
#endif
