import LibraryConnection
import SwiftUI

/// 根视图持有会话；未连接时展示品牌登录页，认证失效后回到同一入口。
struct LoginView: View {
    /// 登录表单的焦点顺序，软键盘 Next 可逐项前进，避免键盘重排时依赖点击旧坐标。
    private enum Field: Hashable { case server, username, password }
    @FocusState private var focusedField: Field?
    @StateObject private var model = LoginModel()
    @StateObject private var offline = OfflineLibraryModel()
    @State private var showOffline = false
    @State private var loginTask: Task<Void, Never>?
    private let previewForTesting: Bool
    init(previewForTesting: Bool = false) { self.previewForTesting=previewForTesting }
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// 返回统一深色主题，沿用 Web caliBlur 外观，同时保留原生输入和导航行为。
    var body: some View {
        Group {
            if previewForTesting { loginForm }
            else if model.isDeviceCheck { ProgressView(L10n.text("Checking app...")) }
            else if let account = model.account, let client = model.client {
                LibraryView(client: client, account: account, offline: offline, onDisconnect: model.disconnect, onExpired: model.sessionExpired)
            } else { loginForm }
        }
        .task { if !previewForTesting { await model.start() } }
        .onReceive(NotificationCenter.default.publisher(for:.libraryReconnectRequested)) { _ in Task {await model.retrySavedSignIn()} }
        .alert(L10n.text("Login information"), isPresented: Binding(get: { model.credentialWarning != nil }, set: { if !$0 { model.credentialWarning = nil } })) {
            Button(L10n.text("OK")) { model.credentialWarning = nil }
        } message: { Text(model.credentialWarning ?? "") }
        .tint(LibraryStyle.accent)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showOffline) { OfflineLibraryView(model: offline) }
        .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in offline.reconnectCloud() }
        .onDisappear { loginTask?.cancel() }
    }

    /// 宽窗口展示品牌与表单双栏；竖屏、窄分屏和大字号时回退为可滚动单栏。
    private var loginForm: some View {
        GeometryReader { geometry in
            ScrollView {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 64) {
                        introduction.frame(width: 300)
                        connectionForm.frame(width: 400)
                    }
                    VStack(alignment: .leading, spacing: 32) {
                        introduction
                        connectionForm
                    }.frame(maxWidth: 440)
                }
                .padding(isPhone ? 20:32)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .accessibilityIdentifier("loginForm")
            .scrollDismissesKeyboard(.interactively)
            .background {
                LibraryStyle.background.ignoresSafeArea()
                RadialGradient(colors: [LibraryStyle.accent.opacity(0.10), .clear],
                               center: .topLeading, startRadius: 10, endRadius: 650)
                    .ignoresSafeArea()
            }
        }
    }

    /// 返回品牌和简短阅读邀请，不展示尚未实现的功能入口。
    private var introduction: some View {
        VStack(alignment: .leading, spacing: 26) {
            LibraryBrand()
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("A home for\nyour books."))
                    .font(.system(.largeTitle, design: .serif).weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(L10n.text("Your collection, always close."))
                    .font(.title3).foregroundStyle(.secondary)
            }
            Rectangle().fill(LibraryStyle.accent).frame(width: 48, height: 3).accessibilityHidden(true)
        }
    }

    /// 返回连接卡片，错误保留在提交按钮附近，任务状态由登录模型统一管理。
    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("Welcome to your library")).font(.title2.bold())
                Text(L10n.text("Connect to Calibre-Web Automated to browse your books."))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            fields
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.subheadline).foregroundStyle(.red).accessibilityIdentifier("loginError")
            }
            Button(action: startSignIn) {
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    if model.isSigningIn { ProgressView().tint(LibraryStyle.accent) }
                    Text(model.isSigningIn ? L10n.text("Signing in...") : L10n.text("Sign in")).bold()
                    Image(systemName: "arrow.right").accessibilityHidden(true)
                    Spacer(minLength: 0)
                }.padding(.vertical, 10)
                    .foregroundStyle(model.canSignIn ? Color.black : Color.white.opacity(0.65))
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 12))
            .disabled(!model.canSignIn).accessibilityIdentifier("signInButton")
            if model.savedLoginAvailable && !model.isSigningIn {
                Button(L10n.text("Reconnect with saved login"), systemImage: "key.fill") {
                    focusedField = nil
                    loginTask = Task { await model.retrySavedSignIn() }
                }.accessibilityIdentifier("reconnectSavedLogin")
            }
            Button(L10n.text("Offline library"), systemImage: "books.vertical") { showOffline = true }
                .frame(maxWidth: .infinity).accessibilityIdentifier("openOfflineLibrary")
        }
        .padding(isPhone ? 20:28).libraryPanel()
    }

    /// 输入保留自动填充和提交语义；请求期间锁定字段，避免旧响应对应新输入。
    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.text("Server address"), systemImage: "server.rack").font(.subheadline.weight(.medium))
                TextField(L10n.text("Server address"), text: $model.address,
                          prompt: Text(verbatim: "https://books.example.com").foregroundColor(.secondary))
                    .keyboardType(.URL).textContentType(.URL).accessibilityIdentifier("serverAddress")
                    .focused($focusedField, equals: .server).submitLabel(.next)
                    .onSubmit { focusedField = .username }
                    .padding(12).background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.text("Username"), systemImage: "person").font(.subheadline.weight(.medium))
                TextField(L10n.text("Username"), text: $model.username)
                    .textContentType(.username).accessibilityIdentifier("username")
                    .focused($focusedField, equals: .username).submitLabel(.next)
                    .onSubmit { focusedField = .password }
                    .padding(12).background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.text("Password"), systemImage: "lock").font(.subheadline.weight(.medium))
                SecureField(L10n.text("Password"), text: $model.password)
                    .textContentType(.password).accessibilityIdentifier("password")
                    .focused($focusedField, equals: .password)
                    .submitLabel(.go).onSubmit(startSignIn)
                    .padding(12).background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .textFieldStyle(.plain).textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(model.isSigningIn)
    }

    /// 保存登录任务以便页面退出时取消；模型负责防止重复提交。
    private func startSignIn() {
        guard model.canSignIn else { return }
        focusedField = nil
        loginTask = Task { await model.signIn() }
    }
}
