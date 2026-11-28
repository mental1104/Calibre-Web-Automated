import XCTest
import UIKit

/// 在真实 iPad 模拟器进程中验证登录入口，不依赖 NAS 账号或生产服务。
final class LibraryPadUITests: XCTestCase {
    /// 每个场景独立启动应用；失败立即结束，避免后续操作掩盖首次错误。
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// 空表单不可提交，完整填写后才允许登录。
    func testSignInRequiresAllFields() {
        let app = XCUIApplication()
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

    /// 使用 Debug HTTP 桩完成真实 UI 登录动作，不使用生产账号。
    /// - Parameter empty: 是否模拟空书库。
    /// - Returns: 已完成登录并进入书库的应用对象。
    private func signInToFixture(empty: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-library-fixture"] + (empty ? ["--ui-empty-library"] : [])
        app.launch()
        let server = app.textFields["serverAddress"]
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        server.typeText("https://library.example")
        app.textFields["username"].tap()
        app.textFields["username"].typeText("reader")
        app.secureTextFields["password"].tap()
        app.secureTextFields["password"].typeText("fixture-password")
        let submit = app.buttons["signInButton"]
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        // 使用实际 CollectionView 类型，避免冷启动时全树 Any 查询命中尚未刷新的快照。
        XCTAssertTrue(app.collectionViews["bookList"].waitForExistence(timeout: 30))
        return app
    }
}
