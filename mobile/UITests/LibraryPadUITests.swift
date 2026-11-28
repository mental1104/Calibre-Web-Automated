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
            XCUIDevice.shared.orientation = orientation
            let server = app.textFields["serverAddress"]
            XCTAssertTrue(server.waitForExistence(timeout: 10))
            XCTAssertTrue(server.isHittable)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = orientation == .portrait ? "iPad Portrait" : "iPad Landscape"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }
}
