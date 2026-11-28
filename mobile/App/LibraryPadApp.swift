import SwiftUI

/// iPad 应用入口；会话由根界面持有，当前不提供 iPhone 入口。
@main
struct LibraryPadApp: App {
    /// 返回应用主窗口，并接入原生登录界面。
    var body: some Scene {
        WindowGroup { LoginView() }
    }
}
