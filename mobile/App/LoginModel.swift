import Foundation
import Combine
import LibraryConnection

/// 在主线程管理一次登录和连接状态；密码只保留在输入状态中，提交结束后清除。
@MainActor
final class LoginModel: ObservableObject {
    @Published var address = ""
    @Published var username = ""
    @Published var password = ""
    @Published private(set) var isSigningIn = false
    @Published private(set) var account: LibraryAccount?
    @Published private(set) var errorMessage: String?
    @Published private(set) var client: LibraryClient?

    /// 返回是否具备最基本的提交条件；完整地址校验交给适配层。
    var canSignIn: Bool {
        !isSigningIn && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    /// 发起登录，阻止重复提交，并将认证或网络错误转换为界面状态。
    func signIn() async {
        guard canSignIn else { return }
        isSigningIn = true
        errorMessage = nil
        defer { isSigningIn = false; password = "" }
        do {
            let connection: LibraryClient
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-library-fixture") {
                connection = try LibraryClient(address: address, testProtocol: LibraryUITestProtocol.self)
            } else { connection = try LibraryClient(address: address) }
            #else
            connection = try LibraryClient(address: address)
            #endif
            let result = try await connection.signIn(username: username, password: password)
            try Task.checkCancellation()
            client = connection
            account = result
        } catch is CancellationError {
            // 关闭或取消页面时不将取消显示为账号错误。
        } catch {
            errorMessage = (error as? LoginError)?.errorDescription ?? "Could not connect. Check the server address and your network."
        }
    }

    /// 断开本地会话并返回登录页；保留地址和用户名以便重新连接。
    func disconnect() {
        client?.disconnect()
        client = nil
        account = nil
        password = ""
        errorMessage = nil
    }

    /// 清理失效会话并在登录页说明返回原因；不将权限不足误判为过期。
    func sessionExpired() {
        disconnect()
        errorMessage = LibraryReadError.sessionExpired.errorDescription
    }
}
