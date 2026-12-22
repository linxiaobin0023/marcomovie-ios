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

    func testAlternateRaceOnlyAfterManualLineChoice() {
        // 自动选择线路（默认/偏好/历史）：不跑竞速备选线
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: false, isAutoLineFailover: false))
        // 自动换线路径：即使手动选过也不叠加竞速
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: true, isAutoLineFailover: true))
        XCTAssertFalse(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: false, isAutoLineFailover: true))
        // 用户手动选线后冷点播：允许竞速
        XCTAssertTrue(FirstFramePolicy.allowsAlternateRace(
            lineChosenByUser: true, isAutoLineFailover: false))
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
