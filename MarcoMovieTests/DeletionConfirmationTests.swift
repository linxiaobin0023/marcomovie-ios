import XCTest
@testable import MarcoMovie

/// 批次1删除确认（A05/UX-57/UX-36）：只测确认文案纯逻辑——
/// 影响面计数、保留项、当前源/做种/大小明示；弹窗点按与取消零变化靠模拟器实按。
final class DeletionConfirmationTests: XCTestCase {

    // MARK: - 订阅 / 单源

    func testSubscriptionMessageShowsCountsAndRetention() {
        let message = SourceDeletionPrompt.subscriptionMessage(
            name: "示例订阅", sourceCount: 12, liveCount: 3,
            includesCurrentSource: false)
        XCTAssertTrue(message.contains("12 个源"))
        XCTAssertTrue(message.contains("3 组直播"))
        XCTAssertTrue(message.contains("收藏和观看历史会保留"))
        XCTAssertTrue(message.contains("无法恢复"))
        XCTAssertFalse(message.contains("当前源"))
    }

    func testSubscriptionMessageFlagsCurrentSource() {
        let message = SourceDeletionPrompt.subscriptionMessage(
            name: "示例订阅", sourceCount: 1, liveCount: 0,
            includesCurrentSource: true)
        XCTAssertTrue(message.contains("1 个源"))
        XCTAssertTrue(message.contains("0 组直播"))
        XCTAssertTrue(message.contains("包含当前源"))
    }

    func testSourceMessageCurrentAndNonCurrent() {
        let current = SourceDeletionPrompt.sourceMessage(name: "示例源", isCurrentSource: true)
        XCTAssertTrue(current.contains("这是当前源"))
        XCTAssertTrue(current.contains("收藏和观看历史会保留"))

        let other = SourceDeletionPrompt.sourceMessage(name: "示例源", isCurrentSource: false)
        XCTAssertFalse(other.contains("这是当前源"))
        XCTAssertTrue(other.contains("无法恢复"))
    }

    // MARK: - 下载

    func testCompletedDownloadMessageShowsFileAndSize() {
        let message = DownloadDeletionPrompt.message(
            title: "示例片", state: "completed", isTorrent: false,
            downloadedBytes: 1_000_000, totalBytes: 2_000_000, hasLocalFile: true)
        XCTAssertTrue(message.contains("本地文件"))
        XCTAssertTrue(message.contains("无法恢复"))
        XCTAssertFalse(message.contains("停止做种"))
        // 大小取总字节（格式化文本随 locale，只断言非空括号段存在）
        XCTAssertTrue(message.contains("（"))
    }

    func testCompletedTorrentMessageMentionsSeeding() {
        let message = DownloadDeletionPrompt.message(
            title: "示例片", state: "completed", isTorrent: true,
            downloadedBytes: nil, totalBytes: nil, hasLocalFile: true)
        XCTAssertTrue(message.contains("停止做种"))
        XCTAssertFalse(message.contains("（"))
    }

    func testCompletedWithoutFileOnlyDeletesRecord() {
        let message = DownloadDeletionPrompt.message(
            title: "示例片", state: "completed", isTorrent: false,
            downloadedBytes: nil, totalBytes: nil, hasLocalFile: false)
        XCTAssertTrue(message.contains("只删除这条下载记录"))
    }

    func testInProgressDownloadMessageStopsTask() {
        for state in ["downloading", "pending", "paused"] {
            let message = DownloadDeletionPrompt.message(
                title: "示例片", state: state, isTorrent: false,
                downloadedBytes: 500_000, totalBytes: 2_000_000, hasLocalFile: false)
            XCTAssertTrue(message.contains("停止任务"), state)
            XCTAssertTrue(message.contains("已下载"), state)
        }
        let noBytes = DownloadDeletionPrompt.message(
            title: "示例片", state: "pending", isTorrent: false,
            downloadedBytes: nil, totalBytes: nil, hasLocalFile: false)
        XCTAssertFalse(noBytes.contains("已下载 "))
    }

    func testFailedDownloadMessage() {
        let message = DownloadDeletionPrompt.message(
            title: "示例片", state: "failed", isTorrent: false,
            downloadedBytes: 100, totalBytes: nil, hasLocalFile: false)
        XCTAssertTrue(message.contains("失败的下载任务"))
    }
}
