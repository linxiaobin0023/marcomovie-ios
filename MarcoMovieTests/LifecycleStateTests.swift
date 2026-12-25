import XCTest
@testable import MarcoMovie

/// 批次2线C：生命周期与状态诚实纯逻辑。
final class LifecycleStateTests: XCTestCase {

    // MARK: 音频中断 / 耳机拔出 / 锁屏切换

    func testInterruptionBeganPausesOnlyWhenWantsToPlay() {
        XCTAssertEqual(
            AudioLifecyclePolicy.action(for: .interruptionBegan, wantsToPlay: true),
            .pause)
        XCTAssertEqual(
            AudioLifecyclePolicy.action(for: .interruptionBegan, wantsToPlay: false),
            .none)
    }

    func testInterruptionEndedNeverAutoResumes() {
        // 系统建议恢复也不自动乱播，等用户/锁屏键。
        XCTAssertEqual(
            AudioLifecyclePolicy.action(
                for: .interruptionEnded(shouldResume: true), wantsToPlay: true),
            .none)
        XCTAssertEqual(
            AudioLifecyclePolicy.action(
                for: .interruptionEnded(shouldResume: false), wantsToPlay: true),
            .none)
    }

    func testHeadphoneUnplugPausesOtherRouteChangesDoNot() {
        XCTAssertEqual(
            AudioLifecyclePolicy.action(
                for: .routeOldDeviceUnavailable, wantsToPlay: true),
            .pause)
        XCTAssertEqual(
            AudioLifecyclePolicy.action(
                for: .routeOldDeviceUnavailable, wantsToPlay: false),
            .none)
        XCTAssertEqual(
            AudioLifecyclePolicy.action(for: .routeOther, wantsToPlay: true),
            .none)
    }

    func testLockScreenToggleFollowsIntentNotIsPlaying() {
        XCTAssertFalse(AudioLifecyclePolicy.toggleTarget(wantsToPlay: true))
        XCTAssertTrue(AudioLifecyclePolicy.toggleTarget(wantsToPlay: false))
    }

    // MARK: 全部源停用

    private func source(_ name: String, enabled: Bool,
                        pending: Bool = false) -> SourceConfig {
        SourceConfig(name: name, kind: .httpCms, api: "https://example.invalid",
                     enabled: enabled, enginePending: pending ? true : nil)
    }

    func testAllDisabledResolvesToNilNotDisabledSource() {
        let a = source("A", enabled: false)
        let b = source("B", enabled: false)
        XCTAssertNil(CurrentSourcePolicy.resolve(sources: [a, b], currentId: a.id))
        XCTAssertNil(CurrentSourcePolicy.resolve(sources: [a, b], currentId: nil))
        XCTAssertTrue(CurrentSourcePolicy.allDisabled(sources: [a, b]))
    }

    func testNoSourcesIsNotAllDisabled() {
        XCTAssertNil(CurrentSourcePolicy.resolve(sources: [], currentId: nil))
        XCTAssertFalse(CurrentSourcePolicy.allDisabled(sources: []))
    }

    func testDisabledCurrentFallsBackToEnabledReady() {
        let off = source("off", enabled: false)
        let on = source("on", enabled: true)
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: [off, on], currentId: off.id)?.id,
            on.id)
        XCTAssertFalse(CurrentSourcePolicy.allDisabled(sources: [off, on]))
    }

    func testEnabledPendingStillCurrentWhenNothingReady() {
        let pending = source("pending", enabled: true, pending: true)
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: [pending], currentId: pending.id)?.id,
            pending.id)
    }

    // MARK: UX-50 详情返回键 VoiceOver

    func testObscuredBackButtonHiddenVisuallyButNotFromVoiceOver() {
        XCTAssertEqual(DetailBackButtonPolicy.visualOpacity(obscured: true), 0)
        XCTAssertFalse(DetailBackButtonPolicy.allowsHitTesting(obscured: true))
        XCTAssertFalse(DetailBackButtonPolicy.accessibilityHidden(obscured: true))
    }

    func testVisibleBackButtonNormal() {
        XCTAssertEqual(DetailBackButtonPolicy.visualOpacity(obscured: false), 1)
        XCTAssertTrue(DetailBackButtonPolicy.allowsHitTesting(obscured: false))
        XCTAssertFalse(DetailBackButtonPolicy.accessibilityHidden(obscured: false))
    }
}
