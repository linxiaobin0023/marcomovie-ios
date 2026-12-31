import XCTest
@testable import MarcoMovie

/// 对抗审查 P0/P1 回归测试（合成数据）。
final class AdversarialFixTests: XCTestCase {

    // MARK: - 看门狗预算

    func testFirstFrameBudget() {
        // mpv：无进展 10s 即切（不再 25s 死等），有进展 18s。
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .mpv, noProgress: true, downloadSpeed: 0), 7)
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .mpv, noProgress: false, downloadSpeed: 0), 18)
        // AVPlayer：accessLog 到达前给满 12s（盖住 2.4MB 尾部 moov 慢代理窗口），有进展/下载中给 14s，高速下载给 15s。
        XCTAssertEqual(PlaybackSignals.firstFrameBudget(
            kind: .avPlayer, noProgress: true, downloadSpeed: 0), 8)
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

    func testWatchdogNeverTimesOutWithDownloadSpeed() {
        // 有加载速度：等再久也不切引擎/报错（9.7GB 夸克原画误杀回归）。
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 120, budget: 7, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: true,
            continuousNoProgress: 0, downloadSpeed: 2 * 1024 * 1024), .wait)
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 120, budget: 7, allowAutoSwitch: false,
            hasFirstFrame: false, wantsToPlay: true,
            continuousNoProgress: 120, downloadSpeed: 2 * 1024 * 1024), .wait)
        // 连续无进展满预算才动作；中途有进展清零后不动作。
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 120, budget: 7, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: true,
            continuousNoProgress: 7, downloadSpeed: 0), .switchEngine)
        XCTAssertEqual(PlaybackSignals.watchdogAction(
            waited: 120, budget: 7, allowAutoSwitch: true,
            hasFirstFrame: false, wantsToPlay: true,
            continuousNoProgress: 3, downloadSpeed: 0), .wait)
    }

    func testMediaItemDedupAndSourceMergeUniqueIds() {
        let a = MediaItem(id: "1", title: "甲")
        let dup = MediaItem(id: "1", title: "甲")
        let sameIdOther = MediaItem(id: "1", title: "乙")
        XCTAssertEqual(MediaItemDedup.unique([a, dup, sameIdOther]).count, 2)
        XCTAssertEqual(Set(MediaItemDedup.renderKeys([a, sameIdOther])).count, 2)
        // 同订阅 siteKey 相同但 name 不同是不同变体：都保留、
        // UUID 不复用（上一批按 key 折叠致花卷4K 刷新后消失、
        // 存量重复 id 又被切换列表藏行，真机仍选不中）。
        let sub = UUID()
        let old = SourceConfig(name: "花卷", kind: .cspJar, api: "csp_X",
                               siteKey: "k1", subscriptionId: sub)
        let n1 = SourceConfig(name: "花卷", kind: .cspJar, api: "csp_X",
                              siteKey: "k1", subscriptionId: sub)
        let n2 = SourceConfig(name: "花卷副本", kind: .cspJar, api: "csp_X",
                              siteKey: "k1", subscriptionId: sub)
        let merged = SubscriptionImporter.merge(existing: [old],
                                                subscriptionId: sub,
                                                newSites: [n1, n2])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first?.id, old.id)
        XCTAssertEqual(Set(merged.map(\.id)).count, 2)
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
        // 路径穿越直接拒绝，合法相对子目录（多文件 BT 种子）保留层级且严格落在 Downloads 内。
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "../../store.json"))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: ".."))
        let nested = DownloadManager.safeDownloadFileURL(fileName: "Movie/Movie.mkv")
        XCTAssertEqual(nested?.lastPathComponent, "Movie.mkv")
        XCTAssertTrue(nested?.path.hasSuffix("/Downloads/Movie/Movie.mkv") ?? false)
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

        // 手动切换线路匹配对应集（精确集名 > 集序号兜底 > 首集）。
        let lineNumeric = PlayLine(id: "n", name: "LN", episodes: [
            PlayEpisode(id: "n1", title: "第01集", urlHint: "u1"),
            PlayEpisode(id: "n2", title: "第02集", urlHint: "u2"),
        ])
        XCTAssertEqual(
            LineFailoverPolicy.matchingEpisode(in: lineNumeric, episodeTitle: "第02集", episodeIndex: 0)?.id,
            "n2"
        )
        XCTAssertEqual(
            LineFailoverPolicy.matchingEpisode(in: lineNumeric, episodeTitle: "第2集", episodeIndex: 1)?.id,
            "n2"
        )
        XCTAssertEqual(
            LineFailoverPolicy.matchingEpisode(in: lineNumeric, episodeTitle: "番外", episodeIndex: 99)?.id,
            "n1"
        )
    }

    func testPlayErrorTextFriendly() {
        // 夸克 save 404 = 分享失效/被删，不是登录问题。
        XCTAssertTrue(PlayErrorText.friendly(
            "结果为空：[quark](save) 夸克接口异常：HTTP 404").contains("分享已失效"))
        XCTAssertTrue(PlayErrorText.friendly(
            "[quark](save) 夸克接口异常：HTTP 401").contains("重新扫码"))
        XCTAssertTrue(PlayErrorText.friendly(
            "结果为空：CSP detail 返回空 list").contains("已下架"))
        // 无法判定原样透传。
        XCTAssertEqual(PlayErrorText.friendly("网络超时"), "网络超时")
        // 详情空文案不露内部说法，给继续/换源出路。
        let detailEmpty = PlayErrorText.friendly("结果为空：CSP detail 返回空 list")
        XCTAssertFalse(detailEmpty.contains("CSP"))
        XCTAssertFalse(detailEmpty.contains("list"))
        XCTAssertTrue(detailEmpty.contains("换个源"))
        XCTAssertFalse(PlayErrorText.friendly("结果为空：CSP play 返回空 url")
            .contains("url"))
        // 网盘线集名带后缀时按序号匹配（夸克 E01 vs 百度 S01E01）。
        let baidu = PlayLine(id: "b", name: "百度原画", episodes: [
            PlayEpisode(id: "b1", title: "[3.8GB]S01E01.mp3", urlHint: "u"),
        ])
        XCTAssertEqual(LineFailoverPolicy.nextCandidate(
            lines: [PlayLine(id: "q", name: "夸克原画", episodes: [
                PlayEpisode(id: "q1", title: "[3.8GB]E01.mp3", urlHint: "u")]), baidu],
            currentLineIndex: 0, episodeTitle: "[3.8GB]E01.mp3",
            episodeIndex: 0, triedLineNames: ["夸克原画"], switchesSoFar: 0)?.episode.id,
            "b1")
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

    // MARK: - 下一集末尾 35s 真预缓冲窗口 + AVQueuePlayer 零重载接管

    func testShouldPrebufferNextEpisodeWindow() {
        // 45 分钟正片：剩余 40s 不触发，剩余 35s 及以内触发。
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2570, duration: 2700, outroStart: 0))
        XCTAssertTrue(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2660, duration: 2700, outroStart: 0))
        XCTAssertTrue(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2665, duration: 2700, outroStart: 0))
        // 设了片尾跳过点（2580s）：按片尾点前 35s 提前触发。
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2450, duration: 2700, outroStart: 2580))
        XCTAssertTrue(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 2550, duration: 2700, outroStart: 2580))
        // 短视频（15s）：播过半（剩余 <= 7.5s）触发。
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 6, duration: 15, outroStart: 0))
        XCTAssertTrue(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 8, duration: 15, outroStart: 0))
        // 未起播或极短/未知时长不触发。
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 0, duration: 2700, outroStart: 0))
        XCTAssertFalse(PlaybackSignals.shouldPrebufferNextEpisode(
            currentTime: 5, duration: 8, outroStart: 0))
    }

    @MainActor
    func testAVPlayerEngineQueuePrebufferAndAdvance() {
        let engine = AVPlayerEngine()
        defer { engine.stop() }
        let ep1 = PlayResult(url: "https://example.com/ep1.mp4", headers: [:], format: "mp4")
        let ep2 = PlayResult(url: "https://example.com/ep2.mp4", headers: [:], format: "mp4")

        engine.load(result: ep1, startAt: 0)
        XCTAssertEqual(engine.player.actionAtItemEnd, .pause)
        XCTAssertEqual(engine.player.items().count, 1)

        // 排入下一集预缓冲队列。
        engine.prebufferNext(result: ep2)
        XCTAssertEqual(engine.queuedNextURL, ep2.url)
        XCTAssertEqual(engine.player.items().count, 2)
        let queuedItem = engine.player.items().last

        // 切到 ep2（startAt=0）：零重载 advanceToNextItem 直接复用同一个 AVPlayerItem 实例！
        engine.load(result: ep2, startAt: 0)
        XCTAssertNil(engine.queuedNextURL)
        XCTAssertEqual(engine.loadedURL, ep2.url)
        XCTAssertTrue(engine.player.currentItem === queuedItem)

        // stop() 彻底清空队列与预缓冲。
        engine.prebufferNext(result: ep1)
        XCTAssertEqual(engine.queuedNextURL, ep1.url)
        engine.stop()
        XCTAssertNil(engine.queuedNextURL)
        XCTAssertTrue(engine.player.items().isEmpty)
    }

    // MARK: - 线路并发测速探针（200 / 302 / 502）

    func testLineProbeFirstByteLatency() async {
        // 无效地址直接返回失败。
        let invalid = await PlayURLPreResolver.probeFirstByteLatency(
            result: PlayResult(url: "not-a-url", headers: [:], format: nil),
            timeout: 1.0)
        XCTAssertEqual(invalid, .failed(statusCode: nil))

        // 真实回环 HTTP 服务：覆盖 200 可达、302->200 跳转可达、502 失败码识别。
        guard let server = LocalProbeStubServer.start() else {
            XCTFail("本地测速测试服务启动失败")
            return
        }
        defer { server.stop() }

        let ok = await PlayURLPreResolver.probeFirstByteLatency(
            result: PlayResult(url: "http://127.0.0.1:\(server.port)/ok.mp4", headers: [:], format: "mp4"),
            timeout: 2.0)
        if case .reachable(let ms) = ok {
            XCTAssertGreaterThan(ms, 0)
            XCTAssertLessThan(ms, 2000)
        } else {
            XCTFail("期望 reachable，实际 \(ok)")
        }

        let redir = await PlayURLPreResolver.probeFirstByteLatency(
            result: PlayResult(url: "http://127.0.0.1:\(server.port)/redir.mp4", headers: [:], format: "mp4"),
            timeout: 2.0)
        if case .reachable(let ms) = redir {
            XCTAssertGreaterThan(ms, 0)
        } else {
            XCTFail("期望 302 跳转 reachable，实际 \(redir)")
        }

        let bad = await PlayURLPreResolver.probeFirstByteLatency(
            result: PlayResult(url: "http://127.0.0.1:\(server.port)/bad.mp4", headers: [:], format: "mp4"),
            timeout: 2.0)
        XCTAssertEqual(bad, .failed(statusCode: 502))
    }

    // MARK: - 多文件 BT 下载子目录路径安全校验 + 旧版悬浮 dock 幂等计数

    func testSafeDownloadFileURLPreservesSubdirectoriesAndBlocksTraversal() {
        let single = DownloadManager.safeDownloadFileURL(fileName: "movie.mp4")
        XCTAssertNotNil(single)
        XCTAssertTrue(single?.path.hasSuffix("/Downloads/movie.mp4") == true)

        // 多文件 BT 种子带子目录必须保留相对层级（否则完成后找不到本地文件）。
        let nested = DownloadManager.safeDownloadFileURL(fileName: "MovieFolder/CD1/Movie.mkv")
        XCTAssertNotNil(nested)
        XCTAssertTrue(nested?.path.hasSuffix("/Downloads/MovieFolder/CD1/Movie.mkv") == true)

        // 路径穿越、空段、绝对路径必须一律拒绝。
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "../../store.json"))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "Movie/../../store.json"))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "/etc/passwd"))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "Movie//a.mp4"))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: "."))
        XCTAssertNil(DownloadManager.safeDownloadFileURL(fileName: ""))
    }

    @MainActor
    func testLegacyDockStateIdempotentHideShow() {
        let dock = LegacyDockState()
        XCTAssertFalse(dock.isHidden)

        let pageA = UUID()
        let pageB = UUID()
        dock.hide(pageA)
        dock.hide(pageA) // 重复 onAppear 不漂移
        XCTAssertTrue(dock.isHidden)

        dock.hide(pageB) // 二级页再推三级页
        dock.show(pageA) // 上一级 onDisappear 不误恢复底栏
        XCTAssertTrue(dock.isHidden)

        dock.show(pageB) // 退回根页恢复显示
        XCTAssertFalse(dock.isHidden)
    }

    // MARK: - 冷启动懒加载守卫：MPVRuntime 按需 dlopen + existingEngine 零实例化

    func testLazyRuntimeDlopenAndExistingEngineGuard() {
        // 未主动请求前不应预实例化冷门引擎（如 .python）
        XCTAssertNil(EngineRegistry.shared.existingEngine(for: .python))

        // 冷启动阶段不应提前 dlopen MPVRuntime
        XCTAssertFalse(MPVPlayerEngine.isRuntimeLoaded, "冷启动阶段不应提前加载 MPVRuntime.framework")
        if let mpvResult = MPVPlayerEngine.runRuntimeSelfTest() {
            XCTAssertTrue(mpvResult.ok, "MPVRuntime.framework 按需 dlopen 自检失败: \(mpvResult.detail)")
            XCTAssertTrue(MPVPlayerEngine.isRuntimeLoaded)
        }

        XCTAssertFalse(NativeJvmRuntime.isRuntimeLoaded, "冷启动阶段不应提前加载 CSPRuntime.framework")
        if let cspResult = NativeJvmRuntime.runRuntimeSelfTest() {
            XCTAssertTrue(cspResult.ok, "CSPRuntime.framework 按需 dlopen 自检失败: \(cspResult.detail)")
            XCTAssertTrue(NativeJvmRuntime.isRuntimeLoaded)
        }
    }

    // MARK: - Phase 1+2 流畅性与零阻塞回归守卫

    func testPlaybackTimelineIsolationAndInterpolation() {
        let engine = AVPlayerEngine()
        var engineChangeCount = 0
        let cancellable = engine.objectWillChange.sink { _ in
            engineChangeCount += 1
        }
        defer { cancellable.cancel() }

        // 高频时间/缓冲/网速更新走独立 PlaybackTimeline，绝不触发 AVPlayerEngine.objectWillChange。
        var timelineChangeCount = 0
        let tlCancellable = engine.timeline.objectWillChange.sink { _ in
            timelineChangeCount += 1
        }
        defer { tlCancellable.cancel() }

        engine.timeline.updateCurrentTime(10.0)
        engine.timeline.updateCurrentTime(10.02) // 小于 0.05s 阈值应被去重
        engine.timeline.updateBufferedTime(30.0)
        engine.timeline.updateBufferedTime(30.2) // 小于 0.5s 阈值应被去重
        engine.timeline.updateDownloadSpeed(500_000)
        engine.timeline.updateDownloadSpeed(501_000) // 小于 4KB 阈值应被去重

        XCTAssertEqual(engineChangeCount, 0, "高频时间轴更新不得触发宿主引擎全树广播")
        XCTAssertEqual(timelineChangeCount, 3, "去重后应仅发布 3 次实质变化")
        XCTAssertEqual(engine.currentTime, 10.0, accuracy: 0.01)
        XCTAssertEqual(engine.bufferedTime, 30.0, accuracy: 0.01)
        XCTAssertEqual(engine.downloadSpeed, 500_000, accuracy: 1)

        // 暂停态不外推，播放态线性外推且有上限保护。
        XCTAssertEqual(engine.timeline.interpolatedTime(isPlaying: false, rate: 2.0), 10.0, accuracy: 0.01)
        let interp = engine.timeline.interpolatedTime(isPlaying: true, rate: 2.0)
        XCTAssertGreaterThanOrEqual(interp, 10.0)
        XCTAssertLessThanOrEqual(interp, 12.5)
    }

    func testDoubanNormalizeFastMatchesFullwidthAndCase() {
        XCTAssertEqual(DoubanRatingService.normalize("ＡＢＣ　１２３：新聊斋！"), "abc123新聊斋")
        XCTAssertEqual(DoubanRatingService.normalize("Spider-Man: No Way Home"), "spidermannowayhome")
        XCTAssertEqual(DoubanRatingService.cacheKey(title: "流浪地球2", year: "2023-01-22"), "流浪地球2|2023")
    }

    func testLocalCacheAsyncLookupAndMemoryFastPath() async {
        let key = "phase2-async-\(UUID().uuidString)"
        let payload = ["a", "b", "c"]
        LocalCache.shared.store(payload, namespace: "test_async", key: key, ttl: 60, staleTTL: 120)
        if case .fresh(let mem) = LocalCache.shared.lookupMemory(namespace: "test_async", key: key, as: [String].self) {
            XCTAssertEqual(mem, payload)
        } else {
            XCTFail("期望 L1 内存缓存命中 fresh")
        }
        // 清理 L1 后验证 lookupAsync 从 L2 磁盘异步恢复且线程安全。
        try? await Task.sleep(nanoseconds: 150_000_000)
        let result = await LocalCache.shared.lookupAsync(namespace: "test_async", key: key, as: [String].self)
        if case .fresh(let fetched) = result {
            XCTAssertEqual(fetched, payload)
        } else {
            XCTFail("期望 lookupAsync 返回 fresh")
        }
        LocalCache.shared.remove(namespace: "test_async", key: key)
    }

    func testPosterCanonicalTierAndDiskThumbHit() {
        // 三档化（2026-12-31）：小图行 240 / 海报卡 480 / 大图 960。
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(180), 240)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(240), 240)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(300), 480)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(420), 480)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(480), 480)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(960), 960)
        XCTAssertEqual(PosterImageCache.canonicalMaxPixel(2000), 960)

        let opaqueURL = URL(string: "https://example.com/poster-phase3-\(UUID().uuidString).jpg")!
        let alphaURL = URL(string: "https://example.com/poster-alpha-\(UUID().uuidString).png")!
        defer {
            PosterImageLoader.shared.removeDiskThumbForTests(url: opaqueURL, maxPixel: 480)
            PosterImageLoader.shared.removeDiskThumbForTests(url: alphaURL, maxPixel: 480)
            PosterImageCache.shared.removeAllForTests()
        }

        let opaqueFormat = UIGraphicsImageRendererFormat()
        opaqueFormat.opaque = true
        opaqueFormat.scale = 1
        let opaqueImg = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 36), format: opaqueFormat).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 36))
        }
        let alphaFormat = UIGraphicsImageRendererFormat()
        alphaFormat.opaque = false
        alphaFormat.scale = 1
        let alphaImg = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 36), format: alphaFormat).image { ctx in
            UIColor.systemRed.withAlphaComponent(0.35).setFill()
            ctx.fill(CGRect(x: 4, y: 4, width: 16, height: 28))
        }

        PosterImageLoader.shared.persistThumbSyncForTests(opaqueImg, for: opaqueURL, maxPixel: 480)
        PosterImageLoader.shared.persistThumbSyncForTests(alphaImg, for: alphaURL, maxPixel: 480)
        PosterImageCache.shared.removeAllForTests()

        // 模拟冷重启后跨尺寸命中：存 480，用 420 / 240 / 180 / 960(预览) 全部直出，零网络。
        XCTAssertTrue(PosterImageLoader.shared.hasDiskThumb(url: opaqueURL, maxPixel: 420))
        XCTAssertNotNil(PosterImageLoader.shared.loadThumbSyncIfCached(url: opaqueURL, maxPixel: 420))
        XCTAssertNotNil(PosterImageCache.shared.image(for: opaqueURL, maxPixel: 180))
        XCTAssertNotNil(PosterImageCache.shared.image(for: opaqueURL, maxPixel: 240))
        XCTAssertNotNil(PosterImageCache.shared.image(for: opaqueURL, maxPixel: 480))
        XCTAssertNotNil(PosterImageCache.shared.bestAvailableImage(for: opaqueURL, maxPixel: 960))

        // 含透明通道的海报同样持久化落盘并命中。
        XCTAssertNotNil(PosterImageLoader.shared.loadThumbSyncIfCached(url: alphaURL, maxPixel: 420))
    }

    func testLazySecretVaultDecryptionSkipsDecryptOnDecode() throws {
        var settings = AppSettings()
        settings.aiBaseURL = "https://api.deepseek.com/v1"
        settings.aiAPIKey = "sk-lazy-key-999"
        settings.aiModel = "deepseek-chat"
        settings.webdavPassword = "wd-lazy-password"
        let settingsData = try JSONEncoder().encode(settings)

        let account = CloudAccount(kind: .quark, name: "夸克测试", secrets: ["cookie": "qk-lazy-cookie"])
        let accountData = try JSONEncoder().encode(account)

        // 清空进程内明/密文缓存，完整模拟冷启动首次解码 store.json。
        SecretVault.clearCachesForTests()
        let beforeDecode = SecretVault.decryptInvocationCountForTests

        let decodedSettings = try JSONDecoder().decode(AppSettings.self, from: settingsData)
        let decodedAccount = try JSONDecoder().decode(CloudAccount.self, from: accountData)
        XCTAssertTrue(decodedSettings.hasConfiguredAIAPIKey)
        // 未碰凭据直接重新落盘也不触发解密。
        let reEncodedSettings = try JSONEncoder().encode(decodedSettings)
        let reEncodedAccount = try JSONEncoder().encode(decodedAccount)
        XCTAssertEqual(SecretVault.decryptInvocationCountForTests, beforeDecode,
                       "冷启解码与未改密文重编码不应触发 AES-GCM/Keychain 解密")
        XCTAssertFalse((String(data: reEncodedSettings, encoding: .utf8) ?? "").contains("sk-lazy-key-999"))
        XCTAssertFalse((String(data: reEncodedAccount, encoding: .utf8) ?? "").contains("qk-lazy-cookie"))

        // 真正读取凭据时按需解密且返回正确明文，Equatable 语义与原值一致。
        XCTAssertEqual(decodedSettings.aiAPIKey, "sk-lazy-key-999")
        XCTAssertEqual(decodedSettings.webdavPassword, "wd-lazy-password")
        XCTAssertEqual(decodedAccount.secrets["cookie"], "qk-lazy-cookie")
        XCTAssertEqual(decodedSettings, settings)
        XCTAssertEqual(decodedAccount, account)
        XCTAssertGreaterThan(SecretVault.decryptInvocationCountForTests, beforeDecode)

        // Keychain 无条目/无权限（无签名测试 -34018 / -4）允许降级 vault.key；锁屏等瞬时错严禁覆盖旧钥。
        XCTAssertTrue(SecretVault.canGenerateNewKey(forKeychainStatus: errSecItemNotFound))
        XCTAssertTrue(SecretVault.canGenerateNewKey(forKeychainStatus: errSecMissingEntitlement))
        XCTAssertTrue(SecretVault.canGenerateNewKey(forKeychainStatus: errSecUnimplemented))
        XCTAssertFalse(SecretVault.canGenerateNewKey(forKeychainStatus: errSecInteractionNotAllowed))
        XCTAssertFalse(SecretVault.canGenerateNewKey(forKeychainStatus: errSecAuthFailed))
    }

    func testPlayerHardwareDecodeSettingsAndMPVTuningOptions() throws {
        // 1. 默认开启 mpv 硬解；旧版 JSON 缺失字段向后兼容默认 true；false 可正常持久化。
        XCTAssertTrue(AppSettings().mpvHardwareDecode)
        let legacyDecoded = try JSONDecoder().decode(AppSettings.self, from: Data("{\"preferMPVPlayer\":true}".utf8))
        XCTAssertTrue(legacyDecoded.mpvHardwareDecode)
        var disabled = AppSettings()
        disabled.mpvHardwareDecode = false
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(disabled))
        XCTAssertFalse(roundTrip.mpvHardwareDecode)
        XCTAssertNotEqual(disabled, AppSettings())

        // 2. 选项构造与 hwdec-current 状态标签映射。
        XCTAssertEqual(MPVPlayerEngine.hardwareDecodeOption(enabled: true, isSimulator: false), "videotoolbox,videotoolbox-copy")
        XCTAssertEqual(MPVPlayerEngine.hardwareDecodeOption(enabled: false, isSimulator: false), "no")
        XCTAssertEqual(MPVPlayerEngine.hardwareDecodeOption(enabled: true, isSimulator: true), "no")
        XCTAssertEqual(MPVPlayerEngine.decodeModeLabel(hwdecCurrent: "videotoolbox"), "VT硬解")
        XCTAssertEqual(MPVPlayerEngine.decodeModeLabel(hwdecCurrent: "videotoolbox-copy"), "VT硬解")
        XCTAssertEqual(MPVPlayerEngine.decodeModeLabel(hwdecCurrent: "no"), "软解")
        XCTAssertEqual(MPVPlayerEngine.decodeModeLabel(hwdecCurrent: ""), "软解")
        XCTAssertEqual(MPVPlayerEngine.decodeModeLabel(hwdecCurrent: nil), "软解")

        let deviceOpts = Dictionary(uniqueKeysWithValues: MPVPlayerEngine.playbackTuningOptions(hardwareDecodeEnabled: true, isSimulator: false))
        XCTAssertEqual(deviceOpts["hwdec"], "videotoolbox,videotoolbox-copy")
        XCTAssertEqual(deviceOpts["hwdec-codecs"], "all")
        XCTAssertEqual(deviceOpts["scale"], "bilinear")
        XCTAssertEqual(deviceOpts["cscale"], "bilinear")
        XCTAssertEqual(deviceOpts["dscale"], "bilinear")
        XCTAssertEqual(deviceOpts["framedrop"], "vo")
        XCTAssertEqual(deviceOpts["vd-lavc-threads"], "0")
        XCTAssertEqual(deviceOpts["target-colorspace-hint"], "yes")

        let simOpts = Dictionary(uniqueKeysWithValues: MPVPlayerEngine.playbackTuningOptions(hardwareDecodeEnabled: true, isSimulator: true))
        XCTAssertEqual(simOpts["hwdec"], "no")
        XCTAssertNil(simOpts["target-colorspace-hint"])

        // 3. 真动态库校验：runRuntimeSelfTest 会把全部调优选项喂给真实 libmpv，确认零选项被拒。
        if let res = MPVPlayerEngine.runRuntimeSelfTest() {
            XCTAssertTrue(res.ok, "真实 libmpv 校验调优选项失败: \(res.detail)")
        }

        // 4. Info.plist 已开启 ProMotion 120Hz 高刷声明。
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MarcoMovie/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(plist["CADisableMinimumFrameDurationOnPhone"] as? Bool, true)
    }
}

/// 极简本地 POSIX Socket HTTP 桩（零外部依赖，仅单测测速探针用）。
private final class LocalProbeStubServer {
    let port: UInt16
    private let listenFD: Int32
    private var running = true

    private init(port: UInt16, listenFD: Int32) {
        self.port = port
        self.listenFD = listenFD
    }

    static func start() -> LocalProbeStubServer? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { Darwin.close(fd); return nil }
        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        let port = UInt16(bigEndian: assigned.sin_port)
        let server = LocalProbeStubServer(port: port, listenFD: fd)
        DispatchQueue.global(qos: .userInitiated).async { server.loop() }
        return server
    }

    private func loop() {
        while running {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if cfd < 0 { break }
            var buf = [UInt8](repeating: 0, count: 1024)
            let n = Darwin.read(cfd, &buf, buf.count)
            let req = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
            let response: String
            if req.contains("GET /redir.mp4") {
                response = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/ok.mp4\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if req.contains("GET /bad.mp4") {
                response = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                response = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 0-1/100\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
            }
            _ = response.withCString { Darwin.write(cfd, $0, strlen($0)) }
            Darwin.close(cfd)
        }
    }

    func stop() {
        running = false
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }
}


final class DetailFallbackPolicyTests: XCTestCase {
    func testMatchSameTitleSameYear() {
        let target = MediaItem(id: "a", title: "复仇者联盟", year: "2012")
        XCTAssertTrue(DetailFallbackPolicy.isMatch(
            candidate: MediaItem(id: "b", title: "复仇者联盟", year: "2012"),
            target: target))
        XCTAssertTrue(DetailFallbackPolicy.isMatch(
            candidate: MediaItem(id: "c", title: "复仇者 联盟!", year: nil),
            target: target))
        XCTAssertFalse(DetailFallbackPolicy.isMatch(
            candidate: MediaItem(id: "d", title: "复仇者联盟", year: "2015"),
            target: target))
        XCTAssertFalse(DetailFallbackPolicy.isMatch(
            candidate: MediaItem(id: "e", title: "复仇者联盟2", year: "2012"),
            target: target))
    }

    func testCandidateSourcesFilter() {
        let current = SourceConfig(name: "当前", kind: .httpCms, api: "https://a.example")
        let ok = SourceConfig(name: "可用", kind: .httpCms, api: "https://b.example")
        var disabled = SourceConfig(name: "停用", kind: .httpCms, api: "https://c.example")
        disabled.enabled = false
        var noSearch = SourceConfig(name: "不可搜", kind: .httpCms, api: "https://d.example")
        noSearch.searchable = false
        let result = DetailFallbackPolicy.candidateSources(
            from: [current, ok, disabled, noSearch], excluding: current.id)
        XCTAssertEqual(result.map(\.name), ["可用"])
    }
}
