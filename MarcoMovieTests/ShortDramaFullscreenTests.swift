import XCTest
@testable import MarcoMovie

/// 短剧横屏全屏（定版线 C）纯逻辑单测：全部合成尺寸，
/// 不触真实源/凭证/网络。视图层（旋转动画/表面移交/手感）
/// 靠主线 Mac 串行模拟器 + 真机验收，这里只钉可判定逻辑。
final class ShortDramaFullscreenTests: XCTestCase {

    private typealias Logic = ShortDramaFullscreenLogic

    // MARK: 装框：竖屏片横屏完整装框不裁切

    func testPortraitVideoInLandscapeContainerIsPillarboxedNotCropped() {
        // 720x1280 竖屏片进 852x393 横屏容器：高装满、宽等比，
        // 左右留白给模糊底衬，画面一像素不裁。
        let size = Logic.surfaceSize(videoWidth: 720, videoHeight: 1280,
                                     containerWidth: 852, containerHeight: 393)
        XCTAssertEqual(size.height, 393, accuracy: 0.001)
        XCTAssertEqual(size.width, 393.0 * 720.0 / 1280.0, accuracy: 0.001)
        XCTAssertLessThan(size.width, 852)
    }

    func testLandscapeVideoInLandscapeContainerFitsByHeight() {
        // 1280x720 横版片进 852x393：容器更宽，按高装框。
        let size = Logic.surfaceSize(videoWidth: 1280, videoHeight: 720,
                                     containerWidth: 852, containerHeight: 393)
        XCTAssertEqual(size.height, 393, accuracy: 0.001)
        XCTAssertEqual(size.width, 393.0 * 1280.0 / 720.0, accuracy: 0.001)
    }

    func testLandscapeVideoInNarrowerContainerFitsByWidth() {
        // 旋转动画中容器仍偏竖（393x852）时横版片按宽装框，
        // 上下留白，不裁左右关键画面。
        let size = Logic.surfaceSize(videoWidth: 1280, videoHeight: 720,
                                     containerWidth: 393, containerHeight: 852)
        XCTAssertEqual(size.width, 393, accuracy: 0.001)
        XCTAssertEqual(size.height, 393.0 * 720.0 / 1280.0, accuracy: 0.001)
    }

    func testPortraitVideoNeverFillsEvenWhenCropWouldBeSmall() {
        // Feed 内允许竖屏片 ≤25% 裁切铺满；全屏观看不沿用：
        // 9:16 片进接近 9:16 的容器也必须完整装框（fit），
        // 表面尺寸不得超出容器任一维。
        let size = Logic.surfaceSize(videoWidth: 720, videoHeight: 1280,
                                     containerWidth: 393, containerHeight: 852)
        XCTAssertLessThanOrEqual(size.width, 393 + 0.001)
        XCTAssertLessThanOrEqual(size.height, 852 + 0.001)
        XCTAssertEqual(size.width / size.height, 720.0 / 1280.0,
                       accuracy: 0.0001)
    }

    // MARK: 画幅定向（竖屏保持竖屏、横屏才横屏）

    func testOrientationByVideoAspect() {
        XCTAssertEqual(Logic.orientation(videoWidth: 720,
                                         videoHeight: 1280,
                                         isPad: false), .portrait)
        XCTAssertEqual(Logic.orientation(videoWidth: 1280,
                                         videoHeight: 720,
                                         isPad: false), .landscape)
        XCTAssertEqual(Logic.orientation(videoWidth: 1080,
                                         videoHeight: 1080,
                                         isPad: false), .portrait)
        // 画幅未知先竖屏；iPad 不强制。
        XCTAssertEqual(Logic.orientation(videoWidth: 0,
                                         videoHeight: 0,
                                         isPad: false), .portrait)
        XCTAssertEqual(Logic.orientation(videoWidth: 1280,
                                         videoHeight: 720,
                                         isPad: true), .portrait)
    }

    func testPortraitFullscreenFillsContainer() {
        // 竖屏片竖屏全屏铺满：表面覆盖容器两维（等比裁边）。
        let size = Logic.surfaceSize(videoWidth: 720,
                                     videoHeight: 1280,
                                     containerWidth: 393,
                                     containerHeight: 852, fill: true)
        XCTAssertGreaterThanOrEqual(size.width, 393 - 0.001)
        XCTAssertGreaterThanOrEqual(size.height, 852 - 0.001)
        XCTAssertEqual(size.width / size.height, 720.0 / 1280.0,
                       accuracy: 0.0001)
    }

    func testSquareVideoFitsByShorterContainerSide() {
        let size = Logic.surfaceSize(videoWidth: 1080, videoHeight: 1080,
                                     containerWidth: 852, containerHeight: 393)
        XCTAssertEqual(size.width, 393, accuracy: 0.001)
        XCTAssertEqual(size.height, 393, accuracy: 0.001)
    }

    func testUnknownVideoSizeFallsBackToContainer() {
        // 首帧前分辨率未知：表面占满容器常显（opacity=0 不出
        // 首帧的教训），拿到真实像素后按等比收缩。
        let size = Logic.surfaceSize(videoWidth: 0, videoHeight: 0,
                                     containerWidth: 852, containerHeight: 393)
        XCTAssertEqual(size.width, 852, accuracy: 0.001)
        XCTAssertEqual(size.height, 393, accuracy: 0.001)
    }

    func testInvalidSizesDoNotProduceNegativeSurface() {
        let size = Logic.surfaceSize(videoWidth: -720, videoHeight: .nan,
                                     containerWidth: 0, containerHeight: -1)
        XCTAssertGreaterThanOrEqual(size.width, 0)
        XCTAssertGreaterThanOrEqual(size.height, 0)
    }

    // MARK: 选集抽屉宽

    func testDrawerWidthLandscapePhoneUsesFloor() {
        // 852 * 26% = 221.5 < 248 下限：取 248 保 3 列可点。
        XCTAssertEqual(Logic.drawerWidth(containerWidth: 852), 248,
                       accuracy: 0.001)
    }

    func testDrawerWidthLargeContainerUsesTwentySixPercent() {
        XCTAssertEqual(Logic.drawerWidth(containerWidth: 1200),
                       312, accuracy: 0.001)
    }

    func testDrawerWidthCapsAt360() {
        XCTAssertEqual(Logic.drawerWidth(containerWidth: 2000), 360,
                       accuracy: 0.001)
    }

    func testDrawerWidthNarrowContainerStaysWithinEightyPercent() {
        // 旋转中竖屏容器 393：抽屉不超过 80%，留出点按关闭区。
        XCTAssertEqual(Logic.drawerWidth(containerWidth: 393),
                       248, accuracy: 0.001)
        XCTAssertLessThanOrEqual(Logic.drawerWidth(containerWidth: 280),
                                 280 * 0.8 + 0.001)
    }

    // MARK: 控制栏自动隐藏

    func testChromeAutoHidesOnlyWhilePlayingWithoutObstruction() {
        XCTAssertTrue(Logic.shouldAutoHideChrome(
            wantsToPlay: true, drawerOpen: false,
            isScrubbing: false, hasError: false))
        // 暂停不藏：用户需要播放/选集入口。
        XCTAssertFalse(Logic.shouldAutoHideChrome(
            wantsToPlay: false, drawerOpen: false,
            isScrubbing: false, hasError: false))
        // 选集抽屉打开不藏。
        XCTAssertFalse(Logic.shouldAutoHideChrome(
            wantsToPlay: true, drawerOpen: true,
            isScrubbing: false, hasError: false))
        // 拖进度不藏。
        XCTAssertFalse(Logic.shouldAutoHideChrome(
            wantsToPlay: true, drawerOpen: false,
            isScrubbing: true, hasError: false))
        // 错误卡在屏不藏。
        XCTAssertFalse(Logic.shouldAutoHideChrome(
            wantsToPlay: true, drawerOpen: false,
            isScrubbing: false, hasError: true))
    }

    // MARK: 进退方向

    func testForceLandscapeOnPhoneOnly() {
        XCTAssertTrue(Logic.shouldForceLandscape(isPad: false))
        XCTAssertFalse(Logic.shouldForceLandscape(isPad: true))
    }

    func testExitRotatesToPortraitBeforeDismissOnLandscapePhone() {
        XCTAssertEqual(Logic.exitAction(isLandscapeLayout: true,
                                        isPad: false),
                       .rotateToPortraitThenDismiss)
    }

    func testExitDismissesImmediatelyWhenAlreadyPortrait() {
        // 旋转请求被 host 吞掉仍是竖屏时，退出不等待几何变化。
        XCTAssertEqual(Logic.exitAction(isLandscapeLayout: false,
                                        isPad: false),
                       .dismissNow)
    }

    func testExitOnPadNeverForcesOrientation() {
        XCTAssertEqual(Logic.exitAction(isLandscapeLayout: true,
                                        isPad: true),
                       .dismissNow)
        XCTAssertEqual(Logic.exitAction(isLandscapeLayout: false,
                                        isPad: true),
                       .dismissNow)
    }

    // MARK: 上一集 / 下一集可用性

    func testPreviousEpisodeDisabledAtFirst() {
        XCTAssertFalse(Logic.canGoPreviousEpisode(episodeIndex: 0))
        XCTAssertTrue(Logic.canGoPreviousEpisode(episodeIndex: 1))
    }

    func testNextEpisodeDisabledAtLatestKnown() {
        XCTAssertTrue(Logic.canGoNextEpisode(episodeIndex: 0,
                                             totalEpisodes: 21))
        XCTAssertTrue(Logic.canGoNextEpisode(episodeIndex: 19,
                                             totalEpisodes: 21))
        XCTAssertFalse(Logic.canGoNextEpisode(episodeIndex: 20,
                                              totalEpisodes: 21))
    }

    func testNextEpisodeAllowedWhenTotalUnknown() {
        // 总数未知放行：模型拉集表判定，没有下一集 toast 明示，
        // 不在 UI 层假装禁用。
        XCTAssertTrue(Logic.canGoNextEpisode(episodeIndex: 5,
                                             totalEpisodes: nil))
        XCTAssertTrue(Logic.canGoNextEpisode(episodeIndex: 5,
                                             totalEpisodes: 0))
    }
}

extension ShortDramaFullscreenTests {
    /// 全屏安全区：geo inset 被 ignoresSafeArea 清零时兜底下限
    /// 保顶栏在灵动岛以下、底栏在 Home 条以上；横屏尊重岛侧 inset。
    func testChromeInsetsSafeAreaFallback() {
        let portraitZero = ShortDramaFullscreenLogic.chromeInsets(
            safeTop: 0, safeBottom: 0, safeLeading: 0, safeTrailing: 0,
            isLandscape: false)
        XCTAssertGreaterThanOrEqual(portraitZero.top, 54)
        XCTAssertGreaterThanOrEqual(portraitZero.bottom, 24)
        let portraitReal = ShortDramaFullscreenLogic.chromeInsets(
            safeTop: 59, safeBottom: 34, safeLeading: 0, safeTrailing: 0,
            isLandscape: false)
        XCTAssertEqual(portraitReal.top, 63)
        XCTAssertEqual(portraitReal.bottom, 34)
        let landscape = ShortDramaFullscreenLogic.chromeInsets(
            safeTop: 0, safeBottom: 21, safeLeading: 59, safeTrailing: 59,
            isLandscape: true)
        XCTAssertEqual(landscape.leading, 59)
        XCTAssertEqual(landscape.trailing, 59)
        XCTAssertEqual(landscape.bottom, 21)
        XCTAssertLessThan(landscape.top, portraitZero.top)
    }
}
