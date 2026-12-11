import SwiftUI
import CryptoKit
import LibraryConnection
import UIKit
import PDFKit
import Network

@MainActor
final class ReadingProgressSync: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var conflict: ReadingSnapshot?
    @Published private(set) var syncing=false
    var restore: ((ReadingLocator)->Void)?
    let context: PDFAnnotationContext
    let format: String
    let version: String
    private let store: ReadingLocalStore
    private var state=ReadingLocalState()
    private var scheduled: Task<Void,Never>?
    private var restoredLocal=false
    private var hydrating=false
    private var openingLocation:ReadingLocator?
    private var localGeneration=0
    static func recentKey(_ context: PDFAnnotationContext) -> String {
        SHA256.hash(data:Data((context.server.absoluteString+"\n"+context.username+"\n"+context.book.uuid).utf8)).map { String(format:"%02x",$0) }.joined()
    }
    private var key: String { Self.recentKey(context)+"|"+format+"|"+version }
    var locator: ReadingLocator? { state.draft?.locator ?? state.pending?.locator ?? state.snapshot?.locator }
    /// Routine autosave is silent; only messages requiring a decision or retry belong over the page.
    var bannerMessage: String? {
        guard let message, message != L10n.text("Saved on this device · waiting to sync") else { return nil }
        return message
    }
    #if DEBUG
    func messageForViewportCheck(_ value: String?) { message=value }
    #endif
    init(context: PDFAnnotationContext, format: String, version: String, store: ReadingLocalStore = ReadingLocalStore()) {
        self.context=context;self.format=format;self.version=version;self.store=store
    }
    func start(fallback: ReadingLocator?) async -> ReadingLocator? {
        if !restoredLocal {state=store.load(key:key);restoredLocal=true}
        if let client=context.client {
            // 访问记录失败不能阻止既有阅读位置的下载和冲突恢复。
            do {try await client.recordBookAccess(context.book)}
            catch {message=error.localizedDescription}
            do {
                let remote=try await client.readingPosition(bookID:context.book.id,format:format)
                try check(remote)
                if state.pending != nil || state.draft != nil {
                    await flush()
                    if conflict == nil && state.pending == nil && state.draft == nil && remote.revision > (state.snapshot?.revision ?? 0) { state.snapshot=remote }
                } else { state.snapshot=remote }
                persist()
            } catch { message=error.localizedDescription }
        } else { message=L10n.text("Saved on this device · waiting to sync") }
        return locator ?? fallback
    }
    /// Return the local position immediately. Cloud hydration never gates opening a downloaded book.
    func openLocally(fallback:ReadingLocator?) -> ReadingLocator? {
        if !restoredLocal {state=store.load(key:key);restoredLocal=true}
        let initial=locator ?? fallback,generation=localGeneration
        openingLocation=initial;hydrating=true
        Task { [weak self] in
            guard let self else{return}
            let anchor=await self.start(fallback:fallback)
            self.hydrating=false
            if self.localGeneration==generation,let position=anchor ?? self.openingLocation,self.conflict==nil {
                self.restore?(position)
                self.record(position,progress:self.state.snapshot?.progress,opened:true)
            }
        }
        return initial
    }
    private func check(_ value: ReadingSnapshot) throws {
        guard value.book_uuid.lowercased() == context.book.uuid.lowercased(), value.format == format,
              value.file_version == version else { throw ReadingSyncError.differentFile }
    }
    func record(_ locator: ReadingLocator, progress: Double?, opened: Bool=false) {
        guard locator.isValid(format:format), progress.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { return }
        if hydrating {
            if opened {if openingLocation==nil{openingLocation=locator};return}
            if let openingLocation,locator==openingLocation {return}
            if let initial=openingLocation,format=="PDF",locator.page==initial.page,
               abs((locator.x ?? 0)-(initial.x ?? 0))<0.02,abs((locator.y ?? 0)-(initial.y ?? 0))<0.02{return}
        }
        let draft=ReadingDraft(locator:locator,progress:progress)
        if !opened, state.draft == draft || (state.draft == nil && state.snapshot?.locator == locator && state.snapshot?.progress == progress) { return }
        state.draft=draft;persist()
        localGeneration += 1
        if conflict == nil { message=L10n.text("Saved on this device · waiting to sync") }
        scheduled?.cancel()
        scheduled=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(3));try Task.checkCancellation();await self?.flush() } catch {}
        }
    }
    private func persist() {
        store.save(state,key:key)
        if let locator, let draft=state.draft ?? state.pending?.draft {
            store.saveRecent(.init(bookUUID:context.book.uuid,format:format,version:version,revision:max(1,state.snapshot?.revision ?? 0),locator:locator,progress:draft.progress,updatedAt:Date().timeIntervalSince1970),key:Self.recentKey(context))
        } else if let snapshot=state.snapshot, snapshot.revision>0 {
            store.saveRecent(snapshot,key:Self.recentKey(context))
        }
    }
    func flush() async {
        guard !syncing, conflict == nil, let client=context.client else { return }
        syncing=true;defer { syncing=false }
        do {
            while state.pending != nil || state.draft != nil {
                if state.pending == nil, let draft=state.draft {
                    state.pending=ReadingUpload(version:version,baseRevision:state.snapshot?.revision ?? 0,draft:draft);persist()
                }
                guard let pending=state.pending else { break }
                let saved=try await client.saveReadingPosition(bookID:context.book.id,format:format,upload:pending)
                try check(saved)
                state.snapshot=saved;state.pending=nil
                if state.draft == pending.draft { state.draft=nil }
                persist()
            }
            message=nil
        } catch ReadingSyncError.conflict(let remote) {
            do { try check(remote);conflict=remote;message=L10n.text("Reading position changed on another device.") }
            catch { message=error.localizedDescription }
        } catch { message=error.localizedDescription }
    }
    func useCloud() {
        guard let remote=conflict else { return }
        state.snapshot=remote;state.pending=nil;state.draft=nil;conflict=nil;message=nil;persist()
        if let locator=remote.locator { restore?(locator) }
    }
    func keepHere() async {
        guard let remote=conflict else { return }
        let latest=state.draft ?? state.pending?.draft
        state.snapshot=remote;state.pending=nil;state.draft=latest;conflict=nil;persist();await flush()
    }
    /// 结束或挂起阅读时独立更新访问时间；位置没变化时也上报，不影响进度冲突处理。
    func finish() {
        scheduled?.cancel()
        Task {
            if let client=context.client {
                do {try await client.recordBookAccess(context.book)}
                catch {message=error.localizedDescription}
            }
            await flush()
        }
    }
}

struct ReadingSyncBanner: View {
    @ObservedObject var sync: ReadingProgressSync
    var body: some View {
        if let message=sync.bannerMessage {
            VStack(alignment:.leading,spacing:8) {
                Text(message).font(.caption).foregroundStyle(.secondary)
                if sync.conflict != nil {
                    HStack {
                        Button(L10n.text("Use cloud position")) { sync.useCloud() }
                        Button(L10n.text("Keep this position")) { Task { await sync.keepHere() } }
                    }.font(.caption)
                } else { Button(L10n.text("Retry sync")) { Task { await sync.flush() } }.font(.caption).disabled(sync.syncing) }
            }.padding(10).frame(maxWidth:.infinity,alignment:.leading).background(.thinMaterial)
        }
    }
}

/// 保存可恢复的批注作业与书籍回执；凭据只使用当前内存会话，不写入作业索引。
@MainActor
final class AnnotationSyncCenter: ObservableObject {
    static let shared = AnnotationSyncCenter()
    /// 一个文件版本的恢复线索；不包含密码、Cookie 或批注正文。
    struct Job: Codable {
        let book: LibraryBook
        let server: URL
        let username: String
        let file: URL
        let format: String
        let version: String
    }
    /// 作业与已确认状态一同持久化，重启后不会把进行中的请求误报成功。
    struct Record: Codable { let job: Job; var state: AnnotationSyncState }
    @Published private(set) var records: [String: Record] = [:]
    private var activeVersions: [String:String] = [:]
    private var live: [String: () async -> Bool] = [:]
    private weak var client: LibraryClient?
    private var account: LibraryAccount?
    private var retryTask:Task<Void,Never>?
    private var retryRequested=false
    private var scheduled: Task<Void, Never>?
    private var editingInputs=Set<String>()
    private var leases: [UUID: UIBackgroundTaskIdentifier] = [:]
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "library.annotation-network")

    /// 恢复索引并监听联网、回到前台；单例随进程存在，不延长阅读器对象生命周期。
    private init() {
        activeVersions = UserDefaults.standard.dictionary(forKey:"annotation-active-versions-v1") as? [String:String] ?? [:]
        if let data = UserDefaults.standard.data(forKey: "annotation-sync-records-v1"),
           let saved = try? JSONDecoder().decode([String:Record].self, from:data) {
            records = saved
            for key in records.keys { records[key]?.state.restore() }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied { Task { @MainActor in await self?.retry() } }
        }
        monitor.start(queue:queue)
        NotificationCenter.default.addObserver(forName:UIApplication.didBecomeActiveNotification,object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in await self?.retry() }
        }
    }

    /// 绑定当前登录 account 与 client；仅恢复同账号作业，不复用其他登录身份。
    func connect(account: LibraryAccount, client: LibraryClient) {
        self.account=account;self.client=client
        Task { await retry() }
    }

    /// 注册 context、file、format、version 的恢复线索；retry 使用弱引用返回阅读器是否仍在内存。
    func register(context: PDFAnnotationContext, file: URL, format: String, version: String,
                  retry: @escaping () async -> Bool) -> String {
        let key=ReadingProgressSync.recentKey(context)+"|"+format+"|"+version
        // 同一原件重新下载后可能换路径；保留回执，同时更新恢复所需的本机文件位置。
        records[key]=Record(job:Job(book:context.book,server:context.server,username:context.username,
                                   file:file,format:format,version:version),state:records[key]?.state ?? AnnotationSyncState())
        activeVersions[ReadingProgressSync.recentKey(context)+"|"+format]=version
        live[key]=retry;persist();return key
    }

    /// 原子编码整个小型索引到偏好存储；批注正文仍由对应模型单独落盘。
    private func persist() {
        UserDefaults.standard.set(activeVersions,forKey:"annotation-active-versions-v1")
        if let data=try? JSONEncoder().encode(records) { UserDefaults.standard.set(data,forKey:"annotation-sync-records-v1") }
    }

    /// 标记 key 对应的已落盘编辑；已有冲突仍需显式处理。
    func edited(_ key: String?) { guard let key else{return};editingInputs.remove(key);records[key]?.state.edited();persist() }
    /// 仅更新 key 的输入版本；尚未写入本机时不显示已保存。
    func editing(_ key: String?) {
        guard let key,editingInputs.insert(key).inserted else{return}
        records[key]?.state.editing();persist()
    }
    /// 开始 key 的上传，返回草稿版本；未知作业返回零。
    func begin(_ key: String?) -> UInt64 {
        guard let key else{return 0};let token=records[key]?.state.begin() ?? 0;persist();return token
    }
    /// 以 token 核对确认；pending 表示模型中仍有新草稿，防止旧请求将其标记为成功。
    func acknowledged(_ key: String?, token: UInt64, pending: Bool) {
        guard let key else{return};records[key]?.state.acknowledged(token:token,hasPending:pending);persist()
        if pending { schedule() }
    }
    /// 记录 key 的 error；conflict 为真时停止自动覆盖，其他失败进入前台重试。
    func failed(_ key: String?, error: String, conflict: Bool = false) {
        guard let key else{return};records[key]?.state.failed(error,conflict:conflict);persist()
        if !conflict { schedule() }
    }

    /// 为结束阅读的 operation 申请有限后台时间；系统终止时依赖已落盘队列恢复。
    func finish(_ operation: @escaping () async -> Void) {
        let id=UUID()
        let lease=UIApplication.shared.beginBackgroundTask(withName:"Annotation sync") { [weak self] in
            Task { @MainActor in self?.endLease(id) }
        }
        leases[id]=lease
        Task { await operation();endLease(id) }
    }
    /// 释放 id 的后台时间，过期回调与正常完成只会释放一次。
    private func endLease(_ id: UUID) {
        if let lease=leases.removeValue(forKey:id),lease != .invalid { UIApplication.shared.endBackgroundTask(lease) }
    }
    /// 网络失败后延迟重试；只在前台安排，避免后台无限驻留。
    private func schedule() {
        guard scheduled == nil, UIApplication.shared.applicationState == .active else{return}
        scheduled=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(15));try Task.checkCancellation() } catch{return}
            self?.scheduled=nil;await self?.retry()
        }
    }

    /// 恢复当前账号的未确认作业；阅读器释放后从原文件和本地批注重建短生命周期模型。
    func retry() async {
        if let retryTask {retryRequested=true;await retryTask.value;return}
        let task=Task {
            defer{self.retryTask=nil}
            repeat {self.retryRequested=false;await self.performRetry()} while self.retryRequested
        }
        retryTask=task;await task.value
    }
    private func performRetry() async {
        guard UIApplication.shared.applicationState == .active,let account,let client else{return}
        let pending=records.filter { _,record in record.job.server == account.server && record.job.username == account.username && record.state.phase != .synced && record.state.phase != .conflict }
        for (key,record) in pending {
            if await live[key]?() == true { continue }
            guard FileManager.default.fileExists(atPath:record.job.file.path) else {
                failed(key,error:L10n.text("Local annotation file is unavailable."),conflict:true);continue
            }
            do {
                let file=record.job.file
                let version=try await Task.detached { try PDFHandwritingModel.hashFile(file) }.value
                guard version == record.job.version else { failed(key,error:L10n.text("Annotation file version changed. Local copy kept."),conflict:true);continue }
            } catch { failed(key,error:error.localizedDescription);continue }
            let context=PDFAnnotationContext(book:record.job.book,server:account.server,username:account.username,client:client)
            if record.job.format == "PDF",let document=PDFDocument(url:record.job.file) {
                let model=PDFHandwritingModel(document:document,file:record.job.file,context:context)
                await model.start()
            } else if record.job.format == "EPUB" {
                let model=EPUBReadingModel(file:record.job.file,context:context)
                do { try await model.prepareAnnotations();_=await model.synchronize() }
                catch { failed(key,error:error.localizedDescription) }
            }
        }
    }

    /// 汇总 context 这本书的状态；format 可限制为当前阅读格式，返回最高优先级的真实回执。
    func state(context: PDFAnnotationContext, format: String? = nil) -> AnnotationSyncState? {
        // Status describes the opened file version. Older jobs and their recovery archives remain intact.
        let scope=ReadingProgressSync.recentKey(context)
        let values=records.values.filter { record in
            record.job.server == context.server && record.job.username == context.username && record.job.book.uuid == context.book.uuid &&
            (format == nil || record.job.format == format) &&
            (activeVersions[scope+"|"+record.job.format].map { $0 == record.job.version } ?? true)
        }.map(\.state)
        let rank: [AnnotationSyncState.Phase:Int]=[.conflict:6,.failed:5,.saving:4,.pending:3,.syncing:2,.synced:1]
        return values.sorted { (rank[$0.phase] ?? 0) > (rank[$1.phase] ?? 0) }.first
    }
}

/// 阅读器与书籍卡片复用的状态标记；只有已确认回执才显示已同步和时间。
struct AnnotationSyncBadge: View {
    @ObservedObject private var center=AnnotationSyncCenter.shared
    let context: PDFAnnotationContext
    var format: String? = nil
    /// 显示当前账号这本书的状态；失败可点按重试，冲突保留给阅读器的显式选择。
    var body: some View {
        if let state=center.state(context:context,format:format) {
            Button { Task { await center.retry() } } label: {
                HStack(spacing:5) {
                    if state.phase == .syncing { ProgressView().controlSize(.mini) }
                    else { Image(systemName:state.phase == .synced ? "checkmark.icloud":"icloud.and.arrow.up") }
                    Text(state.message)
                }.font(.caption).foregroundStyle(state.phase == .failed || state.phase == .conflict ? Color.orange:Color.secondary)
            }.buttonStyle(.plain).accessibilityIdentifier("annotationSyncStatus")
                .accessibilityHint(state.detail ?? "")
        }
    }
}
