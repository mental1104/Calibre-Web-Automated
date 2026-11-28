import SwiftUI

/// iPad 登录页，支持横竖屏、分屏及动态字号；成功后显示经过接口验证的书库摘要。
struct LoginView: View {
    @StateObject private var model = LoginModel()
    @State private var loginTask: Task<Void, Never>?

    /// 返回居中且限制阅读宽度的表单，窄分屏时仍可纵向滚动。
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Image(systemName: "books.vertical.fill")
                        .font(.system(size: 42)).foregroundStyle(.tint).accessibilityHidden(true)
                    if let account = model.account {
                        Text("Your library is connected").font(.largeTitle.bold())
                        Text(account.username).font(.title2)
                        Text(account.server.absoluteString).foregroundStyle(.secondary).textSelection(.enabled)
                        Label("\(account.bookCount) books available", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).accessibilityIdentifier("connectedLibrary")
                        Button("Disconnect", action: model.disconnect).buttonStyle(.bordered)
                    } else {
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
                }
                .padding(32).frame(maxWidth: 520, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 24))
                .padding(24).frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Library").navigationBarTitleDisplayMode(.inline)
        }
        .onDisappear { loginTask?.cancel() }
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
