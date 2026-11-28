import SwiftUI
import LibraryConnection

/// iPad 三栏书库：账号侧栏、可搜索分页列表、书籍详情；窄窗口由系统折叠导航。
struct LibraryView: View {
    @StateObject private var model: LibraryModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = .content
    let account: LibraryAccount
    let onDisconnect: () -> Void

    /// 将当前登录会话接入书库，保持状态对象在界面刷新时不被重建。
    /// - Parameters:
    ///   - client: 已认证的客户端。
    ///   - account: 当前书库与账号摘要。
    ///   - onDisconnect: 用户主动断开时清理根会话。
    ///   - onExpired: 会话失效时返回登录页并显示原因。
    init(client: LibraryClient, account: LibraryAccount, onDisconnect: @escaping () -> Void, onExpired: @escaping () -> Void) {
        _model = StateObject(wrappedValue: LibraryModel(client: client, onExpired: onExpired))
        self.account = account
        self.onDisconnect = onDisconnect
    }

    /// 返回原生分栏导航，并按关键词取消、替换旧的第一页查询。
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            List {
                Label("All books", systemImage: "books.vertical")
                Section("Account") {
                    Text(account.username)
                    Text(account.server.host ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }.navigationTitle("Library")
                .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 220)
        } content: {
            bookList
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 400)
                .navigationTitle("Books")
                .searchable(text: $model.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Title or author")
                .toolbar {
                    Button("Disconnect", action: onDisconnect).accessibilityIdentifier("disconnectLibrary")
                }
        } detail: {
            BookDetailPane(book: model.selectedBook, model: model)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: model.selectedBook) { _, book in
            // 竖屏或窄分屏时先显示书目列表，只有选中书籍才进入详情。
            compactColumn = book == nil ? .content : .detail
        }
        .task(id: model.search) {
            do {
                if !model.search.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
                try Task.checkCancellation()
                await model.load()
            } catch { /* 搜索输入变化或页面关闭时正常取消，不显示错误。 */ }
        }
    }

    /// 返回结果列表、分页入口与可重试状态；刷新不清除已加载的同一查询结果。
    private var bookList: some View {
        List(selection: $model.selectedBook) {
            ForEach(model.books) { book in
                NavigationLink(value: book) {
                    HStack(spacing: 14) {
                        BookCover(bookID: book.id, model: model).frame(width: 44, height: 64)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(book.title).font(.headline)
                            Text(book.authors).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }.accessibilityIdentifier("book-\(book.id)")
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("libraryError")
                Button("Retry") { Task { await model.retry() } }
            }
            if model.isLoading { ProgressView("Loading books...") }
            if model.canLoadMore {
                Button("Load more") { Task { await model.load(append: true) } }
                    .disabled(model.isLoading).accessibilityIdentifier("loadMoreBooks")
            }
            if !model.books.isEmpty { Text("\(model.total) books").font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityIdentifier("bookList")
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if model.books.isEmpty && !model.isLoading && model.errorMessage == nil {
                ContentUnavailableView(model.search.isEmpty ? "Your library is empty" : "No matching books",
                                       systemImage: "books.vertical")
            }
        }
        .refreshable { await model.load() }
    }
}

/// 会话感知的封面，失败时保留原生占位图，不独立读取登录 Cookie。
private struct BookCover: View {
    let bookID: Int
    @ObservedObject var model: LibraryModel
    @State private var image: UIImage?

    /// 返回定宽封面，并在书籍标识变化或页面关闭时取消旧图片请求。
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else { Image(systemName: "book.closed").resizable().scaledToFit().padding(9).foregroundStyle(.secondary) }
        }
        .accessibilityHidden(true)
        .task(id: bookID) {
            image = nil
            if let data = await model.cover(id: bookID), !Task.isCancelled { image = UIImage(data: data) }
        }
    }
}

/// 显示选中书籍的简介、系列和真实格式；目前不添加尚未实现的阅读按钮。
private struct BookDetailPane: View {
    let book: LibraryBook?
    @ObservedObject var model: LibraryModel
    @State private var detail: LibraryBookDetail?
    @State private var errorMessage: String?
    @State private var isLoading = false

    /// 返回可滚动详情；窄分屏和大字号时使用纵向布局。
    var body: some View {
        Group {
            if let book {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        BookCover(bookID: book.id, model: model).frame(height: 180).frame(maxWidth: .infinity)
                        Text(book.title).font(.largeTitle.bold()).accessibilityIdentifier("detailTitle")
                        Text(book.authors).font(.title3).foregroundStyle(.secondary)
                        if let series = book.series, !series.isEmpty {
                            Text("\(series) · \(book.series_index ?? "")")
                        }
                        if isLoading { ProgressView("Loading details...") }
                        if let errorMessage {
                            Text(errorMessage).foregroundStyle(.red)
                            Button("Retry") { Task { await load(book) } }
                        }
                        if let detail {
                            if !detail.publishers.isEmpty { Text(detail.publishers.joined(separator: ", ")).foregroundStyle(.secondary) }
                            Text("Available formats").font(.title2.bold())
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(detail.formats) { format in
                                    HStack {
                                        Text(format.name).bold()
                                        Spacer()
                                        Text(format.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Size unavailable")
                                            .foregroundStyle(.secondary)
                                            .accessibilityIdentifier("formatSize-\(format.name)")
                                    }
                                }
                                if detail.formats.isEmpty { Text("No files available") }
                            }.accessibilityElement(children: .contain)
                            if !detail.description.isEmpty {
                                Text("Description").font(.title2.bold())
                                Text(detail.description).textSelection(.enabled)
                            }
                        }
                    }.padding(24).frame(maxWidth: 720, alignment: .leading).frame(maxWidth: .infinity)
                }.accessibilityIdentifier("bookDetail")
                    .scrollDismissesKeyboard(.interactively)
            } else { ContentUnavailableView("Select a book", systemImage: "book") }
        }
        .navigationTitle("Book details").navigationBarTitleDisplayMode(.inline)
        .task(id: book?.id) {
            detail = nil
            errorMessage = nil
            if let book { await load(book) }
        }
    }

    /// 加载当前选择的详情；旧选择被取消后不得写回状态。
    /// - Parameter book: 当前展示的书目。
    private func load(_ book: LibraryBook) async {
        isLoading = true
        errorMessage = nil
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let result = try await model.detail(for: book)
            try Task.checkCancellation()
            detail = result
        } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
    }
}
