import XCTest
@testable import MarcoMovie

/// 短剧定版线 A 单测：右栏去重（选集只留底部通栏、分享移除）、
/// 沉浸模式操作层状态机与自动隐藏条件、全屏观看入口策略与
/// 请求净化。全部合成数据，不碰真实源、直链或 ticket。
final class ShortDramaFinalATests: XCTestCase {

    private func makeItem(episodeIndex: Int = 2,
                          totalEpisodes: Int? = 27) -> ShortDramaFeedItem {
        ShortDramaFeedItem(
            id: "synthetic|1|\(episodeIndex)",
            source: SourceConfig(name: "合成源", kind: .httpCms,
                                 api: "example.invalid"),
            item: MediaItem(id: "synthetic-1", title: "合成短剧"),
            episodeIndex: episodeIndex,
            totalEpisodes: totalEpisodes)
    }

    // MARK: 右栏去重

    func testRailActionsAreDeduplicatedSetInOrder() {
        // 收藏/详情/静音保留，全屏/沉浸为新增入口；选集与分享
        // 不在右栏（选集只留底部通栏），清单即渲染顺序。
        XCTAssertEqual(ShortDramaImmersivePolicy.railActions,
                       [.favorite, .detail, .mute, .fullscreen, .immersive])
        XCTAssertEqual(ShortDramaRailAction.allCases.count, 5)
        XCTAssertEqual(Set(ShortDramaImmersivePolicy.railActions).count, 5)
    }

    // MARK: 沉浸状态机

    func testInitialStateShowsChromeAndTabBar() {
        let state = ShortDramaChromeState()
        XCTAssertFalse(state.isImmersive)
        XCTAssertTrue(state.isChromeVisible)
        XCTAssertFalse(state.isTabBarHidden)
        XCTAssertEqual(state.tapAction(), .togglePlayback)
    }

    func testEnterImmersiveHidesChromeAndTabBar() {
        var state = ShortDramaChromeState()
        state.enterImmersive()
        XCTAssertTrue(state.isImmersive)
        XCTAssertFalse(state.isChromeVisible)
        XCTAssertTrue(state.isTabBarHidden)
    }

    func testTapWhileImmersiveHiddenRevealsInsteadOfPausing() {
        var state = ShortDramaChromeState()
        state.enterImmersive()
        XCTAssertEqual(state.tapAction(), .revealChrome)
        state.revealChrome()
        // 唤回后仍处沉浸，底部导航随操作层回来；此时单击恢复
        // 既有暂停/继续语义。
        XCTAssertTrue(state.isImmersive)
        XCTAssertTrue(state.isChromeVisible)
        XCTAssertFalse(state.isTabBarHidden)
        XCTAssertEqual(state.tapAction(), .togglePlayback)
    }

    func testExitImmersiveRestoresChromeAndTabBar() {
        var state = ShortDramaChromeState()
        state.enterImmersive()
        state.exitImmersive()
        XCTAssertFalse(state.isImmersive)
        XCTAssertTrue(state.isChromeVisible)
        XCTAssertFalse(state.isTabBarHidden)
        XCTAssertEqual(state.tapAction(), .togglePlayback)
    }

    func testEnterExitImmersiveAreIdempotent() {
        var state = ShortDramaChromeState()
        state.exitImmersive()
        XCTAssertEqual(state, ShortDramaChromeState())
        state.enterImmersive()
        state.enterImmersive()
        XCTAssertTrue(state.isImmersive)
        XCTAssertFalse(state.isChromeVisible)
        state.exitImmersive()
        state.exitImmersive()
        XCTAssertEqual(state, ShortDramaChromeState())
    }

    func testRevealOutsideImmersiveKeepsChromeVisible() {
        var state = ShortDramaChromeState()
        state.revealChrome()
        XCTAssertFalse(state.isImmersive)
        XCTAssertTrue(state.isChromeVisible)
        XCTAssertFalse(state.isTabBarHidden)
    }

    // MARK: 自动隐藏条件

    private func immersiveRevealedState() -> ShortDramaChromeState {
        var state = ShortDramaChromeState()
        state.enterImmersive()
        state.revealChrome()
        return state
    }

    func testAutoHideWhenImmersiveVisibleAndPlaying() {
        var state = immersiveRevealedState()
        let hid = state.autoHideChromeIfAllowed(
            wantsToPlay: true, isScrubbing: false,
            isDraggingPage: false, hasOverlay: false)
        XCTAssertTrue(hid)
        XCTAssertTrue(state.isImmersive)
        XCTAssertFalse(state.isChromeVisible)
        XCTAssertTrue(state.isTabBarHidden)
    }

    func testAutoHideBlockedWhilePaused() {
        var state = immersiveRevealedState()
        let hid = state.autoHideChromeIfAllowed(
            wantsToPlay: false, isScrubbing: false,
            isDraggingPage: false, hasOverlay: false)
        XCTAssertFalse(hid)
        XCTAssertTrue(state.isChromeVisible)
        XCTAssertFalse(state.isTabBarHidden)
    }

    func testAutoHideBlockedWhileScrubbingDraggingOrOverlay() {
        for (scrubbing, dragging, overlay) in [(true, false, false),
                                               (false, true, false),
                                               (false, false, true)] {
            var state = immersiveRevealedState()
            let hid = state.autoHideChromeIfAllowed(
                wantsToPlay: true, isScrubbing: scrubbing,
                isDraggingPage: dragging, hasOverlay: overlay)
            XCTAssertFalse(hid,
                           "scrubbing=\(scrubbing) dragging=\(dragging) overlay=\(overlay)")
            XCTAssertTrue(state.isChromeVisible)
        }
    }

    func testAutoHideNeverOutsideImmersiveOrWhenAlreadyHidden() {
        var normal = ShortDramaChromeState()
        XCTAssertFalse(normal.autoHideChromeIfAllowed(
            wantsToPlay: true, isScrubbing: false,
            isDraggingPage: false, hasOverlay: false))
        XCTAssertTrue(normal.isChromeVisible)

        var hidden = ShortDramaChromeState()
        hidden.enterImmersive()
        XCTAssertFalse(hidden.autoHideChromeIfAllowed(
            wantsToPlay: true, isScrubbing: false,
            isDraggingPage: false, hasOverlay: false))
        XCTAssertFalse(hidden.isChromeVisible)
    }

    func testShouldAutoHideMatchesStateMachine() {
        XCTAssertTrue(ShortDramaImmersivePolicy.shouldAutoHide(
            state: immersiveRevealedState(), wantsToPlay: true,
            isScrubbing: false, isDraggingPage: false, hasOverlay: false))
        XCTAssertFalse(ShortDramaImmersivePolicy.shouldAutoHide(
            state: ShortDramaChromeState(), wantsToPlay: true,
            isScrubbing: false, isDraggingPage: false, hasOverlay: false))
    }

    func testAutoHideDelayIsPlayerScale() {
        XCTAssertGreaterThanOrEqual(
            ShortDramaImmersivePolicy.autoHideDelaySeconds, 3)
        XCTAssertLessThanOrEqual(
            ShortDramaImmersivePolicy.autoHideDelaySeconds, 6)
    }

    // MARK: 全屏观看入口

    func testFullscreenEntryRoutesToHandlerWhenWired() {
        XCTAssertEqual(ShortDramaFullscreenEntryPolicy.action(hasHandler: true),
                       .requestLandscape)
    }

    func testFullscreenEntryFallsBackToImmersiveWhenUnwired() {
        XCTAssertEqual(
            ShortDramaFullscreenEntryPolicy.action(hasHandler: false),
            .enterImmersiveFallback)
    }

    func testFullscreenRequestCarriesItemPositionAndSeriesMode() {
        let item = makeItem(episodeIndex: 4)
        let request = ShortDramaFullscreenRequest(
            item: item, positionSeconds: 37.5, isSeriesMode: true)
        XCTAssertEqual(request.item, item)
        XCTAssertEqual(request.item.episodeIndex, 4)
        XCTAssertEqual(request.positionSeconds, 37.5)
        XCTAssertTrue(request.isSeriesMode)
    }

    func testFullscreenRequestSanitizesPosition() {
        let item = makeItem()
        for bad in [-1.0, Double.nan, Double.infinity, -Double.infinity] {
            let request = ShortDramaFullscreenRequest(
                item: item, positionSeconds: bad, isSeriesMode: false)
            XCTAssertEqual(request.positionSeconds, 0, "position=\(bad)")
        }
    }
}
