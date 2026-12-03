import Foundation

/// 跨 PDF、EPUB 共用的批注同步回执；只有云端确认且无新草稿时才允许变为 synced。
public struct AnnotationSyncState: Codable, Equatable, Sendable {
    /// 可见同步阶段；失败与冲突分别表示可重试和需要显式选择。
    public enum Phase: String, Codable, Hashable, Sendable { case saving, pending, syncing, synced, failed, conflict }
    public private(set) var phase: Phase
    public private(set) var generation: UInt64
    public private(set) var lastSyncedAt: Date?
    public private(set) var detail: String?

    /// 初始化本地待传回执，不虚构此前已经同步；没有网络副作用。
    public init() { phase = .pending; generation = 0; lastSyncedAt = nil; detail = nil }

    /// 记录一次已经持久化的编辑，递增版本；已有冲突继续等待显式处理。
    public mutating func edited() {
        generation &+= 1
        if phase != .conflict { phase = .pending; detail = nil }
    }
    /// 输入已改变但尚未完成落盘时撤销已同步提示，避免停笔防抖期间显示旧确认。
    public mutating func editing() { generation &+= 1;if phase != .conflict { phase = .saving;detail=nil } }

    /// 开始网络交换，返回本次观察的草稿版本供确认时比较；保留上次成功时间。
    public mutating func begin() -> UInt64 { phase = .syncing; detail = nil; return generation }

    /// 处理云端确认；token 为 begin 返回值，hasPending 表示仍有持久草稿，date 为确认时刻。
    public mutating func acknowledged(token: UInt64, hasPending: Bool, at date: Date = Date()) {
        if token != generation || hasPending { phase = .pending }
        else { phase = .synced; lastSyncedAt = date }
        detail = nil
    }

    /// 记录 error 描述；conflict 为真时停止自动覆盖，保留本地待传内容和历史确认时间。
    public mutating func failed(_ error: String, conflict: Bool = false) {
        phase = conflict ? .conflict : .failed; detail = error
    }

    /// 进程中断后将未完成的网络交换恢复为待传；不把磁盘上的 syncing 当成成功。
    public mutating func restore() { if phase == .syncing { phase = .pending };if phase == .saving { phase = .failed;detail="Local save was interrupted" } }

    /// 当前阶段的本地化文案；只有已确认状态附带最后成功时间。
    public var message: String {
        switch phase {
        case .saving:return L10n.text("Saving annotations locally…")
        case .pending:return L10n.text("Annotations saved locally · pending upload")
        case .syncing:return L10n.text("Syncing annotations…")
        case .failed:return L10n.text("Annotation sync failed · tap to retry")
        case .conflict:return L10n.text("Annotation conflict · local copy kept")
        case .synced:return L10n.text("Annotations synced")+(lastSyncedAt.map { " · "+$0.formatted(date:.omitted,time:.shortened) } ?? "")
        }
    }
}
