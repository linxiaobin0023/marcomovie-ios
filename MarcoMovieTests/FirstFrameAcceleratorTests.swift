import XCTest
@testable import MarcoMovie

final class FirstFrameAcceleratorTests: XCTestCase {
    override func setUp() {
        PersistentPlayCache.resetForTests()
        EngineFailureMemory.resetForTests()
    }
    override func tearDown() {
        PersistentPlayCache.resetForTests()
        EngineFailureMemory.resetForTests()
    }

    func testCellularPolicy() {
        XCTAssertTrue(FirstFramePolicy.allowsAggressive(
            enabled: true, allowOnCellular: false, isExpensiveOrConstrained: false))
        XCTAssertFalse(FirstFramePolicy.allowsAggressive(
            enabled: true, allowOnCellular: false, isExpensiveOrConstrained: true))
        XCTAssertTrue(FirstFramePolicy.allowsAggressive(
            enabled: true, allowOnCellular: true, isExpensiveOrConstrained: true))
        XCTAssertFalse(FirstFramePolicy.allowsAggressive(
            enabled: false, allowOnCellular: true, isExpensiveOrConstrained: false))
    }

    func testAlternateRaceOnlyOnAutoLineNotManual() {
        // 默认/自动选择线路（刚进详情非自选）：跑竞速备选线（23:45）
        XCTAssertTrue(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: false, isAutoLineFailover: false))
        // 用户手动选定线路：尊重自选，不竞速
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: true, isAutoLineFailover: false))
        // 自动换线路径：即使手动选过也不叠加竞速
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: true, isAutoLineFailover: true))
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: false, isAutoLineFailover: true))
    }

    func testShouldSwitchToAlternateGate() {
        // 备选缓存命中已就绪、主线无进展未满 3s：不立即切线重启。
        XCTAssertFalse(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: false,
            primaryNoProgressDuration: 2.9, primaryFailed: false))
        XCTAssertFalse(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: false,
            primaryNoProgressDuration: 0, primaryFailed: false))
        // 主线连续无进展满 3s 且备选已就绪：切。
        XCTAssertTrue(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: false,
            primaryNoProgressDuration: FirstFramePolicy.noProgressRaceDelay,
            primaryFailed: false))
        // 主线已有加载进展：哪怕无进展计时很长也不切，备选留缓存。
        XCTAssertFalse(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: true,
            primaryNoProgressDuration: 10, primaryFailed: false))
        // 主线已出首帧：不切（明确失败也归播放中途兜底，不归首帧竞速）。
        XCTAssertFalse(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: true,
            primaryHasLoadingProgress: false,
            primaryNoProgressDuration: 10, primaryFailed: true))
        // 备选未就绪：主线再慢/失败也不切（无处可切）。
        XCTAssertFalse(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: false, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: false,
            primaryNoProgressDuration: 10, primaryFailed: true))
        // 主线明确失败且备选已就绪：不等满 3s 直接切。
        XCTAssertTrue(FirstFramePolicy.shouldSwitchToAlternate(
            alternateReady: true, primaryHasFirstFrame: false,
            primaryHasLoadingProgress: true,
            primaryNoProgressDuration: 0, primaryFailed: true))
    }

    func testPersistentCacheSafety() {
        XCTAssertTrue(PersistentPlayCache.isCacheable(
            PlayResult(url: "https://cdn.example/a.mp4", headers: ["User-Agent": "x"])))
        XCTAssertFalse(PersistentPlayCache.isCacheable(
            PlayResult(url: "https://cdn.example/a.mp4", headers: ["Cookie": "s=1"])))
        XCTAssertFalse(PersistentPlayCache.isCacheable(
            PlayResult(url: "https://cdn.example/a.mp4", headers: ["Authorization": "Bearer x"])))
        XCTAssertFalse(PersistentPlayCache.isCacheable(
            PlayResult(url: "http://127.0.0.1:19979/chunk?x=1")))
        XCTAssertFalse(PersistentPlayCache.isCacheable(
            PlayResult(url: "magnet:?xt=urn:btih:abc")))
    }

    func testPersistentCacheRoundTripAndExpiry() {
        let key = "k1"
        PersistentPlayCache.put(key, result: PlayResult(url: "https://cdn.example/a.mp4", format: "mp4"))
        XCTAssertEqual(PersistentPlayCache.get(key)?.url, "https://cdn.example/a.mp4")
        PersistentPlayCache.invalidate(key)
        XCTAssertNil(PersistentPlayCache.get(key))
        XCTAssertTrue(PersistentPlayCache.isFresh(at: Date()))
        XCTAssertFalse(PersistentPlayCache.isFresh(at: Date().addingTimeInterval(-3600)))
    }

    func testRacePrimaryFastWinsWithoutAlternate() async throws {
        let alternateRan = ManagedBuffer(false)
        let outcome = try await LineRace.race(
            primary: { PlayResult(url: "https://a.example/1.mp4") },
            alternate: {
                alternateRan.value = true
                return PlayResult(url: "https://b.example/1.mp4")
            },
            hedgeDelay: 0.5)
        XCTAssertFalse(outcome.usedAlternate)
        // 对冲窗口内主线已胜，备选不应启动（给取消传播留一拍）。
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(alternateRan.value)
    }

    func testRaceAlternateWinsWhenPrimarySlow() async throws {
        let outcome = try await LineRace.race(
            primary: {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return PlayResult(url: "https://a.example/1.mp4")
            },
            alternate: { PlayResult(url: "https://b.example/1.mp4") },
            hedgeDelay: 0.1)
        XCTAssertTrue(outcome.usedAlternate)
        XCTAssertEqual(outcome.result.url, "https://b.example/1.mp4")
    }

    func testRaceAlternateCacheHitNotAdoptedBeforeHedge() async throws {
        // 备选缓存命中（瞬时返回）也不提前切：主线在 hedge 窗口内
        // 返回即主线胜出，备选根本不启动。
        let alternateRan = ManagedBuffer(false)
        let startedAt = Date()
        let outcome = try await LineRace.race(
            primary: {
                try await Task.sleep(nanoseconds: 200_000_000)
                return PlayResult(url: "https://a.example/1.mp4")
            },
            alternate: {
                alternateRan.value = true
                return PlayResult(url: "https://b.example/1.mp4")
            },
            hedgeDelay: 1.0)
        XCTAssertFalse(outcome.usedAlternate)
        XCTAssertFalse(alternateRan.value)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1.0)
    }

    func testRaceAlternateAdoptedOnlyAfterHedgeWhenPrimaryPending() async throws {
        // 主线一直未回：备选瞬时就绪也必须等满 hedge（连续无进展
        // 门控）才采用，不在点播瞬间切线。
        let startedAt = Date()
        let outcome = try await LineRace.race(
            primary: {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return PlayResult(url: "https://a.example/1.mp4")
            },
            alternate: { PlayResult(url: "https://b.example/1.mp4") },
            hedgeDelay: 0.3)
        XCTAssertTrue(outcome.usedAlternate)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 0.3)
    }

    func testRaceAlternateAdoptedImmediatelyOnPrimaryFailure() async throws {
        // 主线明确失败：备选已就绪则不等 hedge 直接采用。
        let startedAt = Date()
        let outcome = try await LineRace.race(
            primary: { throw EngineError.network("主线失败") },
            alternate: { PlayResult(url: "https://b.example/1.mp4") },
            hedgeDelay: 5.0)
        XCTAssertTrue(outcome.usedAlternate)
        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2.0)
    }

    func testRacePrimaryErrorPreservedWhenBothFail() async {
        do {
            _ = try await LineRace.race(
                primary: { throw EngineError.network("主线失败") },
                alternate: { throw EngineError.network("备选失败") },
                hedgeDelay: 0.05)
            XCTFail("应抛错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("主线失败"))
        }
    }

    func testWatchdogBudgetsTightened() {
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .mpv, noProgress: true, downloadSpeed: 0), 7)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .fsPlayer, noProgress: false, downloadSpeed: 0), 18)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: true, downloadSpeed: 0), 8)
        // 有进展不误杀慢代理。
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: false, downloadSpeed: 0), 14)
    }

    func testNextEpisodeWindowAdvanced() {
        XCTAssertTrue(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2600, duration: 2700, outroStart: 0))
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2500, duration: 2700, outroStart: 0))
    }
}

/// 测试用线程安全盒（竞速闭包跨任务写）。
private final class ManagedBuffer<T> {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
