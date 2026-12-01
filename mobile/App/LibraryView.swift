import SwiftUI
import LibraryConnection

/// iPad 书库使用品牌侧栏和封面网格，详情在内容栏内导航，窄窗口先展示书库。
struct LibraryView: View {
    @StateObject private var model: LibraryModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var path: [LibraryBook] = []
    @State private var showOffline = false
    @ObservedObject var offline: OfflineLibraryModel
    @Environment(\.dynamicTypeSize) private var typeSize
    let account: LibraryAccount
    let onDisconnect: () -> Void

    /// 将当前认证会话接入书库，状态对象跨界面刷新保持不变。
    /// - Parameters:
    ///   - client: 已认证的客户端。
    ///   - account: 当前书库与账号摘要。
    ///   - offline: 当前设备的离线书目和 iCloud 状态。
    ///   - onDisconnect: 用户断开时清理根会话。
    ///   - onExpired: 会话失效时返回登录页并显示原因。
    init(client: LibraryClient, account: LibraryAccount, offline: OfflineLibraryModel, onDisconnect: @escaping () -> Void, onExpired: @escaping () -> Void) {
        _model = StateObject(wrappedValue: LibraryModel(client: client, account: account, offline: offline, onExpired: onExpired))
        self.offline = offline
        self.account = account
        self.onDisconnect = onDisconnect
    }

    /// 返回原生双栏导航，搜索仍复用既有可取消请求，不改变认证与分页协议。
    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $compactColumn) {
            sidebar.navigationSplitViewColumnWidth(min: typeSize.isAccessibilitySize ? 360 : 220,
                                                  ideal: typeSize.isAccessibilitySize ? 400 : 240,
                                                  max: typeSize.isAccessibilitySize ? 460 : 280)
        } detail: {
            NavigationStack(path: $path) {
                bookGrid
                    .navigationTitle(model.navigationTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $model.search, placement: .navigationBarDrawer(displayMode: .always), prompt: L10n.text("Title or author"))
                    .navigationDestination(for: LibraryBook.self) { book in
                        BookDetailPane(book: book, model: model, offline: offline)
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Button(L10n.text("Offline library")) { showOffline = true }
                                Button(L10n.text("Disconnect"), role: .destructive, action: onDisconnect)
                                    .accessibilityIdentifier("disconnectLibrary")
                            } label: { Label(L10n.text("Account"), systemImage: "person.crop.circle") }
                        }
                    }
            }
            .toolbarBackground(LibraryStyle.background, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $showOffline) { OfflineLibraryView(model: offline) }
        .onAppear {
            offline.connect(account)
            // 最大字号优先给书目和详情完整宽度；仍可通过系统侧栏按钮访问账号与导航。
            if typeSize.isAccessibilitySize { columnVisibility = .detailOnly }
        }
        .onChange(of: typeSize) { _, size in
            columnVisibility = size.isAccessibilitySize ? .detailOnly : .all
        }
        .task { await model.loadShelves() }
        .task(id: model.requestKey) {
            do {
                if !model.search.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
                try Task.checkCancellation()
                await model.load()
            } catch { /* 输入变化或页面关闭时正常取消，不显示错误。 */ }
        }
    }

    /// 侧栏仅保留可用入口；再次选择书库会返回网格并清除搜索，底部可断开账号。
    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                LibraryBrand().padding(.top, 16)
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("BROWSE")).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(.secondary)
                    Button {
                        path = []
                        model.selectShelf(nil)
                        model.search = ""
                        compactColumn = .detail
                    } label: {
                        Label(L10n.text("All books"), systemImage: "books.vertical")
                            .font(.headline).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                            .foregroundStyle(model.selectedShelf == nil ? LibraryStyle.accent : .primary)
                            .background(model.selectedShelf == nil ? LibraryStyle.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                    Button(L10n.text("Offline library"), systemImage: "arrow.down.circle") { showOffline = true }
                        .padding(14).accessibilityIdentifier("openOfflineLibrary")
                }
                shelfSection(L10n.text("SMART LISTS"), items: model.smartLists, icon: "sparkles")
                shelfSection(L10n.text("SHELVES"), items: model.shelves, icon: "books.vertical")
                if model.isLoadingShelves { ProgressView(L10n.text("Loading shelves...")) }
                if let error = model.shelfError {
                    Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("shelfError")
                }
                Button(L10n.text("Refresh shelves"), systemImage: "arrow.clockwise") { Task { await model.loadShelves() } }
                    .font(.subheadline).disabled(model.isLoadingShelves)
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
                Divider()
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(LibraryStyle.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.username).font(.subheadline.weight(.semibold))
                        Text(account.server.host ?? "").font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).textSelection(.enabled)
                    }
                }
                Button(L10n.text("Disconnect"), systemImage: "rectangle.portrait.and.arrow.right", action: onDisconnect)
                    .font(.subheadline).foregroundStyle(.secondary)
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading).background(LibraryStyle.sidebar)
        }
        .background(LibraryStyle.sidebar)
    }

    /// 名称与可见性来自服务端；智能规则在服务端执行，设备仅选择结果。
    private func shelfSection(_ title: String, items: [LibraryShelf], icon: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(.secondary)
            if items.isEmpty && !model.isLoadingShelves && model.shelfError == nil {
                Text(L10n.text("No lists yet")).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(items) { shelf in
                Button {
                    path = []
                    model.selectShelf(shelf)
                    compactColumn = .detail
                } label: {
                    Label(shelf.title, systemImage: icon)
                        .font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .foregroundStyle(model.selectedShelf == shelf ? LibraryStyle.accent : .primary)
                        .background(model.selectedShelf == shelf ? LibraryStyle.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain).accessibilityIdentifier("shelf-\(shelf.id)")
            }
        }
    }

    /// 封面网格使用可访问的导航卡片；大字号放宽单列宽度，错误、分页与刷新仍可操作。
    private var bookGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.search.isEmpty ? (model.selectedShelf?.title ?? L10n.text("Your library")) : L10n.text("Search results"))
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(LibraryStyle.accent).frame(width: 20, height: 3)
                            .accessibilityHidden(true)
                        Text(model.countLabel).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 260 : 156,
                                                     maximum: typeSize.isAccessibilitySize ? 480 : 220), spacing: 24)],
                          alignment: .leading, spacing: 28) {
                    ForEach(model.books) { book in
                        NavigationLink(value: book) { BookCard(book: book, model: model) }
                            .buttonStyle(.plain).accessibilityIdentifier("book-\(book.id)")
                    }
                }
                if let error = model.errorMessage {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red).accessibilityIdentifier("libraryError")
                        Button(L10n.text("Retry")) { Task { await model.retry() } }.buttonStyle(.bordered)
                    }.padding(20).frame(maxWidth: .infinity, alignment: .leading).libraryPanel()
                }
                if model.isLoading { ProgressView(L10n.text("Loading books...")).frame(maxWidth: .infinity).padding() }
                if model.canLoadMore {
                    Button(L10n.text("Load more")) { Task { await model.load(append: true) } }
                        .buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
                        .disabled(model.isLoading).accessibilityIdentifier("loadMoreBooks")
                }
                if model.books.isEmpty && !model.isLoading && model.errorMessage == nil {
                    ContentUnavailableView(model.search.isEmpty ? (model.selectedShelf == nil ? L10n.text("Your library is empty") : L10n.text("This list is empty")) : L10n.text("No matching books"),
                                           systemImage: "books.vertical",
                                           description: Text(model.search.isEmpty ? L10n.text("Books in this library will appear here.") : L10n.text("Try a different title or author.")))
                        .padding(.top, 40)
                }
            }.padding(28).frame(maxWidth: 1200, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(LibraryStyle.background)
        .accessibilityIdentifier("bookList")
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await model.load() }
    }
}

/// 封面占据主要视觉面积，标题、作者与系列直接来自真实书目。
private struct BookCard: View {
    let book: LibraryBook
    @ObservedObject var model: LibraryModel

    /// 返回等比例封面卡片，长标题与作者允许随动态字号自然换行。
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            BookCover(book: book, model: model)
            VStack(alignment: .leading, spacing: 5) {
                Text(book.title).font(.headline).foregroundStyle(.primary).lineLimit(3)
                Text(book.authors).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                if let series = book.series, !series.isEmpty {
                    Text(series).font(.caption).foregroundStyle(LibraryStyle.accent).lineLimit(2)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
    }
}

/// 会话感知的固定比例封面；图片加载失败时展示书名占位，不读取独立 Cookie。
private struct BookCover: View {
    let book: LibraryBook
    @ObservedObject var model: LibraryModel
    @State private var image: UIImage?

    /// 返回不裁切原图的封面及轻边框；任务随书籍变化取消，缺图时保留有辨识度的占位。
    var body: some View {
        Rectangle().fill(LibraryStyle.surface)
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ZStack {
                        LinearGradient(colors: [LibraryStyle.accent.opacity(0.18), LibraryStyle.surface],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        VStack(spacing: 12) {
                            Image(systemName: "book.closed").font(.largeTitle).foregroundStyle(LibraryStyle.accent)
                            Text(book.title).font(.system(.headline, design: .serif)).multilineTextAlignment(.center).lineLimit(3)
                        }.padding(16)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(LibraryStyle.border, lineWidth: 1) }
            .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 6)
            .accessibilityHidden(true)
            .task(id: book.id) {
                image = nil
                if let data = await model.cover(id: book.id), !Task.isCancelled { image = UIImage(data: data) }
            }
    }
}

/// 书籍详情以封面、元数据和格式卡片组织，继续使用既有只读服务端接口。
private struct BookDetailPane: View {
    let book: LibraryBook
    @ObservedObject var model: LibraryModel
    @ObservedObject var offline: OfflineLibraryModel
    @State private var readingPDF: PDFReadingFile?
    @State private var openPDFWhenReady = false
    @State private var detail: LibraryBookDetail?
    @State private var errorMessage: String?
    @State private var isLoading = false
    @Environment(\.dynamicTypeSize) private var typeSize

    /// 返回可滚动详情，宽度不足或辅助功能大字号时将横向书头折叠为纵向。
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 28) {
                        BookCover(book: book, model: model).frame(width: 160)
                        metadata.frame(minWidth: typeSize.isAccessibilitySize ? 600 : 240, maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 24) {
                        BookCover(book: book, model: model).frame(width: 150).frame(maxWidth: .infinity)
                        metadata
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading).libraryPanel()
                if isLoading { ProgressView(L10n.text("Loading details...")).padding() }
                if let errorMessage {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(errorMessage, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        Button(L10n.text("Retry")) { Task { await load() } }.buttonStyle(.bordered)
                    }.padding(24).libraryPanel()
                }
                if let detail {
                    formats(detail)
                    if !detail.description.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Label(L10n.text("Description"), systemImage: "text.alignleft").font(.title3.bold())
                            Text(detail.description).lineSpacing(6).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(24).libraryPanel()
                    }
                }
            }.padding(28).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(LibraryStyle.background)
        .accessibilityIdentifier("bookDetail")
        .fullScreenCover(item: $readingPDF) { file in
            LibraryPDFReader(file: file.url, title: book.title, annotationContext: model.handwritingContext(book))
        }
        .onChange(of: preparedPDF) { _, file in
            if openPDFWhenReady, let file {
                openPDFWhenReady = false
                readingPDF = PDFReadingFile(url: file)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(L10n.text("Book details")).navigationBarTitleDisplayMode(.inline)
        .task(id: book.id) {
            detail = nil
            errorMessage = nil
            await load()
        }
    }

    /// 返回书名、作者与真实元数据，不添加尚未实现的阅读或编辑按钮。
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("IN YOUR LIBRARY")).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(LibraryStyle.accent)
            Text(book.title).font(.system(.largeTitle, design: .serif).weight(.semibold))
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("detailTitle")
            Text(book.authors).font(.title3).foregroundStyle(.secondary)
            if let series = book.series, !series.isEmpty {
                Label("\(series) · \(book.series_index ?? "")", systemImage: "books.vertical")
                    .font(.subheadline).foregroundStyle(LibraryStyle.accent)
            }
            if let detail, !detail.publishers.isEmpty {
                Label(detail.publishers.joined(separator: ", "), systemImage: "building.2")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    /// 返回格式与文件大小；宽度不足时上下排列，避免长名称和大小相互挤压。
    /// - Parameter detail: 当前书籍已验证的详情。
    /// - Returns: 提供逐格式下载、进度、重试及本地文件导出的卡片。
    private func formats(_ detail: LibraryBookDetail) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(L10n.text("Available formats"), systemImage: "doc.on.doc").font(.title3.bold())
            ForEach(detail.formats) { format in
                VStack(alignment: .leading, spacing: 14) {
                  HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "doc.text").font(.title3).foregroundStyle(LibraryStyle.accent).accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text(format.name).font(.headline)
                            Spacer(minLength: 20)
                            formatSize(format)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(format.name).font(.headline)
                            formatSize(format)
                        }
                    }
                  }
                  downloadControls(format)
                }.padding(16).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            }
            if detail.formats.isEmpty { Text(L10n.text("No files available")).foregroundStyle(.secondary) }
        }.padding(24).frame(maxWidth: .infinity, alignment: .leading).libraryPanel()
    }

    private var preparedPDF: URL? {
        if case .saved(let file) = model.downloadState(book: book, format: "PDF") { return file }
        return nil
    }

    /// 展示一个格式的下载状态与操作；未知长度用不定进度，成功后提供系统文件分享。
    /// - Parameter format: 当前格式及服务端声明的大小。
    /// - Returns: 可访问的下载操作区，不将取消显示为失败。
    @ViewBuilder
    private func downloadControls(_ format: LibraryFormat) -> some View {
        switch model.downloadState(book: book, format: format.name) {
        case .available:
            if format.name.uppercased() == "PDF" {
                Button(L10n.text("Read PDF"), systemImage: "book") {
                    openPDFWhenReady = true
                    model.download(book: book, format: format)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("read-PDF")
            }
            Button(L10n.text("Make available offline"), systemImage: "arrow.down.circle") { model.download(book: book, format: format) }
                .buttonStyle(.bordered).accessibilityIdentifier("download-\(format.name)")
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 10) {
                if let expected = progress.expected, expected > 0 {
                    ProgressView(value: min(Double(progress.received) / Double(expected), 1))
                } else { ProgressView() }
                Text(L10n.format("Preparing offline access · %@", ByteCountFormatter.string(fromByteCount: progress.received, countStyle: .file)))
                    .font(.caption).foregroundStyle(.secondary)
                Button(L10n.text("Cancel")) {
                    if format.name.uppercased() == "PDF" { openPDFWhenReady = false }
                    model.cancelDownload(book: book, format: format.name)
                }
                    .accessibilityIdentifier("cancelDownload-\(format.name)")
            }
        case .saved(let file):
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.text("Available offline"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).accessibilityIdentifier("downloaded-\(format.name)")
                if format.name.uppercased() == "PDF" {
                    Button(L10n.text("Read PDF"), systemImage: "book") { readingPDF = PDFReadingFile(url: file) }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("read-PDF")
                }
                ShareLink(item: file) { Label(L10n.text("Export file"), systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("shareDownload-\(format.name)")
                Button(L10n.text("Remove from this iPad"), role: .destructive) { model.removeDownload(book: book, format: format.name) }
                    .accessibilityIdentifier("removeDownload-\(format.name)")
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Text(message).font(.subheadline).foregroundStyle(.red).accessibilityIdentifier("downloadError-\(format.name)")
                Button(L10n.text("Retry offline preparation")) { model.download(book: book, format: format) }
                    .buttonStyle(.bordered).accessibilityIdentifier("download-\(format.name)")
            }
        }
    }

    /// 返回独立可访问的格式大小，保留既有 UI 验收标识。
    /// - Parameter format: 实际文件格式，字节数允许缺失。
    /// - Returns: 本地化文件大小或明确的缺失提示。
    private func formatSize(_ format: LibraryFormat) -> some View {
        Text(format.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? L10n.text("Size unavailable"))
            .foregroundStyle(.secondary).accessibilityIdentifier("formatSize-\(format.name)")
    }

    /// 加载当前书籍详情；取消的请求不得写回状态，失败后保留可重试入口。
    private func load() async {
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
