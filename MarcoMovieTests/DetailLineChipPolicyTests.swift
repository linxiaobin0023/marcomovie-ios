import XCTest
@testable import MarcoMovie

/// Blind Press 复按：详情线路芯片点按落相邻、再点另一条
/// 无反应无反馈。纯逻辑覆盖点按判定/揭示/自动换线门控/
/// 反馈文案；热区与滚行实按仍需模拟器 Blind Press 复验。
final class DetailLineChipPolicyTests: XCTestCase {

    private typealias P = DetailLineChipPolicy

    // MARK: 点哪条切哪条

    func testTapOtherLineSwitchesToTappedIndex() {
        XCTAssertEqual(
            P.decision(tappedIndex: 1, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "R", inlineLineName: "V"),
            .switchTo(index: 1))
        XCTAssertEqual(
            P.decision(tappedIndex: 3, selectedIndex: 1, lineCount: 4,
                       tappedLineName: "Z", inlineLineName: "R"),
            .switchTo(index: 3))
        // 无小窗时点非选中线同样真切。
        XCTAssertEqual(
            P.decision(tappedIndex: 2, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "S", inlineLineName: nil),
            .switchTo(index: 2))
    }

    func testTapCurrentLineIsAlreadySelectedNotSilent() {
        // 重复点当前线：明确判定，调用方给「已在该线路」反馈。
        XCTAssertEqual(
            P.decision(tappedIndex: 2, selectedIndex: 2, lineCount: 4,
                       tappedLineName: "S", inlineLineName: "S"),
            .alreadySelected(index: 2))
        XCTAssertEqual(
            P.decision(tappedIndex: 0, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "V", inlineLineName: nil),
            .alreadySelected(index: 0))
    }

    func testTapSelectedIndexWhilePlayingOtherLineStillSwitches() {
        // 选中下标与在播线脱节（自动切线后旧选中未跟上）：
        // 点选中下标那条必须真切过去，不能当已选中吞掉。
        XCTAssertEqual(
            P.decision(tappedIndex: 0, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "V", inlineLineName: "S"),
            .switchTo(index: 0))
    }

    func testTapOutOfRangeIsInvalid() {
        XCTAssertEqual(
            P.decision(tappedIndex: 4, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "?", inlineLineName: nil),
            .invalid)
        XCTAssertEqual(
            P.decision(tappedIndex: -1, selectedIndex: 0, lineCount: 4,
                       tappedLineName: "?", inlineLineName: nil),
            .invalid)
        XCTAssertEqual(
            P.decision(tappedIndex: 0, selectedIndex: 0, lineCount: 0,
                       tappedLineName: "?", inlineLineName: nil),
            .invalid)
    }

    // MARK: 手动点按不滚行 / 自动切线才揭示

    func testManualTapDoesNotRevealScroll() {
        // 被点芯片本就可见；滚行会让芯片移位，下一次点按
        // 坐标落到相邻线。
        XCTAssertFalse(P.shouldRevealOnSelectionChange(userInitiated: true))
    }

    func testAutoSwitchRevealsNewSelection() {
        XCTAssertTrue(P.shouldRevealOnSelectionChange(userInitiated: false))
    }

    // MARK: 手动选线引擎耗尽不自动弹相邻

    func testManualLineExhaustedDoesNotAutoFailover() {
        XCTAssertFalse(P.allowsAutoFailover(
            lineChosenByUser: true, failedLineName: "R",
            userChosenLineName: "R"))
    }

    func testAutoLineExhaustedStillAutoFailovers() {
        XCTAssertTrue(P.allowsAutoFailover(
            lineChosenByUser: false, failedLineName: "V",
            userChosenLineName: nil))
    }

    func testAutoChainCandidateFailureStillAutoFailovers() {
        // 用户选 R、缺 Cookie 自动切到 S 后 S 失败：S 不是
        // 自选线，自动链照常顺延，不被手动门控堵死。
        XCTAssertTrue(P.allowsAutoFailover(
            lineChosenByUser: true, failedLineName: "S",
            userChosenLineName: "R"))
    }

    // MARK: 热区常量

    func testHitTargetAtLeast44AndSpacingNonOverlapping() {
        XCTAssertGreaterThanOrEqual(P.minHitHeight, 44)
        XCTAssertGreaterThan(P.chipSpacing, 0)
    }

    // MARK: 反馈文案（不静默）

    func testFeedbackMessagesNameTheLine() {
        XCTAssertEqual(P.alreadySelectedMessage(lineName: "S"),
                       "已在「S」线路")
        XCTAssertEqual(P.switchingMessage(lineName: "R"),
                       "正在切换到「R」…")
        XCTAssertEqual(P.switchedMessage(lineName: "R"),
                       "已切换到「R」")
        XCTAssertTrue(P.switchedIdleMessage(lineName: "R")
            .contains("点剧集开始播放"))
        XCTAssertTrue(P.noEpisodeMessage(lineName: "R")
            .contains("未切换"))
        XCTAssertEqual(
            P.autoSwitchedMessage(from: "R", to: "S", reason: "不可用"),
            "「R」不可用，已自动切换至「S」…")
        XCTAssertTrue(P.manualLineFailedMessage(lineName: "R")
            .contains("停留在该线路"))
        XCTAssertEqual(P.restoredMessage(lineName: "S"),
                       "切换失败，已恢复「S」")
    }
}
