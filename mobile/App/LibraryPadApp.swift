import SwiftUI

/// iPhone 与 iPad 通用入口，功能、会话和同步模型共享。
@main
struct LibraryPadApp: App {
    /// 返回应用主窗口，并接入原生登录界面。
    var body: some Scene {
        WindowGroup { LoginView() }
    }
}
