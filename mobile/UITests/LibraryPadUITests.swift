import XCTest
import UIKit

/// 在真实 iPad 模拟器进程中验证登录入口，不依赖 NAS 账号或生产服务。
final class LibraryPadUITests: XCTestCase {
    /// 每个场景独立启动应用；失败立即结束，避免后续操作掩盖首次错误。
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// 真正终止并重启 App，验证钥匙串恢复；主动断开后不再自动登录。
    func testRememberLoginAcrossRelaunchAndForgetOnDisconnect() {
        let app = signInToFixture(arguments: ["--ui-remember-login", "--ui-reset-saved-login"])
        app.terminate()
        app.launchArguments = ["--ui-library-fixture", "--ui-remember-login"] + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.scrollViews["bookList"].waitForExistence(timeout: 20))
        app.terminate()
        app.launchArguments = ["--ui-library-fixture", "--ui-remember-login", "--ui-offline-only"] + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["reconnectSavedLogin"].waitForExistence(timeout: 20))
        app.terminate()
        app.launchArguments = ["--ui-library-fixture", "--ui-remember-login"] + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.scrollViews["bookList"].waitForExistence(timeout: 20))
        app.buttons["Account"].tap()
        app.buttons["disconnectLibrary"].tap()
        XCTAssertTrue(app.buttons["signInButton"].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["signInButton"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["signInButton"].isEnabled)
        XCTAssertFalse(app.buttons["reconnectSavedLogin"].exists)
    }

    /// 侧栏展示两类服务端列表；进入智能列表并打开真实详情流程。
    func testBrowseSmartListAndShelf() {
        let app = signInToFixture()
        XCUIDevice.shared.orientation = .landscapeLeft
        let smart = app.buttons["shelf-magicshelf-2"]
        if !smart.waitForExistence(timeout: 10) { app.buttons["Toggle Sidebar"].tap() }
        XCTAssertTrue(smart.waitForExistence(timeout: 10))
        smart.tap()
        XCTAssertTrue(app.staticTexts["1 book"].waitForExistence(timeout: 10))
        openFirstBook(app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let shelf = app.buttons["shelf-shelf-1"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        shelf.tap()
        XCTAssertTrue(app.staticTexts["1 book"].waitForExistence(timeout: 10))
    }

    /// 空表单不可提交，完整填写后才允许登录。
    func testSignInRequiresAllFields() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let button = app.buttons["signInButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertFalse(button.isEnabled)
        app.textFields["serverAddress"].tap()
        app.textFields["serverAddress"].typeText("https://library.example")
        app.textFields["username"].tap()
        app.textFields["username"].typeText("reader")
        XCTAssertFalse(button.isEnabled)
        app.secureTextFields["password"].tap()
        app.secureTextFields["password"].typeText("fixture-password")
        XCTAssertTrue(button.isEnabled)
    }

    /// 不安全的 HTTP 地址必须在联网前显示错误，并清空密码输入。
    func testHTTPAddressShowsErrorAndClearsPassword() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let server = app.textFields["serverAddress"]
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        server.typeText("http://library.example")
        app.textFields["username"].tap()
        app.textFields["username"].typeText("reader")
        let password = app.secureTextFields["password"]
        password.tap()
        // Go 提交与页面按钮共用同一路径，避免测试依赖软键盘遮挡后的按钮坐标。
        password.typeText("fixture-password\n")
        XCTAssertTrue(app.descendants(matching: .any)["loginError"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["signInButton"].isEnabled)
        XCTAssertEqual(password.value as? String, "Password")
    }

    /// 横竖屏均保留可交互的地址输入，并将截图保存在 xcresult 中。
    func testLoginFormInPortraitAndLandscape() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            waitForOrientation(orientation, app: app)
            let server = app.textFields["serverAddress"]
            XCTAssertTrue(server.waitForExistence(timeout: 10))
            XCTAssertTrue(server.isHittable)
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = orientation == .portrait ? "iPad Portrait" : "iPad Landscape"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    /// 用户故事：登录后按作者找书，打开详情，看到格式、大小和简介；横屏仍可阅读。
    func testBrowseSearchAndOpenBookFormats() {
        let app = signInToFixture()
        let grid = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        grid.name = "iPad Cover Grid Portrait"
        grid.lifetime = .keepAlways
        add(grid)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("Ada\n")
        XCTAssertTrue(app.staticTexts["2 books"].waitForExistence(timeout: 10))
        let book = app.descendants(matching: .any)["book-1"].firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 10))
        book.tap()
        XCTAssertTrue(app.staticTexts["detailTitle"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["EPUB"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["PDF"].exists)
        XCTAssertTrue(app.staticTexts["A journey through the stars."].exists)
        let portrait = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        portrait.name = "iPad Library Portrait"
        portrait.lifetime = .keepAlways
        add(portrait)
        waitForOrientation(.landscapeLeft, app: app)
        XCTAssertTrue(app.staticTexts["detailTitle"].isHittable)
        let epubSize = app.staticTexts["formatSize-EPUB"]
        let pdfSize = app.staticTexts["formatSize-PDF"]
        let detail = app.scrollViews["bookDetail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        // 横屏可用高度较小，按用户操作滚动到格式区，而不是要求整份详情同时出现在屏幕内。
        for _ in 0..<3 {
            if epubSize.exists && pdfSize.exists && epubSize.isHittable && pdfSize.isHittable { break }
            detail.swipeUp()
        }
        XCTAssertTrue(epubSize.waitForExistence(timeout: 5))
        XCTAssertTrue(pdfSize.waitForExistence(timeout: 5))
        XCTAssertTrue(epubSize.isHittable)
        XCTAssertTrue(pdfSize.isHittable)
        XCTAssertEqual(epubSize.label, "2 KB")
        XCTAssertEqual(pdfSize.label, "4 KB")
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "iPad Library Details"
        image.lifetime = .keepAlways
        add(image)
    }

    /// 等待真实窗口几何切换完成，避免仅设置方向就截取旋转中的过渡画面。
    /// - Parameters:
    ///   - orientation: 期望的横屏或竖屏方向。
    ///   - app: 当前测试应用。
    private func waitForOrientation(_ orientation: UIDeviceOrientation, app: XCUIApplication) {
        XCUIDevice.shared.orientation = orientation
        let geometry = NSPredicate { _, _ in
            let frame = app.windows.firstMatch.frame
            return orientation.isLandscape ? frame.width > frame.height : frame.height > frame.width
        }
        let expectation = XCTNSPredicateExpectation(predicate: geometry, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed)
    }

    /// 分页能显示下一页，无匹配搜索显示明确的空结果。
    func testPaginationAndNoMatchingBooks() {
        let app = signInToFixture()
        let more = app.buttons["loadMoreBooks"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        XCTAssertTrue(app.descendants(matching: .any)["book-3"].firstMatch.waitForExistence(timeout: 10))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("missing\n")
        XCTAssertTrue(app.staticTexts["No matching books"].waitForExistence(timeout: 10))
    }

    /// 空书库依然可以登录，并显示空库状态。
    func testEmptyLibraryAfterSignIn() {
        let app = signInToFixture(empty: true)
        XCTAssertTrue(app.staticTexts["Your library is empty"].waitForExistence(timeout: 10))
    }

    /// Cookie 失效后应返回登录表单并解释原因，不能停留在失效的书库页面。
    func testExpiredSessionReturnsToSignIn() {
        let app = signInToFixture()
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("expire\n")
        XCTAssertTrue(app.textFields["serverAddress"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["loginError"].firstMatch.exists)
        XCTAssertFalse(app.buttons["signInButton"].isEnabled)
    }

    /// 网格在横屏可以翻页、进入详情并返回；缺封面时仍保留可点击的书籍入口。
    func testCoverGridNavigationInLandscapeWithMissingCovers() {
        let app = signInToFixture(arguments: ["--ui-missing-covers"])
        waitForOrientation(.landscapeLeft, app: app)
        let grid = app.scrollViews["bookList"]
        let first = app.buttons["book-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.isHittable)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "iPad Cover Grid Landscape Missing Covers"
        image.lifetime = .keepAlways
        add(image)
        first.tap()
        XCTAssertTrue(app.staticTexts["detailTitle"].waitForExistence(timeout: 10))
        app.navigationBars.buttons["Books"].tap()
        XCTAssertTrue(grid.waitForExistence(timeout: 10))
        XCTAssertTrue(first.isHittable)
    }

    /// 辅助功能大字号下仍能从封面打开详情并滚动查看格式大小。
    func testLibraryWithAccessibilityTextSize() {
        let app = signInToFixture(arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let first = app.buttons["book-1"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        if !first.isHittable { app.scrollViews["bookList"].swipeUp() }
        first.tap()
        let detail = app.scrollViews["bookDetail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        // 辅助字号默认收起侧栏，避免导航栏占用主要阅读空间。
        XCTAssertGreaterThan(detail.frame.width, app.windows.firstMatch.frame.width * 0.8)
        let size = app.staticTexts["formatSize-PDF"]
        for _ in 0..<8 {
            if size.exists && size.isHittable && detail.frame.contains(size.frame) { break }
            detail.swipeUp()
        }
        XCTAssertTrue(size.isHittable)
        XCTAssertTrue(detail.frame.contains(size.frame))
        XCTAssertEqual(size.label, "4 KB")
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "iPad Accessibility Text Details"
        image.lifetime = .keepAlways
        add(image)
    }

    /// 真正滑动 PDF 页面并旋转屏幕，验证页码和当前页面均保持。
    func testPDFSwipePagingAndRotation() {
        let app = signInToFixture(arguments: ["--ui-multipage-pdf"])
        openFirstBook(app)
        let detail = app.scrollViews["bookDetail"]
        XCTAssertTrue(app.staticTexts["formatSize-PDF"].waitForExistence(timeout: 10))
        let remove = app.buttons["removeDownload-PDF"]
        if remove.exists { reveal(remove, in: detail); remove.tap() }
        let read = app.buttons["read-PDF"]
        XCTAssertTrue(read.waitForExistence(timeout: 15))
        reveal(read, in: detail)
        read.tap()
        let page = app.buttons["pdfCurrentPage"]
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        func expectPage(_ value: String) {
            let predicate = NSPredicate(format: "value == %@", value.replacingOccurrences(of: " / ", with: " of "))
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: page)], timeout: 10), .completed)
        }
        app.buttons["pdfReadingSettings"].tap()
        if !app.buttons["Swipe pages"].exists { app.buttons["Reading direction"].tap() }
        app.buttons["Swipe pages"].tap()
        app.buttons["pdfReadingSettings"].tap()
        if !app.buttons["Fit page"].exists { app.buttons["Page sizing"].tap() }
        app.buttons["Fit page"].tap()
        // Progress intentionally survives reopening; use the page-jump control to start this test.
        page.tap()
        let entry = app.textFields["pdfPageEntry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        if let value = entry.value as? String { entry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count)) }
        entry.typeText("1")
        app.buttons["Go"].tap()
        expectPage("1 / 3")
        let canvas = app.descendants(matching: .any)["offlinePDFReader"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
        canvas.swipeLeft()
        expectPage("2 / 3")
        waitForOrientation(.landscapeLeft, app: app)
        expectPage("2 / 3")
        canvas.swipeLeft()
        expectPage("3 / 3")
        canvas.swipeRight()
        expectPage("2 / 3")
        let landscape = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        landscape.name = "PDF page 2 landscape"; landscape.lifetime = .keepAlways; add(landscape)
        waitForOrientation(.portrait, app: app)
        expectPage("2 / 3")
        let portrait = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        portrait.name = "PDF page 2 portrait"; portrait.lifetime = .keepAlways; add(portrait)
        app.buttons["closePDFReader"].tap()
        XCTAssertTrue(app.staticTexts["detailTitle"].waitForExistence(timeout: 10))
        reveal(remove, in: detail)
        remove.tap()
    }

    /// 准备后重启并阻断网络，无需登录即可在离线书库找到和打开 PDF；移除只影响本机。
    func testDownloadPersistsAfterRelaunchAndCanBeRemoved() {
        var app = signInToFixture()
        openFirstBook(app)
        let download = app.buttons["download-PDF"]
        reveal(download, in: app.scrollViews["bookDetail"])
        download.tap()
        XCTAssertTrue(app.descendants(matching: .any)["downloaded-PDF"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["shareDownload-PDF"].exists)
        app.terminate()
        app = openOfflineLibrary()
        XCTAssertTrue(app.staticTexts["Orbit Atlas"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["chooseOfflineCloudFolder"].exists)
        XCTAssertTrue(app.buttons["openOffline-PDF"].exists)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "iPad Offline Library Without Server Login"
        image.lifetime = .keepAlways
        add(image)
        app.buttons["openOffline-PDF"].tap()
        XCTAssertTrue(app.navigationBars["Orbit Atlas"].waitForExistence(timeout: 10))
        let pages = app.buttons["pdfCurrentPage"]
        XCTAssertTrue(pages.waitForExistence(timeout: 10))
        XCTAssertEqual(pages.value as? String, "1 of 1")
        XCTAssertTrue(pages.isHittable)
        let preview = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        preview.name = "iPad Offline PDF Preview"
        preview.lifetime = .keepAlways
        add(preview)
        app.terminate()
        app = openOfflineLibrary()
        XCTAssertTrue(app.staticTexts["Orbit Atlas"].waitForExistence(timeout: 10))
        app.buttons["removeOffline-PDF"].tap()
        XCTAssertTrue(app.staticTexts["No books prepared for offline access yet."].waitForExistence(timeout: 10))
    }

    /// 无下载权限时显示明确错误与重试入口，不显示已下载或文件分享。
    func testDownloadPermissionErrorCanBeRetried() {
        let app = signInToFixture(arguments: ["--ui-download-forbidden"])
        openFirstBook(app)
        let download = app.buttons["download-PDF"]
        reveal(download, in: app.scrollViews["bookDetail"])
        download.tap()
        XCTAssertTrue(app.staticTexts["downloadError-PDF"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["downloadError-PDF"].label, "Your account cannot access this resource.")
        XCTAssertTrue(app.buttons["download-PDF"].isEnabled)
        XCTAssertFalse(app.buttons["shareDownload-PDF"].exists)
        app.buttons["download-PDF"].tap()
        XCTAssertTrue(app.staticTexts["downloadError-PDF"].waitForExistence(timeout: 10))
    }

    /// 打开第一本虚构书籍，保留真实导航点击路径。
    /// - Parameter app: 已登录测试应用。
    private func openFirstBook(_ app: XCUIApplication) {
        let book = app.buttons["book-1"]
        XCTAssertTrue(book.waitForExistence(timeout: 10))
        book.tap()
        XCTAssertTrue(app.staticTexts["detailTitle"].waitForExistence(timeout: 10))
    }

    /// 启动禁止联网的场景，直接从未登录页面进入离线书库。
    /// - Returns: 已打开离线书库的应用，不提交服务器凭据。
    private func openOfflineLibrary() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments = ["--ui-library-fixture", "--ui-offline-only"] + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let offline = app.buttons["openOfflineLibrary"]
        XCTAssertTrue(offline.waitForExistence(timeout: 10))
        offline.tap()
        XCTAssertTrue(app.navigationBars["Offline library"].waitForExistence(timeout: 10))
        return app
    }

    /// 将目标操作滚动到详情可交互区域，避免依赖固定屏幕高度。
    /// - Parameters:
    ///   - element: 需要操作的按钮。
    ///   - scroll: 包含按钮的详情滚动区域。
    private func reveal(_ element: XCUIElement, in scroll: XCUIElement) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { break }
            scroll.swipeUp()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        XCTAssertTrue(element.isHittable)
    }

    /// 使用 Debug HTTP 桩完成真实 UI 登录动作，不使用生产账号。
    /// - Parameters:
    ///   - empty: 是否模拟空书库。
    ///   - arguments: 附加的确定性界面场景参数，不携带生产凭据。
    /// - Returns: 已完成登录并进入书库的应用对象。
    private func signInToFixture(empty: Bool = false, arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments = ["--ui-library-fixture"] + (empty ? ["--ui-empty-library"] : []) + arguments + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let server = app.textFields["serverAddress"]
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        // 按真实 Next 焦点顺序填写，避免键盘重排时点击上一帧的输入框坐标。
        server.typeText("https://library.example\n")
        app.textFields["username"].typeText("reader\n")
        app.secureTextFields["password"].typeText("fixture-password")
        let submit = app.buttons["signInButton"]
        XCTAssertTrue(submit.isEnabled)
        if submit.isHittable { submit.tap() }
        else {
            // 大字号时按钮可能被软键盘遮住，使用用户可见的 Go 提交同一登录表单。
            app.secureTextFields["password"].typeText("\n")
        }
        // 网格由原生 ScrollView 承载，等待明确类型而非在冷启动时遍历整棵可访问树。
        XCTAssertTrue(app.scrollViews["bookList"].waitForExistence(timeout: 30))
        return app
    }
}

/// Real iPhone-sized UI flows use independent synthetic books and an isolated test account.
final class PhoneUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure=false;XCUIDevice.shared.orientation = .portrait }
    private func capture(_ name:String) {
        let attachment=XCTAttachment(screenshot:XCUIScreen.main.screenshot());attachment.name=name;attachment.lifetime = .keepAlways;add(attachment)
    }
    private func reveal(_ element:XCUIElement, scroll:XCUIElement, up:Bool=true) {
        for _ in 0..<10 { if element.exists && element.isHittable { break };if up { scroll.swipeUp() } else { scroll.swipeDown() } }
        XCTAssertTrue(element.waitForExistence(timeout:10));XCTAssertTrue(element.isHittable)
    }
    private func login(large:Bool=false) -> XCUIApplication {
        let app=XCUIApplication()
        app.launchArguments=["--ui-library-fixture","--ui-phone-fixture","--ui-multipage-pdf","-AppleLanguages","(en)","-AppleLocale","en_US"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        let server=app.textFields["serverAddress"]
        XCTAssertTrue(server.waitForExistence(timeout:20))
        reveal(server,scroll:app.scrollViews["loginForm"])
        server.tap();server.typeText("https://library.example\n")
        app.textFields["username"].typeText("phone-"+String(UUID().uuidString.prefix(8))+"\n")
        app.secureTextFields["password"].typeText("fixture-password\n")
        XCTAssertTrue(app.scrollViews["bookList"].waitForExistence(timeout:25))
        return app
    }
    private func openBook(_ app:XCUIApplication) {
        let book=app.descendants(matching:.any)["book-1"].firstMatch
        reveal(book,scroll:app.scrollViews["bookList"])
        book.tap();XCTAssertTrue(app.staticTexts["detailTitle"].waitForExistence(timeout:15))
    }
    private func openBrowse(_ app:XCUIApplication) { app.buttons["openLibraryNavigation"].tap();XCTAssertTrue(app.navigationBars["Browse"].waitForExistence(timeout:10)) }
    func testPhoneShelvesFavoritesAndOfflineEntry() {
        let app=login();XCTAssertLessThan(app.windows.firstMatch.frame.width,600);capture("iPhone-book-grid")
        openBrowse(app);capture("iPhone-browse-sheet")
        app.buttons["shelf-magicshelf-2"].tap()
        XCTAssertTrue(app.staticTexts["1 book"].waitForExistence(timeout:10))
        openBook(app)
        XCTAssertTrue(app.buttons["continueReading"].isHittable)
        let favorite=app.buttons["toggleFavorite"];XCTAssertTrue(favorite.waitForExistence(timeout:10));favorite.tap()
        XCTAssertTrue(app.buttons["Remove favorite"].waitForExistence(timeout:10))
        capture("iPhone-book-detail-continue")
        openBrowse(app);app.buttons["openFavorites"].tap()
        XCTAssertTrue(app.descendants(matching:.any)["book-1"].firstMatch.waitForExistence(timeout:10))
        openBrowse(app);app.buttons["openOfflineLibrary"].tap()
        XCTAssertTrue(app.navigationBars["Offline library"].waitForExistence(timeout:10));capture("iPhone-offline-library")
    }
    func testPhonePDFResumeRotationAndFingerDrawing() {
        let app=login();openBook(app);app.buttons["continueReading"].tap()
        let page=app.buttons["pdfCurrentPage"];XCTAssertTrue(page.waitForExistence(timeout:25))
        app.buttons["pdfReadingSettings"].tap();app.buttons["Go to page"].tap()
        let entry=app.textFields["pdfPageEntry"];XCTAssertTrue(entry.waitForExistence(timeout:10));entry.tap();entry.typeText("2")
        app.buttons["Go"].tap()
        let page2=NSPredicate(format:"value == %@","2 of 3")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:page2,object:page)],timeout:10),.completed)
        capture("iPhone-PDF-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in app.windows.firstMatch.frame.width>app.windows.firstMatch.frame.height },object:nil)],timeout:10),.completed)
        XCTAssertTrue(page.isHittable)
        app.buttons["toggleHandwriting"].tap()
        XCTAssertTrue(app.buttons["Clear page"].waitForExistence(timeout:10));XCTAssertTrue(app.buttons["Clear page"].isHittable)
        let canvas=app.descendants(matching:.any)["handwritingCanvas-1"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout:10))
        let visible=canvas.frame.intersection(app.descendants(matching:.any)["offlinePDFReader"].firstMatch.frame)
        XCTAssertGreaterThan(visible.width,40);XCTAssertGreaterThan(visible.height,40)
        let origin=app.windows.firstMatch.coordinate(withNormalizedOffset:.zero)
        let start=origin.withOffset(CGVector(dx:visible.minX+visible.width*0.25,dy:visible.minY+visible.height*0.35))
        let end=origin.withOffset(CGVector(dx:visible.minX+visible.width*0.65,dy:visible.minY+visible.height*0.55))
        start.press(forDuration:0.05,thenDragTo:end)
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"value != %@ AND value != nil","0 strokes"),object:canvas)],timeout:10),.completed)
        capture("iPhone-PDF-finger-annotation-landscape")
        app.buttons["closePDFReader"].tap()
        XCTAssertTrue(app.scrollViews["bookDetail"].waitForExistence(timeout:10))
        XCUIDevice.shared.orientation = .portrait
        reveal(app.buttons["continueReading"],scroll:app.scrollViews["bookDetail"],up:false)
        app.buttons["continueReading"].tap();XCTAssertTrue(page.waitForExistence(timeout:15))
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:page2,object:page)],timeout:10),.completed)
        capture("iPhone-PDF-resumed")
    }
    func testPhoneEPUBVerticalAndNativePageCurl() {
        let app=login();openBook(app)
        let read=app.buttons["read-EPUB"];reveal(read,scroll:app.scrollViews["bookDetail"]);read.tap()
        XCTAssertTrue(app.webViews["epubReader"].waitForExistence(timeout:25))
        XCTAssertTrue(app.webViews.staticTexts["Orbit Atlas"].firstMatch.waitForExistence(timeout:25));capture("iPhone-EPUB-vertical")
        app.buttons["epubReadingMode"].tap();app.buttons["Horizontal page turn"].tap()
        let next=app.buttons["Next page"]
        XCTAssertTrue(next.waitForExistence(timeout:20))
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate(format:"enabled == true"),object:next)],timeout:25),.completed)
        let counter=app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH 'Page ' AND label CONTAINS ' of '")).firstMatch
        let before=counter.label;next.tap()
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in counter.exists && counter.label != before },object:nil)],timeout:20),.completed)
        capture("iPhone-EPUB-page-curl")
        app.navigationBars.buttons["Done"].tap()
        XCTAssertTrue(app.scrollViews["bookDetail"].waitForExistence(timeout:15))
        XCTAssertTrue(app.buttons["shareDownload-EPUB"].exists)
        XCTAssertTrue(app.buttons["continueReading"].label.contains("EPUB"))
    }
    func testPhoneAccessibilityTextKeepsReadingActionInsideScreen() {
        let app=login(large:true);openBook(app)
        let button=app.buttons["continueReading"],scroll=app.scrollViews["bookDetail"]
        reveal(button,scroll:scroll)
        let frame=app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(button.frame.minX,frame.minX);XCTAssertLessThanOrEqual(button.frame.maxX,frame.maxX)
        capture("iPhone-accessibility-continue-reading")
    }
}
