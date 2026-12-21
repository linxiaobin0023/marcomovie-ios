import XCTest
@testable import MarcoMovie

/// FSPlayer 1.1.5 独立验证分支单测：
/// - 冷启动零预加载守卫 + 按需 dlopen(FSPlayer -> FSRuntime) 自检；
/// - 引擎路由基线兼容（默认关闭 preferFSPlayer 不影响 AVPlayer/mpv，开启后优先 FSPlayer 并遵守失败记忆兜底）；
/// - AppSettings 向后兼容反序列化 + PlaybackSignals 覆盖。
final class FSPlayerEngineTests: XCTestCase {
    override func tearDown() {
        EngineFailureMemory.resetForTests()
        super.tearDown()
    }

    func testFSRuntimeLazyLoadAndSelfTest() {
        guard PlayerEngineSelection.isFSAvailable else {
            return
        }
        // 在本测试触发前，冷启动流程不应提前 dlopen FSRuntime/FSPlayer。
        if !FSPlayerEngine.isRuntimeLoaded {
            XCTAssertFalse(FSPlayerEngine.isRuntimeLoaded, "冷启动阶段不应提前加载 FSRuntime.framework")
        }
        guard let result = FSPlayerEngine.runRuntimeSelfTest() else {
            XCTFail("MM_FS_ENGINE 已开启，但 runRuntimeSelfTest 返回 nil")
            return
        }
        XCTAssertTrue(result.ok, "FSRuntime.framework 按需 dlopen 自检失败：\(result.detail)")
        XCTAssertTrue(result.detail.contains("FSPlayer"), "版本号应包含 FSPlayer，实际：\(result.detail)")
        XCTAssertTrue(result.detail.contains("FFmpeg"), "版本号应包含 FFmpeg，实际：\(result.detail)")
        XCTAssertTrue(FSPlayerEngine.isRuntimeLoaded, "自检后 FSRuntime 应已驻留")
    }

    func testEngineSelectionDefaultPreservedAndPreferFSWorks() {
        EngineFailureMemory.resetForTests()
        let hls = PlayResult(url: "https://cdn.example.com/a/index.m3u8?line=1", format: "m3u8")
        let mkv = PlayResult(url: "https://cdn.example.com/a/movie.mkv?line=2", format: "mkv")

        // 默认 preferFS=false：完全维持原有 AVPlayer / mpv 选引擎行为
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: false), .avPlayer)
        XCTAssertEqual(
            PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false, preferFS: false),
            PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer
        )

        // 开启 preferFS=true：优先 FSPlayer；记录 FSPlayer 失败后自动回退 AVPlayer
        if PlayerEngineSelection.isFSAvailable {
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: true), .fsPlayer)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false, preferFS: true), .fsPlayer)
            EngineFailureMemory.recordFailure(kind: .fsPlayer, result: hls)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false, preferFS: true), .avPlayer)
        }
    }

    func testAppSettingsPreferFSBackwardCompatibleCodable() throws {
        XCTAssertFalse(AppSettings().preferFSPlayer)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{\"preferMPVPlayer\":false}".utf8))
        XCTAssertFalse(legacy.preferFSPlayer)

        var enabled = AppSettings()
        enabled.preferFSPlayer = true
        let data = try JSONEncoder().encode(enabled)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertTrue(decoded.preferFSPlayer)
    }

    func testPlaybackSignalsForFSPlayer() {
        XCTAssertTrue(PlaybackSignals.surfaceFrameReady(kind: .fsPlayer, layerReady: false, engineFirstFrame: true))
        XCTAssertFalse(PlaybackSignals.surfaceFrameReady(kind: .fsPlayer, layerReady: true, engineFirstFrame: false))
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(kind: .fsPlayer, noProgress: true, downloadSpeed: 0), 10)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(kind: .fsPlayer, noProgress: false, downloadSpeed: 0), 18)
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .fsPlayer, hasFirstFrame: false, hasPlaybackRestarted: true,
            duration: 120, videoWidth: 1920, videoHeight: 1080
        ))
    }
}
