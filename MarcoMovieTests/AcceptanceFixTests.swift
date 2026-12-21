import XCTest
@testable import MarcoMovie

/// 复验收残留修复回归测试（合成数据）：
/// #5 严格浮层、看门狗重武装、#10 备份漏口、prebuffer 竞态、
/// 详情缓存指纹、上拉超时、旧引擎续播切换就绪判定。
final class AcceptanceFixTests: XCTestCase {

    // MARK: - #5 浮层严格 / canExpand 放宽

    func testSurfaceFrameReadyStrict() {
        // AV 引擎首帧已置但本层未出画（黑屏）：浮层不得藏。
        XCTAssertFalse(PlaybackSignals.surfaceFrameReady(
            kind: .avPlayer, layerReady: false, engineFirstFrame: true))
        XCTAssertTrue(PlaybackSignals.surfaceFrameReady(
            kind: .avPlayer, layerReady: true, engineFirstFrame: false))
        // mpv 只认合成首帧（restart+表面），layerReady 不参与。
        XCTAssertFalse(PlaybackSignals.surfaceFrameReady(
            kind: .mpv, layerReady: true, engineFirstFrame: false))
        XCTAssertTrue(PlaybackSignals.surfaceFrameReady(
            kind: .mpv, layerReady: false, engineFirstFrame: true))
    }

    func testCanExpandRelaxedOnlyForButton() {
        // 黑屏但引擎有证据/在播/时长已知：全屏钮可用，浮层仍严格。
        XCTAssertTrue(PlaybackSignals.canExpand(
            hasError: false, surfaceReady: false, engineEvidence: true,
            isPlaying: false, duration: 0))
        XCTAssertTrue(PlaybackSignals.canExpand(
            hasError: false, surfaceReady: false, engineEvidence: false,
            isPlaying: true, duration: 0))
        XCTAssertTrue(PlaybackSignals.canExpand(
            hasError: false, surfaceReady: false, engineEvidence: false,
            isPlaying: false, duration: 120))
        XCTAssertTrue(PlaybackSignals.canExpand(
            hasError: true, surfaceReady: false, engineEvidence: false,
            isPlaying: false, duration: 0))
        XCTAssertFalse(PlaybackSignals.canExpand(
            hasError: false, surfaceReady: false, engineEvidence: false,
            isPlaying: false, duration: 0))
    }

    // MARK: - 看门狗：自动兜底第二引擎超时报错

    func testWatchdogSecondEngineTimeout() {
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 14.5, budget: 15, allowAutoSwitch: false,
            hasFirstFrame: false, wantsToPlay: true), .wait)
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 15, budget: 15, allowAutoSwitch: false,
            hasFirstFrame: false, wantsToPlay: true), .timeoutError)
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 20, budget: 20, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: true), .switchEngine)
        // 已出画 / 用户暂停：永不触发。
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 99, budget: 15, allowAutoSwitch: false,
            hasFirstFrame: true, wantsToPlay: true), .wait)
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 99, budget: 15, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: false), .wait)
    }

    func testPendingEngineReady() {
        // AV 暂停加载：duration+分辨率已知即就绪。
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .avPlayer, hasFirstFrame: false,
            hasPlaybackRestarted: false, duration: 100,
            videoWidth: 1920, videoHeight: 1080))
        XCTAssertFalse(PlaybackSignals.pendingEngineReady(
            kind: .avPlayer, hasFirstFrame: false,
            hasPlaybackRestarted: false, duration: 100,
            videoWidth: 0, videoHeight: 0))
        // mpv：合成首帧或 restart+duration。
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .mpv, hasFirstFrame: true,
            hasPlaybackRestarted: false, duration: 0,
            videoWidth: 0, videoHeight: 0))
        XCTAssertTrue(PlaybackSignals.pendingEngineReady(
            kind: .mpv, hasFirstFrame: false,
            hasPlaybackRestarted: true, duration: 100,
            videoWidth: 0, videoHeight: 0))
        XCTAssertFalse(PlaybackSignals.pendingEngineReady(
            kind: .mpv, hasFirstFrame: false,
            hasPlaybackRestarted: true, duration: 0,
            videoWidth: 0, videoHeight: 0))
    }

    // MARK: - prebuffer 令牌门

    func testLatestTokenGateRejectsStale() {
        let gate = LatestTokenGate()
        let first = gate.begin()
        XCTAssertTrue(gate.isCurrent(first))
        let second = gate.begin()
        // 先发起后完成的旧预缓冲令牌过期，不得装引擎。
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertTrue(gate.isCurrent(second))
        gate.invalidate()
        XCTAssertFalse(gate.isCurrent(second))
        XCTAssertFalse(gate.isCurrent(0))
    }

    // MARK: - #10 备份脱敏漏口

    func testSensitiveKeyExactKey() {
        XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey("key"))
        XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey("Key"))
        XCTAssertFalse(SensitiveDataRedactor.isSensitiveKey("siteKey"))
        XCTAssertFalse(SensitiveDataRedactor.isSensitiveKey("monkey"))
        XCTAssertEqual(
            SensitiveDataRedactor.scrubURLString(
                "https://example.com/api?key=secret1&ac=list"),
            "https://example.com/api?ac=list")
        XCTAssertNil(SensitiveDataRedactor.scrubHeaders(
            ["Key": "secret2", "Referer": "r"])["Key"])
        let log = SensitiveDataRedactor.redactLogText(
            "GET /api?key=secret3&ac=list")
        XCTAssertFalse(log.contains("secret3"))
        XCTAssertTrue(log.contains("ac=list"))
    }

    func testExportScrubsSettingsURLs() throws {
        var settings = AppSettings()
        settings.webdavURL = "https://user:pass@dav.example.com/dav/?key=wd-key"
        settings.aiBaseURL = "https://api.example.com/v1?token=ai-token"
        settings.updateFeedURL = "https://example.com/feed.json?key=feed-key"
        let payload = BackupPayload(sources: [], subscriptions: [],
                                    favorites: [], history: [],
                                    settings: settings)
        let text = String(decoding: try BackupManager.encode(payload),
                          as: UTF8.self)
        for secret in ["pass@", "wd-key", "ai-token", "feed-key"] {
            XCTAssertFalse(text.contains(secret), "不应导出 \(secret)")
        }
        let decoded = try BackupManager.decode(
            BackupManager.encode(payload))
        XCTAssertEqual(decoded.settings.webdavURL,
                       "https://dav.example.com/dav/")
        XCTAssertEqual(decoded.settings.aiBaseURL,
                       "https://api.example.com/v1")
        XCTAssertEqual(decoded.settings.updateFeedURL,
                       "https://example.com/feed.json")
    }

    func testWebDAVRedirectDecision() {
        func request(_ url: String) -> URLRequest {
            var req = URLRequest(url: URL(string: url)!)
            req.setValue("Basic abc", forHTTPHeaderField: "Authorization")
            return req
        }
        let https = URL(string: "https://dav.example.com/dav/file")!
        // https -> http 降级拒绝。
        XCTAssertNil(BackupManager.redirectRequest(
            from: https, to: request("http://dav.example.com/dav/file"),
            allowInsecureLAN: true))
        // https 同 host 放行且保留 Authorization。
        let same = BackupManager.redirectRequest(
            from: https, to: request("https://dav.example.com/other"),
            allowInsecureLAN: false)
        XCTAssertEqual(same?.value(forHTTPHeaderField: "Authorization"),
                       "Basic abc")
        // https 跨 host 放行但剥离 Authorization。
        let cross = BackupManager.redirectRequest(
            from: https, to: request("https://other.example.net/file"),
            allowInsecureLAN: false)
        XCTAssertNotNil(cross)
        XCTAssertNil(cross?.value(forHTTPHeaderField: "Authorization"))
        // 局域网 http 只许跳局域网。
        let lan = URL(string: "http://192.168.1.10/dav/file")!
        XCTAssertNotNil(BackupManager.redirectRequest(
            from: lan, to: request("http://192.168.1.10/other"),
            allowInsecureLAN: true))
        XCTAssertNil(BackupManager.redirectRequest(
            from: lan, to: request("http://dav.example.com/file"),
            allowInsecureLAN: true))
        XCTAssertNil(BackupManager.redirectRequest(
            from: lan, to: request("http://192.168.1.11/other"),
            allowInsecureLAN: false))
    }

    func testRestorePreviewAndUpdateFeedGuard() {
        var local = AppSettings()
        local.updateFeedURL = "https://example.com/feed.json"
        var incoming = AppSettings()
        incoming.updateFeedURL = "http://evil.example.net/feed.json?key=k1"
        incoming.webdavURL = "https://user:pass@dav.example.net/dav/"
        let source = SourceConfig(name: "新源", kind: .httpCms,
                                  api: "https://api.example.net/?key=src-key")
        let payload = BackupPayload(sources: [source], subscriptions: [],
                                    favorites: [], history: [],
                                    settings: incoming)
        let preview = BackupManager.restorePreviewText(
            payload: payload, local: local,
            existingSourceIds: [], existingSubscriptionIds: [])
        XCTAssertTrue(preview.contains("新源"))
        XCTAssertTrue(preview.contains("api.example.net"))
        XCTAssertTrue(preview.contains("更新 feed 地址将改为"))
        XCTAssertFalse(preview.contains("src-key"))
        XCTAssertFalse(preview.contains("pass@"))
        // 非 https feed 导入时清除；webdav userinfo scrub。
        let (merged, cleared) = BackupManager.mergedSettings(
            incoming: incoming, local: local)
        XCTAssertEqual(merged.updateFeedURL, "")
        XCTAssertFalse(merged.webdavURL.contains("pass"))
        XCTAssertTrue(cleared.contains { $0.contains("更新 feed") })
    }

    // MARK: - 详情缓存键指纹

    func testDetailCacheKeyIncludesFingerprint() {
        var a = SourceConfig(name: "源", kind: .httpCms,
                             api: "https://example.com/api")
        let keyA = DetailView.detailCacheKey(source: a, itemId: "1")
        XCTAssertTrue(keyA.contains(a.configFingerprint))
        a.api = "https://example.com/api2"
        let keyB = DetailView.detailCacheKey(source: a, itemId: "1")
        XCTAssertNotEqual(keyA, keyB)
    }

    // MARK: - 上拉超时

    func testAsyncTimeout() async throws {
        let value = try await AsyncTimeout.run(seconds: 5) { 42 }
        XCTAssertEqual(value, 42)
        do {
            _ = try await AsyncTimeout.run(seconds: 0.05) { () async throws -> Int in
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return 1
            }
            XCTFail("应超时")
        } catch is AsyncTimeout.TimeoutError {
            // 预期
        }
    }
}
