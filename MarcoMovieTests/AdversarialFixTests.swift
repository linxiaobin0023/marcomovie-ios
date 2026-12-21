import XCTest
@testable import MarcoMovie

/// 对抗审查 P0/P1 回归测试（合成数据）。
final class AdversarialFixTests: XCTestCase {

    // MARK: - 看门狗预算

    func testFirstFrameBudget() {
        // mpv：无进展 10s 即切（不再 25s 死等），有进展 18s。
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .mpv, noProgress: true, downloadSpeed: 0), 10)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .mpv, noProgress: false, downloadSpeed: 0), 18)
        // AVPlayer：accessLog 到达前给满 12s（盖住 2.4MB 尾部 moov 慢代理窗口），有进展/下载中给 14s，高速下载给 15s。
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: true, downloadSpeed: 0), 12)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: true,
            downloadSpeed: 512 * 1024), 15)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: false, downloadSpeed: 0), 14)
        // 纯音频后缀判定（有声无画快检豁免）。
        XCTAssertTrue(AVPlayerEngine.isAudioOnlyFormat(
            PlayResult(url: "https://example.com/a.mp3", headers: [:], format: nil)))
        XCTAssertTrue(AVPlayerEngine.isAudioOnlyFormat(
            PlayResult(url: "https://example.com/stream", headers: [:], format: "aac")))
        XCTAssertFalse(AVPlayerEngine.isAudioOnlyFormat(
            PlayResult(url: "https://example.com/play.m3u8", headers: [:], format: "m3u8")))
        XCTAssertFalse(AVPlayerEngine.isAudioOnlyFormat(
            PlayResult(url: "https://example.com/play.mp4", headers: [:], format: "mp4")))
        // 另一引擎已在失败记忆中：严禁乒乓切回。
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 12, budget: 8, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: true,
            otherEngineKnownFailed: true), .timeoutError)
    }

    // MARK: - 备份脱敏

    func testRedactorBareTokenExtDropped() {
        let bare = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturepart123"
        XCTAssertNil(SensitiveDataRedactor.scrubExtString(bare))
        XCTAssertNil(SensitiveDataRedactor.scrubExtString(
            "sessionid=abc123; uid=42; cid=xyz"))
        // 普通短 ext 不误伤。
        XCTAssertEqual(SensitiveDataRedactor.scrubExtString("site-key-1"),
                       "site-key-1")
    }

    func testRedactorDoubleEncoded() {
        let encoded = "%7B%22token%22%3A%22abc123%22%2C%22url%22%3A%22https%3A%2F%2Fexample.com%22%7D"
        let scrubbed = SensitiveDataRedactor.scrubExtString(encoded) ?? ""
        XCTAssertFalse(scrubbed.contains("abc123"))
        let url = "https://example.com/api?next=https%253A%252F%252Finner.example.com%252F%253Ftoken%253Dleakme&ac=list"
        let scrubbedURL = SensitiveDataRedactor.scrubURLString(url)
        XCTAssertFalse(scrubbedURL.contains("leakme"))
        XCTAssertTrue(scrubbedURL.contains("ac=list"))
    }

    func testRedactorPathCredentialsAndExpandedKeys() {
        let url = "https://example.com/token/abcdef123456/play.m3u8?jwt=abc&sid=xyz&ac=list"
        let scrubbed = SensitiveDataRedactor.scrubURLString(url)
        XCTAssertFalse(scrubbed.contains("abcdef123456"))
        XCTAssertFalse(scrubbed.contains("jwt="))
        XCTAssertFalse(scrubbed.contains("sid="))
        XCTAssertTrue(scrubbed.contains("ac=list"))
        XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey("BDUSS"))
        XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey("X-CSRF-Token"))
        XCTAssertTrue(SensitiveDataRedactor.isSensitiveKey("client_secret"))
        XCTAssertFalse(SensitiveDataRedactor.isSensitiveKey("siteKey"))
    }

    // MARK: - 凭据桥启动必扫

    func testCloudCookieBridgePurgeOnEmptyAccounts() throws {
        CspCloudCookieBridge.resetTrackingForTests()
        defer { CspCloudCookieBridge.resetTrackingForTests() }
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mm-bridge-purge-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        // 预置残留文件（模拟删账号后重启，内存跟踪已丢失）。
        let residual = tmpDir.appendingPathComponent("external/TV/quark_cookie.txt")
        try FileManager.default.createDirectory(
            at: residual.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try "stale".write(to: residual, atomically: true, encoding: .utf8)
        // 无账号 sync 也必须清残留。
        CspCloudCookieBridge.sync(accounts: [], workDir: tmpDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: residual.path))
        let payload = CspCloudCookieBridge.initialPayloadJSON(accounts: [])
        XCTAssertNotNil(payload)
        XCTAssertTrue(payload?.contains("\"quark\":\"\"") ?? false)
    }

    // MARK: - parses 不跨订阅

    func testParsesNoCrossSubscription() {
        var config = SourceConfig(name: "源", kind: .httpCms,
                                  api: "https://example.com/api")
        config.subscriptionId = nil
        XCTAssertTrue(PlayParseResolver.parses(for: config).isEmpty)
        config.subscriptionId = UUID()
        XCTAssertTrue(PlayParseResolver.parses(for: config).isEmpty)
    }

    // MARK: - 下载路径净化 / m3u8 假成功

    func testDownloadSafePathAndM3U8() {
        let url = DownloadManager.safeDownloadFileURL(
            fileName: "../../store.json")
        XCTAssertEqual(url?.lastPathComponent, "store.json")
        XCTAssertTrue(url?.path.contains("/Downloads/") ?? false)
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: ".."))
        XCTAssertTrue(DownloadManager.isM3U8(
            url: "https://example.com/live/index.m3u8?token=x"))
        XCTAssertTrue(DownloadManager.isM3U8(
            url: "https://example.com/play",
            contentType: "application/vnd.apple.mpegurl"))
        XCTAssertTrue(DownloadManager.isM3U8(
            url: "https://example.com/play.mp4",
            headData: Data("#EXTM3U\n#EXT-X-VERSION:3".utf8)))
        XCTAssertFalse(DownloadManager.isM3U8(
            url: "https://example.com/movie.mp4",
            headData: Data([0, 0, 0, 24, 102, 116, 121, 112])))
    }

    // MARK: - AsyncTimeout 不响应取消也超时

    func testAsyncTimeoutNonCancellableOperation() async {
        let start = Date()
        do {
            _ = try await AsyncTimeout.run(seconds: 0.1) { () async throws -> Int in
                // 不响应取消的阻塞等待（模拟 JS queue 卡死）。
                Thread.sleep(forTimeInterval: 2)
                return 1
            }
            XCTFail("应超时")
        } catch is AsyncTimeout.TimeoutError {
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        } catch {
            XCTFail("错误类型不对: \(error)")
        }
    }

    // MARK: - 海报 URL scheme 白名单

    // MARK: - Web 解析器健康排序（真源回归：可用解析器排第 7，只试前 2 必挂）

    func testOrderedWebParsersPreferredFirst() {
        let parsers = (1...8).map {
            ParseConfig(name: "p\($0)", type: 0, url: "https://p\($0).test/?url=")
        }
        let ordered = PlayParseResolver.orderedWebParsers(
            parsers, preferredURL: "https://p7.test/?url=")
        XCTAssertEqual(ordered.map(\.name),
                       ["p7", "p1", "p2", "p3", "p4", "p5", "p6", "p8"])
        XCTAssertEqual(PlayParseResolver.orderedWebParsers(parsers, preferredURL: nil)
            .map(\.name), parsers.map(\.name))
        XCTAssertEqual(PlayParseResolver.orderedWebParsers(
            parsers, preferredURL: "https://none.test/?url=").map(\.name),
            parsers.map(\.name))
    }

    func testPosterURLSchemeWhitelist() {
        XCTAssertNil(PosterView.normalizedURL("file:///etc/passwd"))
        XCTAssertNil(PosterView.normalizedURL("javascript://example.com/x"))
        XCTAssertNotNil(PosterView.normalizedURL("https://example.com/a.jpg"))
        XCTAssertNotNil(PosterView.normalizedURL("//example.com/a.jpg"))
    }

    // MARK: - 失败记忆分级持久化（24h 解码不兼容 vs 30m 瞬时网络错）

    func testEngineFailureMemoryPersistentVsTransient() {
        EngineFailureMemory.resetForTests()
        defer { EngineFailureMemory.resetForTests() }

        XCTAssertTrue(EngineFailureMemory.isPersistentFailureMessage("无画面（仅音频），切换引擎"))
        XCTAssertFalse(EngineFailureMemory.isPersistentFailureMessage("resource unavailable"))
        XCTAssertFalse(EngineFailureMemory.isPersistentFailureMessage(nil))

        let hevcLine = PlayResult(url: "https://cdn.test/play/0.m3u8?line=4K-Y", headers: [:], format: "m3u8")
        let transientLine = PlayResult(url: "https://cdn.test/play/0.mp4?line=V", headers: [:], format: "mp4")

        EngineFailureMemory.recordFailure(kind: .avPlayer, result: hevcLine, persistent: true)
        EngineFailureMemory.recordFailure(kind: .avPlayer, result: transientLine, persistent: false)
        XCTAssertTrue(EngineFailureMemory.isKnownFailed(kind: .avPlayer, result: hevcLine))
        XCTAssertTrue(EngineFailureMemory.isKnownFailed(kind: .avPlayer, result: transientLine))

        // 模拟冷重启：持久化条目存活，瞬时网络错自动清空。
        EngineFailureMemory.reloadFromDiskForTests()
        XCTAssertTrue(EngineFailureMemory.isKnownFailed(kind: .avPlayer, result: hevcLine))
        XCTAssertFalse(EngineFailureMemory.isKnownFailed(kind: .avPlayer, result: transientLine))
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hevcLine, preferMPV: false), .mpv)

        // 手动切回成功后彻底清除持久化失败记录。
        EngineFailureMemory.recordSuccess(kind: .avPlayer, result: hevcLine)
        EngineFailureMemory.reloadFromDiskForTests()
        XCTAssertFalse(EngineFailureMemory.isKnownFailed(kind: .avPlayer, result: hevcLine))
    }

    // MARK: - 按源偏好快线记忆

    func testPreferredLineStorePerSource() {
        PreferredLineStore.resetForTests()
        defer { PreferredLineStore.resetForTests() }

        let srcA = UUID()
        let srcB = UUID()
        let lines = [
            PlayLine(id: "l0", name: "官方V", episodes: []),
            PlayLine(id: "l1", name: "官方S", episodes: []),
            PlayLine(id: "l2", name: "专享U", episodes: []),
        ]
        XCTAssertNil(PreferredLineStore.preferredLineIndex(in: lines, for: srcA))

        PreferredLineStore.record(lineName: "官方S", for: srcA)
        XCTAssertEqual(PreferredLineStore.preferredLineIndex(in: lines, for: srcA), 1)
        XCTAssertNil(PreferredLineStore.preferredLineIndex(in: lines, for: srcB))

        // 换到不含该线路名的新剧时安全回落 nil。
        let otherLines = [PlayLine(id: "x0", name: "备用A", episodes: [])]
        XCTAssertNil(PreferredLineStore.preferredLineIndex(in: otherLines, for: srcA))
    }

    // MARK: - 死线自动顺延换线策略

    func testLineFailoverPolicy() {
        let lines = [
            PlayLine(id: "0", name: "L0", episodes: [PlayEpisode(id: "0-1", title: "第1集", urlHint: "u0")]),
            PlayLine(id: "1", name: "L1", episodes: [PlayEpisode(id: "1-1", title: "第1集", urlHint: "u1")]),
            PlayLine(id: "2", name: "L2", episodes: [PlayEpisode(id: "2-1", title: "第01集", urlHint: "u2")]),
            PlayLine(id: "3", name: "L3", episodes: [PlayEpisode(id: "3-1", title: "第1集", urlHint: "u3")]),
        ]
        // L1 失败 -> 顺延到 L2（按集序号兜底匹配「第01集」）。
        let hop1 = LineFailoverPolicy.nextCandidate(
            lines: lines, currentLineIndex: 1, episodeTitle: "第1集",
            episodeIndex: 0, triedLineNames: ["L1"], switchesSoFar: 0)
        XCTAssertEqual(hop1?.lineIndex, 2)
        XCTAssertEqual(hop1?.episode.title, "第01集")

        // L2 再失败 -> 顺延到 L3（第 2 次自动换线，精确匹配集名）。
        let hop2 = LineFailoverPolicy.nextCandidate(
            lines: lines, currentLineIndex: 2, episodeTitle: "第1集",
            episodeIndex: 0, triedLineNames: ["L1", "L2"], switchesSoFar: 1)
        XCTAssertEqual(hop2?.lineIndex, 3)

        // 达到上限 maxAutoSwitches(2) 后止损，防止断网死循环。
        let hop3 = LineFailoverPolicy.nextCandidate(
            lines: lines, currentLineIndex: 3, episodeTitle: "第1集",
            episodeIndex: 0, triedLineNames: ["L1", "L2", "L3"], switchesSoFar: 2)
        XCTAssertNil(hop3)

        // 单线路剧集无候选。
        XCTAssertNil(LineFailoverPolicy.nextCandidate(
            lines: [lines[0]], currentLineIndex: 0, episodeTitle: "第1集",
            episodeIndex: 0, triedLineNames: ["L0"], switchesSoFar: 0))
    }

    // MARK: - 过期临时目录后台清理

    func testTempStorageCleanerOnlyRemovesStaleTargets() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("mm-clean-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-7200)
        let oldZero = sandbox.appendingPathComponent("zero-lazy-old", isDirectory: true)
        let freshZero = sandbox.appendingPathComponent("zero-lazy-fresh", isDirectory: true)
        let oldShot = sandbox.appendingPathComponent("mm-shot-123.jpg")
        let oldOther = sandbox.appendingPathComponent("keep-me.txt")

        try fm.createDirectory(at: oldZero, withIntermediateDirectories: true)
        try fm.createDirectory(at: freshZero, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: oldShot)
        try Data("y".utf8).write(to: oldOther)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldZero.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldShot.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldOther.path)

        let removed = TempStorageCleaner.cleanStaleTempItems(in: sandbox, olderThan: 3600, now: now)
        XCTAssertEqual(removed, 2)
        XCTAssertFalse(fm.fileExists(atPath: oldZero.path))
        XCTAssertFalse(fm.fileExists(atPath: oldShot.path))
        XCTAssertTrue(fm.fileExists(atPath: freshZero.path))
        XCTAssertTrue(fm.fileExists(atPath: oldOther.path))
    }
}
