import SwiftUI
import UIKit
import PDFKit
import LibraryConnection

/// 资料详情的分类入口；仅展示服务端已开启类别，修改沿用服务端编辑权限。
private struct LibraryCategoryPicker: View {
    let book: LibraryBook
    let client: LibraryClient
    let changed: () async -> Void
    var cached:(() async -> LibraryCategoryAssignment?)? = nil
    @State private var assignment: LibraryCategoryAssignment?
    @State private var choices: [LibraryCategory] = []
    @State private var error: String?
    @State private var busy=false
    /// 从服务端重新核对开关和当前分类；失败保留错误，不能推断为默认分类。
    private func refresh() async {
        busy=true;defer{busy=false}
        if let cached {assignment=await cached()}
        if !client.hasAuthenticatedSession {return}
        do { let capability=try await client.libraryCategories();choices=capability.categories.map(\.id);assignment=try await client.bookCategory(bookID:book.id);error=nil }
        catch { self.error=error.localizedDescription }
    }
    /// 将资料归入 category；仅采用服务器返回值，成功后刷新书库计数和列表。
    private func move(_ category: LibraryCategory) async {
        busy=true;defer{busy=false}
        do {assignment=try await client.bookCategory(bookID:book.id,category:category);error=nil;await changed()}
        catch {self.error=error.localizedDescription}
    }
    /// 显示当前归类、可选目标和网络错误，账号无编辑权限时只读。
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if let assignment {
                if assignment.can_edit {
                    Menu {
                        ForEach(choices) { category in Button(category.title,systemImage:category.symbol) {Task{await move(category)}}.disabled(category == assignment.category) }
                    } label: {Label(assignment.category.title,systemImage:assignment.category.symbol)}
                        .disabled(busy).accessibilityIdentifier("bookCategory")
                } else {Label(assignment.category.title,systemImage:assignment.category.symbol)}
            } else if busy {ProgressView()}
            if let error {Text(error).font(.caption).foregroundStyle(.red);Button(L10n.text("Retry")){Task{await refresh()}}.disabled(busy)}
        }.task(id:book.id){await refresh()}
    }
}

/// 同一书库模型服务 iPhone 单栏与 iPad 双栏，所有功能共享。
struct LibraryView: View {
    @StateObject private var model: LibraryModel
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var path: [LibraryBook] = []
    @State private var showOffline = false
    @State private var showConversions = false
    @State private var showLibraryNavigation = false
    @State private var openOfflineAfterNavigation = false
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private var contentPadding: CGFloat { isPhone ? 16 : 28 }
    @ObservedObject var offline: OfflineLibraryModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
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
        Group {
            if isPhone {
                NavigationStack(path:$path) {
                    libraryContent
                        .toolbar {
                            ToolbarItem(placement:.topBarLeading) {
                                Button(L10n.text("Browse"),systemImage:"line.3.horizontal") { showLibraryNavigation=true }
                                    .labelStyle(.iconOnly).accessibilityIdentifier("openLibraryNavigation")
                            }
                        }
                }
            } else {
                NavigationSplitView(columnVisibility:$columnVisibility,preferredCompactColumn:$compactColumn) {
                    sidebar.navigationSplitViewColumnWidth(min:typeSize.isAccessibilitySize ? 360:220,
                                                          ideal:typeSize.isAccessibilitySize ? 400:240,
                                                          max:typeSize.isAccessibilitySize ? 460:280)
                } detail: {
                    NavigationStack(path:$path) { libraryContent }
                }.navigationSplitViewStyle(.balanced)
            }
        }
        .toolbarBackground(LibraryStyle.background,for:.navigationBar)
        .toolbarBackground(.visible,for:.navigationBar)
        .sheet(isPresented:$showLibraryNavigation,onDismiss: {
            if openOfflineAfterNavigation { openOfflineAfterNavigation=false;showOffline=true }
        }) {
            NavigationStack {
                sidebar.navigationTitle(L10n.text("Browse")).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button(L10n.text("Done")) { showLibraryNavigation=false } } }
            }.presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showOffline) { OfflineLibraryView(model: offline) }
        .sheet(isPresented: $showConversions) { CloudConversionSheet(model: model, book: nil, pencil: false, onReady: {}) }
        .onAppear {
            offline.connect(account, client:model.conversionClient)
            // 最大字号优先给书目和详情完整宽度；仍可通过系统侧栏按钮访问账号与导航。
            if typeSize.isAccessibilitySize { columnVisibility = .detailOnly }
        }
        .onChange(of: typeSize) { _, size in
            columnVisibility = size.isAccessibilitySize ? .detailOnly : .all
        }
        .task(id: model.selectedCategory) { await model.loadShelves() }
        .task {
            // 前台停留在书库时定期读取服务器顺序，阅读和后台状态不触发列表重载。
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(15))} catch {return}
                if scenePhase == .active && path.isEmpty && !showOffline && !showConversions && !model.isLoading {await model.load()}
            }
        }
        .onChange(of:scenePhase) { _,phase in if phase == .active { Task {await model.loadCategories();await model.load()} } }
        .onReceive(NotificationCenter.default.publisher(for:.libraryConnectionReady)) { _ in Task {await model.synchronizeMetadata(force:true)} }
        .task(id: model.requestKey) {
            do {
                if !model.search.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
                try Task.checkCancellation()
                await model.load()
            } catch { /* 输入变化或页面关闭时正常取消，不显示错误。 */ }
        }
    }

    private var libraryContent: some View {
        bookGrid
            .navigationTitle(model.navigationTitle).navigationBarTitleDisplayMode(.inline)
            .searchable(text:$model.search,placement:.navigationBarDrawer(displayMode:.always),prompt:L10n.text("Title or author"))
            .navigationDestination(for:LibraryBook.self) { book in BookDetailPane(book:book,model:model,offline:offline) }
            .toolbar {
                ToolbarItem(placement:.topBarTrailing) {
                    Menu {
                        Button(L10n.text("Offline library")) { showOffline=true }
                        Button(L10n.text("Cloud conversions")) { showConversions=true }
                        Button(L10n.text("Disconnect"),role:.destructive,action:onDisconnect).accessibilityIdentifier("disconnectLibrary")
                    } label: { Label(L10n.text("Account"),systemImage:"person.crop.circle") }
                }
            }
    }

    /// 侧栏仅保留可用入口；再次选择书库会返回网格并清除搜索，底部可断开账号。
    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                LibraryBrand().padding(.top, 16)
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.text("BROWSE")).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(.secondary)
                    ForEach(model.categories.isEmpty ? [LibraryCategory.books] : model.categories.map(\.id)) { category in
                    Button {
                        path = []
                        model.selectCategory(category)
                        model.search = ""
                        compactColumn = .detail
                        showLibraryNavigation = false
                    } label: {
                        sidebarLabel(category.title,icon:category.symbol,
                            selected:model.selectedShelf == nil && !model.showingFavorites && model.selectedCategory == category)
                    }.buttonStyle(.plain).accessibilityIdentifier("browseCategory-\(category.rawValue)")
                    }
                    if let error=model.categoryError { Text(error).font(.caption).foregroundStyle(.red) }
                    Button {
                        path = []
                        model.selectFavorites()
                        compactColumn = .detail
                        showLibraryNavigation = false
                    } label: {
                        sidebarLabel(L10n.text("My favorites"),icon:"heart.fill",selected:model.showingFavorites)
                    }.buttonStyle(.plain).accessibilityIdentifier("openFavorites")
                    Button {
                        if isPhone && showLibraryNavigation { openOfflineAfterNavigation=true;showLibraryNavigation=false }
                        else { showOffline=true }
                    } label: { sidebarLabel(L10n.text("Offline library"),icon:"arrow.down.circle",selected:false) }
                        .buttonStyle(.plain).accessibilityIdentifier("openOfflineLibrary")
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

    /// The entire padded row is a target; fixed icon slots align titles across different SF Symbols.
    private func sidebarLabel(_ title: String, icon: String, selected: Bool) -> some View {
        HStack(spacing:12) {
            Image(systemName:icon).frame(width:24,height:24).accessibilityHidden(true)
            Text(title).frame(maxWidth:.infinity,alignment:.leading)
        }
        .font(.headline).padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .foregroundStyle(selected ? LibraryStyle.accent : .primary)
        .background(selected ? LibraryStyle.accent.opacity(0.12) : .clear,in:RoundedRectangle(cornerRadius:12))
        .contentShape(Rectangle())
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
                    showLibraryNavigation = false
                } label: {
                    sidebarLabel(shelf.title,icon:icon,selected:model.selectedShelf == shelf)
                        .multilineTextAlignment(.leading)
                }.buttonStyle(.plain).accessibilityIdentifier("shelf-\(shelf.id)")
            }
        }
    }

    /// 封面网格使用可访问的导航卡片；大字号放宽单列宽度，错误、分页与刷新仍可操作。
    private var bookGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.search.isEmpty ? (model.showingFavorites ? L10n.text("My favorites") : (model.selectedShelf?.title ?? L10n.text("Your library"))) : L10n.text("Search results"))
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(LibraryStyle.accent).frame(width: 20, height: 3)
                            .accessibilityHidden(true)
                        Text(model.countLabel).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if model.isSynchronizing || model.localStatus != nil {
                    HStack {
                        if model.isSynchronizing {ProgressView().controlSize(.small)}
                        Text(model.localStatus ?? L10n.text("Synchronizing library metadata…")).font(.caption).foregroundStyle(.secondary)
                        if let date=model.lastSynchronized {Text(date,style:.relative).font(.caption).foregroundStyle(.secondary)}
                        Spacer()
                        Button(L10n.text("Sync library")) {Task{await model.synchronizeMetadata(force:true)}}.disabled(model.isSynchronizing)
                    }.padding(.vertical,8).accessibilityIdentifier("localLibraryStatus")
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 260 : (isPhone ? 128 : 156),
                                                     maximum: typeSize.isAccessibilitySize ? 480 : 220), spacing: isPhone ? 16 : 24)],
                          alignment: .leading, spacing: isPhone ? 20 : 28) {
                    ForEach(model.books) { book in
                        NavigationLink(value: book) { BookCard(book: book, model: model) }
                            .buttonStyle(.plain).accessibilityIdentifier("book-\(book.id)")
                            .onAppear { Task { await model.loadMoreIfNeeded(visibleBook: book) } }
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
                if model.books.isEmpty && !model.isLoading && model.errorMessage == nil {
                    ContentUnavailableView(model.search.isEmpty ? (model.showingFavorites ? L10n.text("No favorites yet") : model.selectedShelf == nil ? L10n.text("Your library is empty") : L10n.text("This list is empty")) : L10n.text("No matching books"),
                                           systemImage: "books.vertical",
                                           description: Text(model.showingFavorites && model.search.isEmpty ? L10n.text("Open a book and tap the heart to save it here.") : model.search.isEmpty ? L10n.text("Books in this library will appear here.") : L10n.text("Try a different title or author.")))
                        .padding(.top, 40)
                }
            }.padding(contentPadding).frame(maxWidth: 1200, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(LibraryStyle.background)
        .accessibilityIdentifier("bookList")
        .scrollDismissesKeyboard(.interactively)
        .refreshable {await model.synchronizeMetadata(force:true);await model.loadCategories();await model.load()}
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
                AnnotationSyncBadge(context:model.handwritingContext(book))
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
            .task(id: "\(book.uuid)|\(model.coverGeneration[book.id,default:0])") {
                image = nil
                if let data = await model.cover(id: book.id), !Task.isCancelled { image = UIImage(data: data) }
            }
    }
}

/// 书籍详情以封面、元数据和格式卡片组织，继续使用既有只读服务端接口。
struct BookDetailPane: View {
    let book: LibraryBook
    @ObservedObject var model: LibraryModel
    @ObservedObject var offline: OfflineLibraryModel
    @State private var readingPDF: PDFReadingFile?
    @State private var readingEPUB: PDFReadingFile?
    @State private var openEPUBWhenReady = false
    @State private var openPDFWhenReady = false
    @State private var showConversion = false
    @State private var convertForPencil = false
    @State private var detail: LibraryBookDetail?
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var activity: ReadingSnapshot?
    @State private var activityError: String?
    @State private var showFormats = false
    @State private var selectedFormatName: String?
    @Environment(\.scenePhase) private var scenePhase
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private var panelPadding: CGFloat { isPhone ? 16:24 }
    @Environment(\.dynamicTypeSize) private var typeSize

    /// 返回可滚动详情，宽度不足或辅助功能大字号时将横向书头折叠为纵向。
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Group {
                    if isPhone {
                        VStack(alignment:.leading,spacing:20) {
                            HStack(alignment:.top,spacing:16) {
                                BookCover(book:book,model:model).frame(width:88)
                                metadata.frame(maxWidth:.infinity,alignment:.leading)
                            }
                            continueReading
                        }
                    } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 24) {
                        BookCover(book: book, model: model).frame(width: 160)
                        metadata.frame(minWidth: typeSize.isAccessibilitySize ? 600 : 240, maxWidth: .infinity, alignment: .leading)
                        continueReading.frame(width:220)
                    }
                    VStack(alignment: .leading, spacing: 24) {
                        BookCover(book: book, model: model).frame(width: 150).frame(maxWidth: .infinity)
                        metadata
                        continueReading
                    }
                }
                    }
                }.padding(panelPadding).frame(maxWidth:.infinity,alignment:.leading).libraryPanel()
                if isLoading { ProgressView(L10n.text("Loading details...")).padding() }
                if let errorMessage {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(errorMessage, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        Button(L10n.text("Retry")) { Task { await load() } }.buttonStyle(.bordered)
                    }.padding(24).libraryPanel()
                }
                if let detail {
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:16) { secondaryActions }
                        VStack(alignment:.leading,spacing:12) { secondaryActions }
                    }
                    if !detail.description.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Label(L10n.text("Description"), systemImage: "text.alignleft").font(.title3.bold())
                            Text(detail.description).lineSpacing(6).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(24).libraryPanel()
                    }
                }
            }.padding(isPhone ? 16:28).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(LibraryStyle.background)
        .accessibilityIdentifier("bookDetail")
        .fullScreenCover(item: $readingPDF, onDismiss: { Task { await loadActivity() } }) { file in
            LibraryPDFReader(file: file.url, title: book.title, annotationContext: model.handwritingContext(book))
        }
        .fullScreenCover(item: $readingEPUB, onDismiss: { Task { await loadActivity() } }) { file in
            LibraryEPUBReader(file: file.url, context: model.handwritingContext(book))
        }
        .onChange(of: preparedEPUB) { _, file in
            if openEPUBWhenReady, let file { openEPUBWhenReady = false; readingEPUB = PDFReadingFile(url: file) }
        }
        .sheet(isPresented: $showFormats) {
            NavigationStack {
                if let detail { formats(detail) }
            }.tint(LibraryStyle.accent).preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showConversion) {
            CloudConversionSheet(model: model, book: book, pencil: convertForPencil) {
                Task {
                    do {
                        detail = try await model.detail(for: book, refresh: true)
                        if convertForPencil, let format = detail?.formats.first(where: { $0.name.uppercased() == "PDF" }) {
                            if let preparedPDF { readingPDF = PDFReadingFile(url: preparedPDF) }
                            else { openPDFWhenReady = true; model.download(book: book, format: format) }
                        }
                    } catch { errorMessage = error.localizedDescription }
                }
            }
        }
        .onChange(of: preparedPDF) { _, file in
            if openPDFWhenReady, let file {
                openPDFWhenReady = false
                readingPDF = PDFReadingFile(url: file)
            }
        }
        .onChange(of:scenePhase) { _, phase in
            Task { await model.recordAccess(book);if phase == .active {await loadActivity()} }
        }
        .onDisappear { Task {await model.recordAccess(book);await model.load()} }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(L10n.text("Book details")).navigationBarTitleDisplayMode(.inline)
        .task(id: book.id) {
            await model.recordAccess(book)
            detail = nil
            selectedFormatName = UserDefaults.standard.string(forKey:formatPreferenceKey)
            errorMessage = nil
            async let state: () = model.loadFavorite(book)
            await load()
            await loadActivity()
            await state
        }
    }

    @ViewBuilder private var secondaryActions: some View {
                    Button(L10n.text("Pencil handwriting"), systemImage: "pencil.tip") {
                        if let format = detail?.formats.first(where: { $0.name.uppercased() == "PDF" }) {
                            openPDFWhenReady = true
                            if let preparedPDF { readingPDF = PDFReadingFile(url: preparedPDF); openPDFWhenReady = false }
                            else { model.download(book: book, format: format) }
                        } else { convertForPencil = true; showConversion = true }
                    }.buttonStyle(.bordered).accessibilityIdentifier("readAndAnnotate")
                    Menu {
                        Button(L10n.text("Other formats"),systemImage:"doc.on.doc") { showFormats=true }
                        Button(L10n.text("Convert format"),systemImage:"arrow.triangle.2.circlepath") {
                            convertForPencil=false;showConversion=true
                        }.accessibilityIdentifier("convertBook")
                        if let format=primaryFormat {
                            if case .saved(let file)=model.downloadState(book:book,format:format.name) {
                                ShareLink(item:file) { Label(L10n.text("Export file"),systemImage:"square.and.arrow.up") }
                                Button(L10n.text("Remove from this iPad"),systemImage:"trash",role:.destructive) {
                                    model.removeDownload(book:book,format:format.name)
                                }
                            } else {
                                Button(L10n.text("Make available offline"),systemImage:"arrow.down.circle") { model.download(book:book,format:format) }
                            }
                        }
                    } label: { Label(L10n.text("More actions"),systemImage:"ellipsis") }
                    .buttonStyle(.bordered).accessibilityIdentifier("bookMoreActions")
    }

    private var formatPreferenceKey: String { "preferred-reading-format-v1|"+ReadingProgressSync.recentKey(model.handwritingContext(book)) }
    private var primaryFormat: LibraryFormat? {
        guard let detail else { return nil }
        if let selectedFormatName,let format=detail.formats.first(where:{$0.name.uppercased() == selectedFormatName}) {return format}
        if let activity, let format=detail.formats.first(where: { $0.name.uppercased() == activity.format }) { return format }
        return detail.formats.first(where: { $0.name.uppercased() == "PDF" }) ?? detail.formats.first(where: { $0.name.uppercased() == "EPUB" })
    }
    private var preparingReader: Bool {
        guard openPDFWhenReady || openEPUBWhenReady, let format=primaryFormat else { return false }
        if case .downloading = model.downloadState(book:book,format:format.name) { return true }
        return false
    }
    private var primaryActivity: ReadingSnapshot? { activity?.format == primaryFormat?.name.uppercased() ? activity : nil }
    private var continueReading: some View {
        VStack(alignment:.leading,spacing:10) {
            Button {
                guard let format=primaryFormat else { return }
                let pdf=format.name.uppercased() == "PDF"
                if case .saved(let file)=model.downloadState(book:book,format:format.name) {
                    if pdf { readingPDF=PDFReadingFile(url:file) } else { readingEPUB=PDFReadingFile(url:file) }
                } else {
                    openPDFWhenReady=pdf;openEPUBWhenReady = !pdf
                    model.download(book:book,format:format)
                }
            } label: {
                VStack(alignment:.leading,spacing:14) {
                    HStack { Image(systemName:"book.fill").font(.title);Spacer();Image(systemName:"arrow.right").font(.title3) }
                    Text(L10n.text(preparingReader ? "Preparing to read..." : primaryActivity == nil ? "Start reading" : "Continue reading"))
                        .font(.title2.bold()).fixedSize(horizontal:false,vertical:true)
                    if let format=primaryFormat {
                        HStack { Text(format.name.uppercased()).font(.headline);Spacer();if let progress=primaryActivity?.progress { Text(progress,format:.percent.precision(.fractionLength(0))).monospacedDigit() } }
                    }
                    if let progress=primaryActivity?.progress { ProgressView(value:progress).tint(.white) }
                    if let locator=primaryActivity?.locator, let page=locator.page, let count=locator.page_count {
                        Text(L10n.format("Page %lld of %lld",Int64(page+1),Int64(count))).font(.caption)
                    }
                    if let timestamp=primaryActivity?.updated_at { HStack { Text(L10n.text("Last read"));Text(Date(timeIntervalSince1970:timestamp),style:.relative) }.font(.caption).opacity(0.85) }
                }.foregroundStyle(.white).padding(22).frame(maxWidth:.infinity,minHeight:isPhone ? 150:180,alignment:.leading)
                    .background(LibraryStyle.accent.gradient,in:RoundedRectangle(cornerRadius:18))
            }.buttonStyle(.plain).disabled(primaryFormat == nil || preparingReader).accessibilityIdentifier("continueReading")
            if let format=primaryFormat {
                HStack(spacing:6) {
                    if case .saved = model.downloadState(book:book,format:format.name) {
                        Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)
                        Text(L10n.text("Available offline"))
                    } else { Image(systemName:"doc.text");formatSize(format) }
                    Spacer(minLength:8)
                    Button {showFormats=true} label: { Image(systemName:"chevron.down").padding(4) }
                        .accessibilityLabel(L10n.text("Other formats")).accessibilityIdentifier("chooseReadingFormat")
                }.font(.caption).foregroundStyle(.secondary)
                if case .downloading(let progress)=model.downloadState(book:book,format:format.name) {
                    HStack {
                        ProgressView()
                        Text(ByteCountFormatter.string(fromByteCount:progress.received,countStyle:.file)).font(.caption)
                        Spacer()
                        Button(L10n.text("Cancel")) {openPDFWhenReady=false;openEPUBWhenReady=false;model.cancelDownload(book:book,format:format.name)}
                    }
                }
                if case .failed(let message)=model.downloadState(book:book,format:format.name) {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
            if let activityError { Text(activityError).font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private func loadActivity() async {
        let context=model.handwritingContext(book)
        let store=ReadingLocalStore(), key=ReadingProgressSync.recentKey(context)
        let cached=store.recent(key:key)
        if activity == nil { activity=cached }
        do {
            let summary=try await model.conversionClient.readingSummary(bookID:book.id)
            guard summary.book_uuid.lowercased() == book.uuid.lowercased() else { throw LibraryReadError.invalidResponse }
            try Task.checkCancellation()
            if let cached {
                let local=store.load(key:key+"|"+cached.format+"|"+cached.file_version)
                activity=(local.draft != nil || local.pending != nil) ? cached : summary.latest
            } else { activity=summary.latest }
            activityError=nil
        } catch {
            if !Task.isCancelled { activityError=L10n.text("Cloud progress unavailable. This device keeps your position.") }
        }
    }

    /// 返回书名、作者与真实元数据，不添加尚未实现的阅读或编辑按钮。
    private var metadata: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("IN YOUR LIBRARY")).font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(LibraryStyle.accent)
            Text(book.title).font(.system(isPhone ? .title2:.largeTitle, design: .serif).weight(.semibold))
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("detailTitle")
            Text(book.authors).font(.title3).foregroundStyle(.secondary)
            AnnotationSyncBadge(context:model.handwritingContext(book))
            LibraryCategoryPicker(book:book,client:model.conversionClient,changed: {
                await model.synchronizeMetadata(force:true);await model.loadCategories();await model.load()
            },cached:{await model.cachedAssignment(book)})
            if let favorite = model.favorites[book.id] {
                Button(L10n.text(favorite ? "Remove favorite" : "Add favorite"), systemImage: favorite ? "heart.fill" : "heart") {
                    Task { await model.toggleFavorite(book) }
                }.buttonStyle(.bordered).disabled(model.favoriteBusy.contains(book.id))
                    .accessibilityIdentifier("toggleFavorite")
            } else if model.favoriteBusy.contains(book.id) {
                ProgressView(L10n.text("Loading favorite status..."))
            } else {
                Button(L10n.text("Retry favorite status")) { Task { await model.loadFavorite(book) } }
            }
            if let error = model.favoriteError[book.id] {
                Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("favoriteError")
            }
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

    /// Alternate files and their maintenance actions are secondary to the current reading format.
    private func formats(_ detail: LibraryBookDetail) -> some View {
        List {
            ForEach(detail.formats.sorted { $0.name < $1.name }) { format in
                Section {
                    if ["PDF","EPUB"].contains(format.name.uppercased()) {
                        Button {
                            selectedFormatName=format.name.uppercased()
                            UserDefaults.standard.set(selectedFormatName,forKey:formatPreferenceKey)
                            openPDFWhenReady=false;openEPUBWhenReady=false;showFormats=false
                        } label: {
                            HStack(spacing:12) {
                                Image(systemName:format.name.uppercased() == "PDF" ? "doc.richtext":"book")
                                VStack(alignment:.leading,spacing:4) {
                                    Text(format.name.uppercased()).font(.headline)
                                    formatSize(format).font(.caption)
                                }
                                Spacer()
                                if primaryFormat?.name.uppercased() == format.name.uppercased() {
                                    Image(systemName:"checkmark.circle.fill")
                                } else { Text(L10n.text("Use this format")).font(.subheadline) }
                            }.padding(.vertical,4)
                        }.buttonStyle(.plain).accessibilityIdentifier("chooseFormat-\(format.name)")
                    } else {
                        HStack {Text(format.name).font(.headline);Spacer();formatSize(format)}
                    }
                    downloadControls(format)
                }
            }
            if detail.formats.isEmpty {Text(L10n.text("No files available"))}
        }
        .navigationTitle(L10n.text("Other formats")).navigationBarTitleDisplayMode(.inline)
        .toolbar { Button(L10n.text("Done")) {showFormats=false} }
    }

    private var preparedEPUB: URL? {
        if case .saved(let file) = model.downloadState(book: book, format: "EPUB") { return file }
        return nil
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
            if format.name.uppercased() == "EPUB" {
                Button(L10n.text("Read EPUB and highlight"), systemImage: "highlighter") {
                    openEPUBWhenReady = true; model.download(book: book, format: format)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("read-EPUB")
            }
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
                    if format.name.uppercased() == "EPUB" { openEPUBWhenReady = false }
                    model.cancelDownload(book: book, format: format.name)
                }
                    .accessibilityIdentifier("cancelDownload-\(format.name)")
            }
        case .saved(let file):
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.text("Available offline"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).accessibilityIdentifier("downloaded-\(format.name)")
                if format.name.uppercased() == "EPUB" {
                    Button(L10n.text("Read EPUB and highlight"), systemImage: "highlighter") { readingEPUB = PDFReadingFile(url: file) }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("read-EPUB")
                }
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


/// Cloud jobs survive closing this sheet; request identifiers survive uncertain network replies.
private struct CloudConversionSheet: View {
    @ObservedObject var model: LibraryModel
    let book: LibraryBook?
    let pencil: Bool
    let onReady: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var capability: ConversionCapability?
    @State private var queue: ConversionQueue?
    @State private var source = "EPUB"
    @State private var target = "PDF"
    @State private var errorMessage: String?
    @State private var submitting = false
    @State private var selectedJob: String?
    @State private var ready = false

    var body: some View {
        NavigationStack {
            Form {
                if let book {
                    Section(book.title) {
                        if pencil { Text(capability?.formats.contains("PDF") == true ? L10n.text("PDF is ready for reading and annotation.") : L10n.text("Apple Pencil requires PDF. Convert in the cloud to continue; the original EPUB is kept.")) }
                        if let capability {
                            Picker(L10n.text("From"), selection: $source) {
                                ForEach(capability.sources, id: \.self) { Text($0).tag($0) }
                            }.disabled(pencil)
                            Picker(L10n.text("To"), selection: $target) {
                                ForEach(capability.targets, id: \.self) { Text($0).tag($0) }
                            }.disabled(pencil)
                            Text(L10n.text("A completed PDF becomes the preferred reading format. Originals are retained."))
                                .font(.footnote).foregroundStyle(.secondary)
                            if !pencil || capability.formats.contains("PDF") == false {
                            Button(L10n.text("Start cloud conversion")) { Task { await submit(book) } }
                                .disabled(!capability.can_convert || submitting || source == target || (pencil && !capability.sources.contains("EPUB")))
                                .accessibilityIdentifier("startCloudConversion")
                            }
                            if !capability.can_convert { Text(L10n.text("Cloud conversion is unavailable on this server.")) }
                        } else { ProgressView() }
                        if ready {
                            Button(pencil ? L10n.text("Read and annotate") : L10n.text("Done")) {
                                dismiss(); onReady()
                            }.accessibilityIdentifier("conversionReady")
                        }
                    }
                }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
                Section(L10n.text("Cloud queue")) {
                    if let queue {
                        Text(L10n.format("%lld queued · %lld running", Int64(queue.queue.queued), Int64(queue.queue.running)))
                        if queue.jobs.isEmpty { Text(L10n.text("No conversion jobs")) }
                        ForEach(queue.jobs) { job in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(job.title).font(.headline)
                                Text("\(job.source) → \(job.target) · \(job.statusText)")
                                if job.isActive { ProgressView(value: job.progress) }
                                if job.status == .failed { Text(L10n.text("Conversion failed. You can submit a new conversion.")) .foregroundStyle(.red) }
                            }.accessibilityIdentifier("conversion-\(job.id)")
                        }
                    } else { ProgressView() }
                }
            }
            .navigationTitle(L10n.text("Cloud conversions"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss(); if ready { onReady() } } } }
            .task {
                while !Task.isCancelled {
                    await refresh()
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
    }

    private func pendingKey(_ book: LibraryBook) -> String {
        "conversion.request|" + model.conversionScope + "|\(book.id)|\(source)|\(target)"
    }
    private func submit(_ book: LibraryBook) async {
        submitting = true; errorMessage = nil; ready = false
        defer { submitting = false }
        let key = pendingKey(book)
        let requestID = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        UserDefaults.standard.set(requestID.uuidString, forKey: key)
        do {
            let job = try await model.conversionClient.convert(bookID: book.id, request: ConversionRequest(requestID: requestID, source: source, target: target))
            selectedJob = job.id
            if !job.isActive { UserDefaults.standard.removeObject(forKey: key) }
            ready = job.status == .completed
            await refresh()
        } catch { errorMessage = error.localizedDescription }
    }
    private func refresh() async {
        do {
            if let book {
                let value = try await model.conversionClient.conversionCapability(bookID: book.id)
                capability = value
                if pencil, value.formats.contains("PDF") { ready = true }
                if !pencil, !value.sources.contains(source) { source = value.sources.first ?? "" }
            }
            let value = try await model.conversionClient.conversionQueue()
            try Task.checkCancellation()
            queue = value
            if let book, let job = value.jobs.first(where: { $0.id == selectedJob }) {
                ready = job.status == .completed
                if !job.isActive { UserDefaults.standard.removeObject(forKey: pendingKey(book)) }
            }
        } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
    }
}

#if DEBUG
@MainActor
enum CloudConversionDeviceCheck {
    static func run(client: LibraryClient, account: LibraryAccount) async {
        let manager = FileManager.default
        let root = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("cloud-followup-check")
        var checks: [String: Bool] = [:]
        var report: [String: Any] = [:]
        var host: UIViewController?
        defer { host?.dismiss(animated: false) }
        func save() { report["checks"] = checks; try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys]).write(to: root.appendingPathComponent("report.json")) }
        func capture(_ name: String) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first, let window = scene.windows.first(where: { $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try? image.pngData()?.write(to: root.appendingPathComponent(name))
        }
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let book = try await client.books(query: "Pride and Prejudice", limit: 10).rows.first(where: { $0.id == 171 })!
            let offline = OfflineLibraryModel()
            let model = LibraryModel(client: client, account: account, offline: offline, onExpired: {})
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first, let parent = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
            let controller = UIHostingController(rootView: CloudConversionSheet(model: model, book: book, pencil: true, onReady: {}))
            controller.overrideUserInterfaceStyle = .dark
            parent.present(controller, animated: false); host = controller
            try await Task.sleep(for: .seconds(3)); capture("ipad-cloud-queue.png")
            let metadata = try await client.annotationDocument(bookID: 171)
            let version = metadata.file_version
            let pencilBefore = try await client.annotationPage(bookID: 171, version: version, page: 0)
            let original = try await client.webAnnotationPage(bookID: 171, version: version, page: 0)
            let item = PDFWebItem(id: UUID(), kind: "highlight", rects: [[45,70,160,18]], text: "Desktop annotation interoperability check")
            let note = PDFWebItem(id: UUID(), kind: "note", rects: [[220,70,1,1]], text: "电脑端批注同步验证")
            let upload = PDFWebUpload(baseRevision: original.revision, mutationID: UUID(), items: original.items + [item,note])
            let saved = try await client.saveWebAnnotation(bookID: 171, version: version, page: 0, upload: upload)
            let replay = try await client.saveWebAnnotation(bookID: 171, version: version, page: 0, upload: upload)
            checks["web.idempotent"] = saved.revision == replay.revision
            checks["web.saved"] = saved.items.contains(where: { $0.id == item.id })
            let pencilAfter = try await client.annotationPage(bookID: 171, version: version, page: 0)
            checks["web.pencilUnchanged"] = pencilBefore.revision == pencilAfter.revision && pencilBefore.drawing == pencilAfter.drawing
            controller.dismiss(animated: false)
            let downloaded = try await client.download(book: book, format: "PDF") { _ in }
            defer { try? manager.removeItem(at: downloaded) }
            let pdfFile = root.appendingPathComponent("converted.pdf")
            try? manager.removeItem(at: pdfFile); try manager.copyItem(at: downloaded, to: pdfFile)
            guard let document = PDFDocument(url: pdfFile) else { throw PDFAnnotationError.invalidResponse }
            let context = PDFAnnotationContext(book: book, server: account.server, username: account.username, client: client)
            let handwriting = PDFHandwritingModel(document: document, file: pdfFile, context: context)
            await handwriting.start()
            checks["web.nativeReadback"] = handwriting.webPages[0]?.items.contains(where: { $0.id == item.id }) == true
            let offlineContext = PDFAnnotationContext(book: book, server: account.server, username: account.username, client: nil)
            let offlineModel = PDFHandwritingModel(document: document, file: pdfFile, context: offlineContext)
            await offlineModel.start()
            checks["web.offlinePersistence"] = offlineModel.webPages[0]?.items.contains(where: { $0.id == item.id }) == true
            let qaSuite = "LibraryPad.cloud-preview." + UUID().uuidString
            let qaDefaults = UserDefaults(suiteName: qaSuite)!
            defer { qaDefaults.removePersistentDomain(forName: qaSuite) }
            let reading = PDFReadingController(store: PDFReadingStateStore(defaults: qaDefaults))
            await reading.prepare(file: pdfFile, context: context, pageCount: document.pageCount)
            reading.layout = .pages; reading.fit = .page
            let reader = UIHostingController(rootView: LibraryPDFReader(file: pdfFile, title: book.title, annotationContext: context, annotationModel: handwriting, readingController: reading))
            reader.modalPresentationStyle = .fullScreen; reader.overrideUserInterfaceStyle = .dark
            parent.present(reader, animated: false); host = reader
            try await Task.sleep(for: .seconds(2))
            func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
            let overlays = descendants(reader.view).compactMap { $0 as? HandwritingPageOverlay }
            report["overlayInfo"] = overlays.map { ["page": $0.canvas.tag, "shapes": $0.webLayer.layer.sublayers?.count ?? 0, "frame": String(describing: $0.webLayer.frame), "hidden": $0.isHidden] as [String: Any] }
            checks["web.nativeLayersRendered"] = overlays.contains { ($0.webLayer.layer.sublayers?.count ?? 0) >= 2 }
            capture("ipad-shared-annotations.png")
            // Remove only this test object, using CAS so a concurrent edit is never replaced.
            let restored = try await client.saveWebAnnotation(bookID: 171, version: version, page: 0, upload: PDFWebUpload(baseRevision: saved.revision, mutationID: UUID(), items: original.items))
            checks["web.testObjectRemoved"] = !restored.items.contains(where: { $0.id == item.id })
            await handwriting.synchronize()
            report["passed"] = checks.values.allSatisfy { $0 }; save()
        } catch { report["error"] = error.localizedDescription; save() }
    }
}
#endif
