import SwiftUI

/// 根视图在登录表单和 iPad 书库之间切换，失效会话返回同一登录入口。
struct LoginView: View {
    @StateObject private var model = LoginModel()
    @State private var loginTask: Task<Void, Never>?

    /// 返回居中且限制阅读宽度的表单，窄分屏时仍可纵向滚动。
    var body: some View {
        Group {
            if let account = model.account, let client = model.client {
                LibraryView(client: client, account: account, onDisconnect: model.disconnect, onExpired: model.sessionExpired)
            } else { loginForm }
        }
        .onDisappear { loginTask?.cancel() }
    }

    /// 返回未登录时的表单；登录成功后由根视图切换整个导航容器。
    private var loginForm: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 42)).foregroundStyle(.tint).accessibilityHidden(true)
                        Text("Your library, on iPad").font(.largeTitle.bold())
                        Text("Sign in to your Calibre-Web Automated library.").foregroundStyle(.secondary)
                        fields
                        if let error = model.errorMessage {
                            Label(error, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.red).accessibilityIdentifier("loginError")
                        }
                        Button(action: startSignIn) {
                            HStack {
                                Spacer()
                                if model.isSigningIn { ProgressView().tint(.white) }
                                Text(model.isSigningIn ? "Signing in..." : "Sign in").bold()
                                Spacer()
                            }.padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent).disabled(!model.canSignIn)
                        .accessibilityIdentifier("signInButton")
                }
                .padding(32).frame(maxWidth: 520, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 24))
                .padding(24).frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Library").navigationBarTitleDisplayMode(.inline)
        }
    }

    /// 返回带自动填充语义的输入项；请求期间禁用编辑，避免响应与当前输入不一致。
    private var fields: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Server address").font(.headline)
            TextField("https://books.example.com", text: $model.address)
                .keyboardType(.URL).textContentType(.URL).accessibilityIdentifier("serverAddress")
            Text("Username").font(.headline)
            TextField("Username", text: $model.username)
                .textContentType(.username).accessibilityIdentifier("username")
            Text("Password").font(.headline)
            SecureField("Password", text: $model.password)
                .textContentType(.password).accessibilityIdentifier("password")
                .submitLabel(.go).onSubmit(startSignIn)
        }
        .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(model.isSigningIn)
    }

    /// 保存登录任务以便页面退出时取消；模型负责防止重复提交。
    private func startSignIn() {
        guard model.canSignIn else { return }
        loginTask = Task { await model.signIn() }
    }
}
