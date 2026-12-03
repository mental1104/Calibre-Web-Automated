import XCTest
@testable import LibraryConnection

/// 覆盖回执最容易误报成功的并发编辑、失败及进程恢复场景。
final class AnnotationSyncStateTests: XCTestCase {
    /// 上传期间新增编辑时，旧确认必须保留待传状态。
    func testOldAcknowledgementDoesNotConfirmNewEdit() {
        var state = AnnotationSyncState(); state.edited()
        let token = state.begin(); state.edited()
        state.acknowledged(token: token, hasPending: false)
        XCTAssertEqual(state.phase, .pending); XCTAssertNil(state.lastSyncedAt)
    }

    /// 确认与当前草稿匹配且没有剩余内容，才允许显示最后同步时间。
    func testAcknowledgementRequiresEmptyQueue() {
        var state = AnnotationSyncState(); state.edited()
        let token = state.begin(); state.acknowledged(token: token, hasPending: true)
        XCTAssertEqual(state.phase, .pending)
        let next = state.begin(); let date = Date(timeIntervalSince1970: 100)
        state.acknowledged(token: next, hasPending: false, at: date)
        XCTAssertEqual(state.phase, .synced); XCTAssertEqual(state.lastSyncedAt, date)
    }

    /// 未确认请求的回执经落盘和重启后必须继续待传，冲突不能被普通编辑清除。
    func testRestartAndConflictKeepUnconfirmedChanges() throws {
        var state = AnnotationSyncState(); _ = state.begin()
        var restored = try JSONDecoder().decode(AnnotationSyncState.self, from: JSONEncoder().encode(state))
        restored.restore(); XCTAssertEqual(restored.phase, .pending)
        restored.failed("revision conflict", conflict: true); restored.edited()
        XCTAssertEqual(restored.phase, .conflict)
        restored.failed("offline"); XCTAssertEqual(restored.phase, .failed)
    }
}
