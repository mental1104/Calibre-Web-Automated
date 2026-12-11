import Foundation
import Combine
import LibraryConnection

/// 一个书籍格式的本地下载状态；已下载文件仍由私有存储目录管理。
enum BookDownloadState {
    case available, downloading(BookDownloadProgress), saved(URL), failed(String)
}

/// 在主线程管理书库分页、搜索与会话失效，异步旧响应不得覆盖较新的搜索结果。
@MainActor
final class LibraryModel: ObservableObject {
    @Published var search = ""
    @Published private(set) var categories: [LibraryCategoryCount] = []
    @Published private(set) var selectedCategory: LibraryCategory = .books
    @Published private(set) var categoryError: String?
    private var categoriesAvailable = false
    private var categoriesLoaded = false
    @Published private(set) var localStatus:String?
    @Published private(set) var lastSynchronized:Date?
    @Published private(set) var isSynchronizing=false
    @Published private(set) var coverGeneration:[Int:Int]=[:]
    private let local:LocalLibraryStore?
    private var indexState:LocalLibraryState?
    private var unsupportedIndex=false
    private var syncTask:Task<Void,Never>?
    private var coverTask:Task<Void,Never>?
    private var lastSyncAttempt:Date?

    private func restoreIndex() async {
        guard let local else{return}
        do {
            indexState=try await local.state()
            if let state=indexState {
                categories=state.categories.categories;categoriesAvailable=true;categoriesLoaded=true;categoryError=nil;lastSynchronized=state.syncedAt
                if !categories.contains(where:{$0.id==selectedCategory}){selectCategory(.books)}
            }
        } catch {localStatus=L10n.text("Could not read the local library index.")}
    }

    /// Full metadata sync is independent from book downloads. Failed syncs preserve the last complete generation.
    func synchronizeMetadata(force:Bool=false) async {
        guard let local,!unsupportedIndex else{return}
        if let running=syncTask {await running.value;if !force || syncTask != nil{return}}
        if !force,let lastSyncAttempt,Date().timeIntervalSince(lastSyncAttempt)<60{return}
        lastSyncAttempt=Date()
        let task=Task { [weak self] in
            guard let self else{return}
            self.isSynchronizing=true;defer{self.isSynchronizing=false;self.syncTask=nil}
            do {
                guard self.client.hasAuthenticatedSession else {
                    NotificationCenter.default.post(name:.libraryReconnectRequested,object:nil)
                    throw URLError(.notConnectedToInternet)
                }
                let snapshot=try await self.client.librarySnapshot()
                try Task.checkCancellation()
                try await local.apply(snapshot)
                for favorites in [true,false] {
                    for mutation in try await local.mutations(favorites:favorites) {
                        if let value=mutation.favorite {try await self.client.setFavorite(book:mutation.book,favorite:value)}
                        else {try await self.client.recordBookAccess(mutation.book)}
                        try await local.acknowledge(mutation)
                    }
                }
                await self.restoreIndex();await self.loadShelves();await self.load()
                self.localStatus=L10n.text("Library stored on this device")
                self.coverTask?.cancel()
                self.coverTask=Task { [weak self] in
                    for request in (try? await local.coversToFetch()) ?? [] {
                        guard let self,!Task.isCancelled else{return}
                        do {
                            let data=try await self.client.cover(bookID:request.book.id)
                            try Task.checkCancellation();try await local.saveCover(request,data:data)
                            self.covers.removeObject(forKey:NSNumber(value:request.book.id));self.coverGeneration[request.book.id,default:0] += 1
                        } catch {if Task.isCancelled{return};break}
                    }
                }
            } catch LibraryReadError.missingBook where self.indexState == nil {
                self.unsupportedIndex=true
            } catch {
                await self.restoreIndex()
                self.localStatus=self.indexState == nil ? L10n.text("Connect once to download the library index.") : L10n.text("Offline · using the saved library index")
                if error as? LibraryReadError == .sessionExpired {NotificationCenter.default.post(name:.libraryReconnectRequested,object:nil)}
            }
        }
        syncTask=task;await task.value
    }
    func cachedAssignment(_ book:LibraryBook) async -> LibraryCategoryAssignment? {
        guard let local,let category=try? await local.category(book) else{return nil}
        return .init(bookID:book.id,category:category,canEdit:false)
    }
    #if DEBUG
    func waitForCoversForCheck() async {await coverTask?.value}
    #endif

    /// 将 book 的进入或退出同步到服务器；失败保留可见错误，会话失效沿用统一处理。
    /// - Parameter book: 当前界面实际打开的书籍快照。
    func recordAccess(_ book: LibraryBook) async {
        if let local,indexState != nil {
            try? await local.noteAccess(book)
            Task {await synchronizeMetadata()}
            return
        }
        do { try await client.recordBookAccess(book) }
        catch { if !handleSession(error) { errorMessage=error.localizedDescription } }
    }

    /// 刷新服务端分类能力；只有旧服务器确实缺少接口时才使用原来的书目接口。
    func loadCategories() async {
        if local != nil,!unsupportedIndex {
            await restoreIndex()
            if indexState == nil {await synchronizeMetadata(force:true);await restoreIndex()}
            if !unsupportedIndex {return}
        }
        do {
            let value=try await client.libraryCategories()
            categories=value.categories;categoriesAvailable=true;categoryError=nil
            if !categories.contains(where:{$0.id == selectedCategory}) { selectCategory(.books) }
        } catch LibraryReadError.missingBook {
            categories=[];categoriesAvailable=false;categoryError=nil
        } catch { if !handleSession(error) { categoryError=error.localizedDescription } }
        categoriesLoaded=categoryError == nil
    }

    /// 选择 category 主分类，清除书架、收藏和旧搜索，防止跨类别响应覆盖。
    func selectCategory(_ category: LibraryCategory) {
        selectedCategory=category;showingFavorites=false;selectedShelf=nil
        shelfGeneration += 1;shelves=[];smartLists=[];shelfError=nil;isLoadingShelves=false
        generation += 1;search="";books=[];total=0;canLoadMore=false;errorMessage=nil
    }
    @Published private(set) var showingFavorites = false
    @Published private(set) var favorites: [Int: Bool] = [:]
    @Published private(set) var favoriteBusy: Set<Int> = []
    @Published private(set) var favoriteError: [Int: String] = [:]

    func selectFavorites() {
        selectShelf(nil)
        showingFavorites = true
        generation += 1
        search = ""; books = []; total = 0; canLoadMore = false; errorMessage = nil
    }

    func loadFavorite(_ book: LibraryBook) async {
        if let local,indexState != nil {favorites[book.id]=try? await local.favorite(book);return}
        guard !favoriteBusy.contains(book.id) else { return }
        favoriteBusy.insert(book.id)
        favoriteError[book.id] = nil
        defer { favoriteBusy.remove(book.id) }
        do { favorites[book.id] = try await client.favorite(bookID: book.id) }
        catch {
            if !Task.isCancelled && !handleSession(error) { favoriteError[book.id] = error.localizedDescription }
        }
    }

    func toggleFavorite(_ book: LibraryBook) async {
        if let local,indexState != nil,let current=favorites[book.id] {
            do {try await local.noteFavorite(book,value:!current);favorites[book.id] = !current;if showingFavorites{await load()};Task{await synchronizeMetadata(force:true)}}
            catch {favoriteError[book.id]=error.localizedDescription}
            return
        }
        guard let current = favorites[book.id], !favoriteBusy.contains(book.id) else { return }
        favoriteBusy.insert(book.id)
        favoriteError[book.id] = nil
        defer { favoriteBusy.remove(book.id) }
        do {
            favorites[book.id] = try await client.setFavorite(bookID: book.id, favorite: !current)
            if showingFavorites { await load() }
        } catch {
            if !Task.isCancelled && !handleSession(error) { favoriteError[book.id] = error.localizedDescription }
        }
    }
    @Published private(set) var selectedShelf: LibraryShelf?
    @Published private(set) var shelves: [LibraryShelf] = []
    @Published private(set) var smartLists: [LibraryShelf] = []
    @Published private(set) var shelfError: String?
    @Published private(set) var isLoadingShelves = false
    var requestKey: String { selectedCategory.rawValue + "\n" + (showingFavorites ? "favorites" : (selectedShelf?.id ?? "all")) + "\n" + search }
    var navigationTitle: String { showingFavorites ? L10n.text("My favorites") : (selectedShelf?.title ?? selectedCategory.title) }
    var countLabel: String { selectedShelf != nil && canLoadMore ? L10n.format("%lld+ books", Int64(total)) : L10n.books(total) }

    /// 切换范围时立即使旧请求失效，防止上一书架响应写进新列表。
    func selectShelf(_ shelf: LibraryShelf?) {
        guard selectedShelf != shelf || showingFavorites else { return }
        showingFavorites = false
        generation += 1
        selectedShelf = shelf
        search = ""
        books = []; total = 0; canLoadMore = false; errorMessage = nil
    }

    /// 书架刷新轮次；切域后使尚未返回的旧请求失效。
    private var shelfGeneration = 0

    /// 按当前域刷新两类书架；域切换或较新请求会使旧响应失效，不串入新域。
    func loadShelves() async {
        if let local,indexState != nil {
            let category=selectedCategory
            do {
                let ordinary=try await local.shelves(category:category,kind:.shelf),smart=try await local.shelves(category:category,kind:.magicshelf)
                guard selectedCategory==category else{return};shelves=ordinary;smartLists=smart;shelfError=nil
            } catch {shelfError=error.localizedDescription}
            return
        }
        shelfGeneration += 1
        let requestGeneration=shelfGeneration,category=selectedCategory
        isLoadingShelves = true
        shelfError = nil
        defer { if shelfGeneration == requestGeneration { isLoadingShelves = false } }
        for kind in [LibraryShelf.Kind.shelf, .magicshelf] {
            do {
                let items = try await client.shelves(kind: kind, category: category)
                try Task.checkCancellation()
                guard shelfGeneration == requestGeneration, selectedCategory == category else { return }
                if kind == .shelf { shelves = items } else { smartLists = items }
            } catch {
                if Task.isCancelled || shelfGeneration != requestGeneration { return }
                if !handleSession(error) { shelfError = error.localizedDescription }
            }
        }
    }

    @Published var selectedBook: LibraryBook?
    @Published private(set) var books: [LibraryBook] = []
    @Published private(set) var total = 0
    @Published private(set) var isLoading = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var errorMessage: String?
    @Published private var downloads: [String: BookDownloadState] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var downloadIDs: [String: UUID] = [:]
    private let downloadStore: BookDownloadStore
    private let offline: OfflineLibraryModel
    private let annotationAccount: LibraryAccount
    func handwritingContext(_ book: LibraryBook) -> PDFAnnotationContext {
        PDFAnnotationContext(book: book, server: annotationAccount.server, username: annotationAccount.username, client: client)
    }
    var conversionClient: LibraryClient { client }
    var conversionScope: String { annotationAccount.server.absoluteString + "|" + annotationAccount.username }
    private let client: LibraryClient
    private let onExpired: () -> Void
    private var generation = 0
    private var currentQuery = ""
    private var nextOffset = 0
    private var failedAppend = false
    private var details: [Int:LibraryBookDetail] = [:]
    private let covers = NSCache<NSNumber, NSData>()

    /// 保存当前会话及失效处理器；封面缓存限制为 32 MB 和 128 张，不写磁盘。
    /// - Parameters:
    ///   - client: 登录成功且由根视图持有的客户端。
    ///   - account: 服务端地址及用户名，用于隔离不同账号的本地下载。
    ///   - offline: 负责本机离线目录与 iCloud 副本的状态对象。
    ///   - onExpired: 认证失效时在主线程调用，清理账号并返回登录页。
    init(client: LibraryClient, account: LibraryAccount, offline: OfflineLibraryModel, onExpired: @escaping () -> Void, index:LocalLibraryStore?=nil) {
        self.client = client
        self.annotationAccount = account
        local=index ?? (try? LocalLibraryStore(file:LocalLibraryStore.location(server:account.server,username:account.username)))
        AnnotationSyncCenter.shared.connect(account:account,client:client)
        self.onExpired = onExpired
        self.offline = offline
        downloadStore = OfflineLibraryModel.store(for: account)
        covers.countLimit = 128
        covers.totalCostLimit = 32 * 1024 * 1024
    }

    /// 重载第一页或追加下一页；每次新搜索生成独立编号，取消或旧请求不改变新状态。
    /// - Parameter append: true 追加当前查询下一页；false 以当前搜索框内容重新查询。
    func load(append: Bool = false) async {
        if append && (isLoading || !canLoadMore || errorMessage != nil) { return }
        if !categoriesLoaded { await loadCategories() }
        if let local,indexState != nil {
            if append && (isLoading || !canLoadMore) { return }
            if !append { generation += 1 }
            let category=selectedCategory,shelf=selectedShelf,favoriteOnly=showingFavorites,query=search.trimmingCharacters(in:.whitespacesAndNewlines),requestGeneration=generation
            let offset=append ? books.count:0
            // 定时刷新保留已加载范围，避免滚动途中缩回第一页；追加期间只允许一个读取。
            let limit=append ? 30:max(30,books.count)
            isLoading=true;failedAppend=append
            defer { if generation == requestGeneration { isLoading=false } }
            do {
                let page=try await local.page(category:category,shelf:shelf,favorites:favoriteOnly,query:query,offset:offset,limit:limit)
                guard generation==requestGeneration,selectedCategory==category,selectedShelf==shelf,showingFavorites==favoriteOnly,search.trimmingCharacters(in:.whitespacesAndNewlines)==query else{return}
                books=(append ? books:[])+page.books;total=page.total;canLoadMore=books.count<total;errorMessage=nil
                await loadShelves()
                if syncTask == nil {Task{await synchronizeMetadata()}}
            } catch {errorMessage=L10n.text("Could not read the local library index.")}
            return
        }
        if local != nil,!unsupportedIndex {errorMessage=localStatus;return}
        if let categoryError { errorMessage=categoryError;return }
        if append && (isLoading || !canLoadMore) { return }
        if !append {
            generation += 1
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            if query != currentQuery {
                books = []
            }
            currentQuery = query
            details.removeAll()
        }
        let requestGeneration = generation
        let offset = append ? nextOffset : 0
        isLoading = true
        errorMessage = nil
        failedAppend = append
        defer { if generation == requestGeneration { isLoading = false } }
        do {
            let rows: [LibraryBook]
            let pageTotal: Int
            let followingOffset: Int
            let more: Bool
            if let shelf = selectedShelf {
                let page = try await client.shelfBooks(shelf, query: currentQuery, offset: offset, category: selectedCategory)
                rows = page.books
                pageTotal = (append ? books.count : 0) + rows.count
                followingOffset = page.nextOffset ?? 0
                more = page.nextOffset != nil
            } else {
                let page: LibraryPage
                if showingFavorites { page=try await client.favoriteBooks(query:currentQuery,offset:offset,category:selectedCategory) }
                else if categoriesAvailable { page=try await client.categoryBooks(selectedCategory,query:currentQuery,offset:offset) }
                else { page=try await client.books(query:currentQuery,offset:offset) }
                rows = page.rows
                pageTotal = page.total
                followingOffset = offset + rows.count
                more = followingOffset < page.total
            }
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            let previous = append ? books : []
            var seen = Set(previous.map(\.id))
            let fresh = rows.filter { seen.insert($0.id).inserted }
            books = previous + fresh
            total = pageTotal
            nextOffset = followingOffset
            canLoadMore = more && (!fresh.isEmpty || selectedShelf != nil)
            if let selectedBook, !books.contains(where: { $0.id == selectedBook.id }) { self.selectedBook = nil }
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            if !handleSession(error) { errorMessage = error.localizedDescription }
        }
    }

    /// visibleBook 进入可见范围时预取后续页；最后十本开始加载，失败后交由显式重试。
    func loadMoreIfNeeded(visibleBook: LibraryBook) async {
        guard canLoadMore,!isLoading,errorMessage == nil,
              let index=books.firstIndex(where:{$0.id == visibleBook.id}),
              index >= max(0,books.count-10) else{return}
        await load(append:true)
    }

    /// 重试上次失败的操作，避免刷新失败后误追加下一页。
    func retry() async { errorMessage=nil;await load(append: failedAppend) }

    /// 读取选中书籍的实际详情；调用者负责取消旧选择对应的任务。
    /// - Parameter book: 当前选中的书目。
    /// - Returns: 由现有 Companion 端点校验后的详情。
    /// - Throws: 网络、权限或协议错误；会话失效同时触发返回登录页。
    func detail(for book: LibraryBook, refresh: Bool = false) async throws -> LibraryBookDetail {
        if let local,indexState != nil {
            if refresh {await synchronizeMetadata(force:true)}
            guard let detail=try await local.detail(book) else {throw LibraryReadError.missingBook}
            return detail
        }
        if !refresh, let cached = details[book.id] { return cached }
        do {
            let detail = try await client.detail(for: book)
            try Task.checkCancellation()
            // Companion 使用既有 OPDS 限流，重复打开同一本书优先复用本次查询内的详情。
            details[book.id] = detail
            return detail
        }
        catch { _ = handleSession(error); throw error }
    }

    /// 从缓存或当前认证会话读取封面，普通图片失败保留占位图。
    /// - Parameter id: 书籍标识。
    /// - Returns: 有效图片字节；图片缺失或网络错误时为 nil。
    func cover(id: Int) async -> Data? {
        if let cached = covers.object(forKey: NSNumber(value: id)) { return cached as Data }
        if let local,indexState != nil {
            if let data=try? await local.cover(id:id) {covers.setObject(data as NSData,forKey:NSNumber(value:id),cost:data.count);return data}
            return nil
        }
        do {
            let data = try await client.cover(bookID: id)
            try Task.checkCancellation()
            covers.setObject(data as NSData, forKey: NSNumber(value: id), cost: data.count)
            return data
        } catch {
            if !Task.isCancelled { _ = handleSession(error) }
            return nil
        }
    }

    /// 读取当前格式的任务状态，或从当前账号目录恢复应用重启前的已下载文件。
    /// - Parameters:
    ///   - book: 当前书目。
    ///   - format: 实际格式名。
    /// - Returns: 任务、错误或持久文件状态。
    func downloadState(book: LibraryBook, format: String) -> BookDownloadState {
        let key = book.uuid + ":" + format.uppercased()
        if let file = downloadStore.file(for: book, format: format) { return .saved(file) }
        if offline.preparing.contains(key) { return .downloading(BookDownloadProgress(received: 0, expected: nil)) }
        if let error = offline.errors[key] { return .failed(error) }
        if let state = downloads[key] {
            if case .saved = state {
                return downloadStore.file(for: book, format: format).map(BookDownloadState.saved) ?? .available
            }
            return state
        }
        if let file = downloadStore.file(for: book, format: format) { return .saved(file) }
        return .available
    }

    /// 启动一个格式的下载；同一格式只允许一个任务，离开详情页后任务仍在书库会话中运行。
    /// - Parameters:
    ///   - book: 正在查看的书目。
    ///   - format: 详情中选择的实际格式。
    func download(book: LibraryBook, format: LibraryFormat) {
        let key = book.uuid + ":" + format.name.uppercased()
        guard downloadTasks[key] == nil else { return }
        if case .saved = downloadState(book: book, format: format.name) { return }
        if let shared = offline.cloud.first(where: { $0.id == key }) {
            // 优先复用其他设备已经准备的成果，不再向 NAS 重复下载同一份书籍。
            offline.prepare(shared)
            return
        }
        let identifier = UUID()
        downloadIDs[key] = identifier
        downloads[key] = .downloading(BookDownloadProgress(received: 0, expected: format.bytes))
        downloadTasks[key] = Task {
            defer { downloadTasks[key] = nil; downloadIDs[key] = nil }
            do {
                let temporary = try await client.download(book: book, format: format.name) { [weak self] progress in
                    Task { @MainActor in
                        // 完成或取消后到达的进度不能覆盖最终状态，也不能复活已结束的任务。
                        guard let self, self.downloadIDs[key] == identifier,
                              case .downloading = self.downloads[key] else { return }
                        self.downloads[key] = .downloading(progress)
                    }
                }
                defer { try? FileManager.default.removeItem(at: temporary) }
                try Task.checkCancellation()
                downloads[key] = .saved(try downloadStore.save(temporary, book: book, format: format.name))
                offline.didSave()
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { downloads[key] = .available }
                else {
                    downloads[key] = .failed(error.localizedDescription)
                    _ = handleSession(error)
                }
            }
        }
    }

    /// 取消一个格式的网络传输；临时文件清理由接收器完成，界面等待任务结束后可重试。
    /// - Parameters:
    ///   - book: 当前书目。
    ///   - format: 正在下载的格式。
    func cancelDownload(book: LibraryBook, format: String) {
        let key = book.uuid + ":" + format.uppercased()
        downloadTasks[key]?.cancel()
        offline.cancelPreparation(key)
    }

    /// 移除当前账号的一份本地格式，操作失败时保留错误提示，不影响服务器书籍。
    /// - Parameters:
    ///   - book: 当前书目。
    ///   - format: 已下载格式。
    func removeDownload(book: LibraryBook, format: String) {
        let key = book.uuid + ":" + format.uppercased()
        do {
            try downloadStore.remove(book: book, format: format)
            downloads[key] = .available
            offline.refresh()
        } catch { downloads[key] = .failed(L10n.text("Could not remove the local file. Please try again.")) }
    }

    /// 只对认证失效执行退出，清空所有用户级缓存和旧请求编号。
    /// - Parameter error: 当前异步操作返回的错误。
    /// - Returns: 已处理会话失效时为 true，其余错误为 false。
    private func handleSession(_ error: Error) -> Bool {
        guard error as? LibraryReadError == .sessionExpired else { return false }
        if indexState != nil {NotificationCenter.default.post(name:.libraryReconnectRequested,object:nil);return true}
        generation += 1
        covers.removeAllObjects()
        details.removeAll()
        onExpired()
        return true
    }
}
