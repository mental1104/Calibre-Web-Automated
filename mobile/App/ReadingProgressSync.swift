import SwiftUI
import CryptoKit
import LibraryConnection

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
    static func recentKey(_ context: PDFAnnotationContext) -> String {
        SHA256.hash(data:Data((context.server.absoluteString+"\n"+context.username+"\n"+context.book.uuid).utf8)).map { String(format:"%02x",$0) }.joined()
    }
    private var key: String { Self.recentKey(context)+"|"+format+"|"+version }
    var locator: ReadingLocator? { state.draft?.locator ?? state.pending?.locator ?? state.snapshot?.locator }
    init(context: PDFAnnotationContext, format: String, version: String, store: ReadingLocalStore = ReadingLocalStore()) {
        self.context=context;self.format=format;self.version=version;self.store=store
    }
    func start(fallback: ReadingLocator?) async -> ReadingLocator? {
        state=store.load(key:key)
        if let client=context.client {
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
    private func check(_ value: ReadingSnapshot) throws {
        guard value.book_uuid.lowercased() == context.book.uuid.lowercased(), value.format == format,
              value.file_version == version else { throw ReadingSyncError.differentFile }
    }
    func record(_ locator: ReadingLocator, progress: Double?, opened: Bool=false) {
        guard locator.isValid(format:format), progress.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { return }
        let draft=ReadingDraft(locator:locator,progress:progress)
        if !opened, state.draft == draft || (state.draft == nil && state.snapshot?.locator == locator && state.snapshot?.progress == progress) { return }
        state.draft=draft;persist()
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
    func finish() { scheduled?.cancel();Task { await flush() } }
}

struct ReadingSyncBanner: View {
    @ObservedObject var sync: ReadingProgressSync
    var body: some View {
        if let message=sync.message {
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
