import Foundation
import XCTest
@testable import MarcoMovie

/// 三引擎网盘加速一致性单测（合成数据，不触真实上游）：
/// 代理接线/切引擎会话、AV 不支持判定、速率口径、探针判定、吞吐计量。
final class EngineAccelParityTests: XCTestCase {

    private var savedCloudAccelEnabled = true

    override func setUp() {
        super.setUp()
        savedCloudAccelEnabled = AppStore.shared.settings.cloudAccelEnabled
        if !savedCloudAccelEnabled {
            var settings = AppStore.shared.settings
            settings.cloudAccelEnabled = true
            AppStore.shared.saveSettings(settings)
        }
    }

    override func tearDown() {
        if AppStore.shared.settings.cloudAccelEnabled != savedCloudAccelEnabled {
            var settings = AppStore.shared.settings
            settings.cloudAccelEnabled = savedCloudAccelEnabled
            AppStore.shared.saveSettings(settings)
        }
        super.tearDown()
    }

    // MARK: - 代理接线与切引擎会话生命周期

    func testLeasePrepareCreatesCloudSessionWithContainerExtension() {
        // lease + format=mkv：回环 URL 保留 mkv 扩展名，会话为云盘会话。
        let lease = PlayResult(
            url: "http://127.0.0.1:19979/chunk?chunk=1&id=synthetic&thread=16",
            format: "mkv")
        let prepared = PlaybackProxy.prepare(for: lease, startAt: 0)
        defer { PlaybackProxy.cancel(prepared.sessionId) }
        XCTAssertTrue(prepared.isCloud)
        XCTAssertNotNil(prepared.sessionId)
        XCTAssertTrue(prepared.urlString.contains("/cloud/"))
        XCTAssertTrue(prepared.urlString.hasSuffix("stream.mkv"))
    }

    func testSwitchEngineSessionLifecycleRebuilds() {
        // 切引擎 = 旧会话 cancel + 新会话重建（新 sid），不复用旧 lease URL。
        let lease = PlayResult(
            url: "http://127.0.0.1:19979/chunk?chunk=1&id=synthetic&thread=16",
            format: "mkv")
        let first = PlaybackProxy.prepare(for: lease, startAt: 0)
        let second = PlaybackProxy.prepare(for: lease, startAt: 120)
        XCTAssertNotNil(first.sessionId)
        XCTAssertNotNil(second.sessionId)
        XCTAssertNotEqual(first.sessionId, second.sessionId)
        XCTAssertNotEqual(first.urlString, second.urlString)
        PlaybackProxy.cancel(first.sessionId)
        // 旧会话取消后吞吐查询为 nil，新会话不受影响（尚无流入亦 nil，
        // 但取消新会话前其仍登记在活跃表）。
        XCTAssertNil(PlaybackProxy.cloudThroughput(sessionId: first.sessionId))
        PlaybackProxy.cancel(second.sessionId)
        XCTAssertNil(PlaybackProxy.cloudThroughput(sessionId: second.sessionId))
    }

    func testRegisteredCloudURLAdoptedAsClone() {
        // 302 交棒形态：result.url 已是回环云盘 URL，prepare 应克隆
        // 会话归引擎所有（isCloud + 新 sid），旧会话独立回收。
        let lease = PlayResult(
            url: "http://127.0.0.1:19979/chunk?chunk=1&id=synthetic&thread=16",
            format: "mkv")
        let registered = PlaybackProxy.prepare(for: lease, startAt: 0)
        defer { PlaybackProxy.cancel(registered.sessionId) }
        XCTAssertEqual(
            CloudRangeProxy.cloudSessionId(fromLoopbackURL: registered.urlString),
            registered.sessionId)
        let adopted = PlaybackProxy.prepare(
            for: PlayResult(url: registered.urlString, format: "mkv"), startAt: 0)
        defer { PlaybackProxy.cancel(adopted.sessionId) }
        XCTAssertTrue(adopted.isCloud)
        XCTAssertNotNil(adopted.sessionId)
        XCTAssertNotEqual(adopted.sessionId, registered.sessionId)
        XCTAssertNil(CloudRangeProxy.cloudSessionId(
            fromLoopbackURL: "https://example.com/cloud/abc/stream.mkv"))
    }

    func testUnknownDirectLinkBypassesCloudProxy() {
        let unknown = PlayResult(url: "https://example.com/movie.mp4", format: "mp4")
        let prepared = CloudRangeProxy.shared.preparePlaybackURL(for: unknown)
        XCTAssertNil(prepared.sessionId)
        XCTAssertEqual(prepared.urlString, unknown.url)
    }

    func testCloudAccelResultPredicate() {
        let lease = PlayResult(url: "http://127.0.0.1:19979/chunk?id=synthetic")
        XCTAssertTrue(AVPlayerEngine.isCloudAccelResult(lease))
        let quark = PlayResult(url: "https://dl.quark.cn/movie.mkv", format: "mkv")
        XCTAssertTrue(AVPlayerEngine.isCloudAccelResult(quark))
        let plain = PlayResult(url: "https://example.com/movie.mp4", format: "mp4")
        XCTAssertFalse(AVPlayerEngine.isCloudAccelResult(plain))
        let hls = PlayResult(url: "https://example.com/index.m3u8", format: "m3u8")
        XCTAssertFalse(AVPlayerEngine.isCloudAccelResult(hls))
    }

    func testPlaybackExtensionWhitelist() {
        XCTAssertEqual(CloudRangeProxy.playbackExtension(format: "mkv", url: nil), "mkv")
        XCTAssertEqual(CloudRangeProxy.playbackExtension(format: "matroska", url: nil), "mkv")
        XCTAssertEqual(CloudRangeProxy.playbackExtension(format: nil,
                                                         url: URL(string: "https://x.cn/a.ts")), "ts")
        XCTAssertEqual(CloudRangeProxy.playbackExtension(format: "weird", url: nil), "mp4")
        XCTAssertEqual(CloudRangeProxy.playbackExtension(format: nil, url: nil), "mp4")
    }

    // MARK: - AVPlayer 支持判定

    func testAVSupportContainers() {
        let mkv = PlayResult(url: "https://cdn.example.com/a.mkv", format: "mkv")
        guard case .unsupported = PlayerEngineSelection.avPlayerSupport(for: mkv) else {
            return XCTFail("mkv 应判不支持")
        }
        // format 缺失但后缀 mkv 同样不支持。
        let mkvExt = PlayResult(url: "https://cdn.example.com/a.mkv")
        guard case .unsupported = PlayerEngineSelection.avPlayerSupport(for: mkvExt) else {
            return XCTFail("mkv 后缀应判不支持")
        }
        let mp4 = PlayResult(url: "https://cdn.example.com/a.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.avPlayerSupport(for: mp4), .supported)
        let hls = PlayResult(url: "https://cdn.example.com/a.m3u8", format: "m3u8")
        XCTAssertEqual(PlayerEngineSelection.avPlayerSupport(for: hls), .supported)
        // 无线索直链：未知（手动选 AV 先提示，不武断判死）。
        let unknown = PlayResult(url: "https://cdn.example.com/stream")
        guard case .unknown = PlayerEngineSelection.avPlayerSupport(for: unknown) else {
            return XCTFail("无线索应判未知")
        }
        // lease 未带 format：未知。
        let lease = PlayResult(url: "http://127.0.0.1:19979/chunk?id=synthetic")
        guard case .unknown = PlayerEngineSelection.avPlayerSupport(for: lease) else {
            return XCTFail("lease 无 format 应判未知")
        }
    }

    func testAVSupportCodecHints() {
        let mp4 = PlayResult(url: "https://cdn.example.com/a.mp4", format: "mp4")
        // REMUX 线索：不支持。
        guard case .unsupported = PlayerEngineSelection.avPlayerSupport(
            for: mp4, titleHint: "猛攻 REMUX 臻彩") else {
            return XCTFail("REMUX 应判不支持")
        }
        // 真实流规格 TrueHD 音轨：不支持。
        var truehd = VideoStreamInfo()
        truehd.audioCodec = "TRUEHD"
        guard case .unsupported = PlayerEngineSelection.avPlayerSupport(
            for: mp4, streamInfo: truehd) else {
            return XCTFail("TrueHD 应判不支持")
        }
        // HEVC + EAC3 的 mp4：系统可解，不误判。
        var hevc = VideoStreamInfo()
        hevc.videoCodec = "HEVC"
        hevc.audioCodec = "EAC3"
        hevc.bitDepth = 10
        XCTAssertEqual(PlayerEngineSelection.avPlayerSupport(for: mp4, streamInfo: hevc),
                       .supported)
        // HDR Vivid 线索：未知（提示而非判死）。
        guard case .unknown = PlayerEngineSelection.avPlayerSupport(
            for: mp4, titleHint: "臻彩 HDR Vivid") else {
            return XCTFail("Vivid 应判未知")
        }
    }

    func testManualSwitchDecision() {
        let mkv = PlayResult(url: "https://cdn.example.com/a.mkv", format: "mkv")
        if PlayerEngineSelection.isMPVAvailable {
            guard case .promptUnsupported(_, let suggested)
                    = PlayerEngineSelection.manualSwitchDecision(to: .avPlayer, for: mkv)
            else { return XCTFail("mkv 手动选 AV 应提示不支持") }
            XCTAssertEqual(suggested, .mpv)
        }
        // 切到 mpv/FS 永不拦截。
        XCTAssertEqual(PlayerEngineSelection.manualSwitchDecision(to: .mpv, for: mkv), .allow)
        XCTAssertEqual(PlayerEngineSelection.manualSwitchDecision(to: .fsPlayer, for: mkv), .allow)
        // mp4 手动选 AV 放行。
        let mp4 = PlayResult(url: "https://cdn.example.com/a.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.manualSwitchDecision(to: .avPlayer, for: mp4), .allow)
    }

    func testFallbackAvoidsAVForUnsupported() {
        let mkv = PlayResult(url: "https://cdn.example.com/a.mkv", format: "mkv")
        if PlayerEngineSelection.isMPVAvailable, PlayerEngineSelection.isFSAvailable {
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .mpv, for: mkv), .fsPlayer)
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .fsPlayer, for: mkv), .mpv)
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .avPlayer, for: mkv), .mpv)
        }
        // AV 可播片源保持原基线。
        let mp4 = PlayResult(url: "https://cdn.example.com/a.mp4", format: "mp4")
        if PlayerEngineSelection.isMPVAvailable {
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .mpv, for: mp4), .avPlayer)
        }
    }

    func testFallbackLeaseWithEpisodeTitleHintAvoidsAV() {
        // lease 未带 format：集名 .mkv/REMUX/TrueHD 是唯一线索，
        // 小窗看门狗兜底传 titleHint 后 mpv 失败应落 FS 不落 AV。
        let lease = PlayResult(url: "http://127.0.0.1:19979/chunk?id=synthetic&thread=16")
        let hint = "[50.4GB]Movie.2160p.REMUX.HEVC.TrueHD.mkv"
        if PlayerEngineSelection.isMPVAvailable, PlayerEngineSelection.isFSAvailable {
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(
                from: .mpv, for: lease, titleHint: hint), .fsPlayer)
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(
                from: .fsPlayer, for: lease, titleHint: hint), .mpv)
        }
    }

    func testPreferredKindNeverAVForMKV() {
        let mkv = PlayResult(url: "https://cdn.example.com/a.mkv", format: "mkv")
        if PlayerEngineSelection.isMPVAvailable {
            XCTAssertNotEqual(
                PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false, preferFS: false),
                .avPlayer)
        }
    }

    // MARK: - 速率口径

    func testResolveSpeedProxyFirst() {
        let cloud = PlaybackProxy.resolveSpeed(proxyRate: 11_000_000, engineRate: 1_700_000)
        XCTAssertEqual(cloud.rate, 11_000_000)
        XCTAssertEqual(cloud.label, "网盘加速")
        let engine = PlaybackProxy.resolveSpeed(proxyRate: nil, engineRate: 1_700_000)
        XCTAssertEqual(engine.rate, 1_700_000)
        XCTAssertEqual(engine.label, "引擎缓冲")
        let idle = PlaybackProxy.resolveSpeed(proxyRate: 0, engineRate: 0)
        XCTAssertEqual(idle.rate, 0)
        XCTAssertEqual(idle.label, "")
    }

    func testThroughputMeterWindowAndStale() {
        var meter = CloudThroughputMeter()
        XCTAssertEqual(meter.rate(at: 100), 0)
        meter.record(bytes: 3_000_000, at: 100)
        meter.record(bytes: 3_000_000, at: 101)
        meter.record(bytes: 3_000_000, at: 102)
        // 最近 3s 窗口：基线为首样本，6MB/2s=3MB/s。
        XCTAssertEqual(meter.rate(at: 102, window: 3), 3_000_000, accuracy: 1)
        // 末样本过期（>窗口）归零，不报陈旧速率。
        XCTAssertEqual(meter.rate(at: 110, window: 3), 0)
        XCTAssertEqual(meter.totalBytes, 9_000_000)
    }

    // MARK: - 探针判定

    func testProbePolicy() {
        let tail = ByteRangeSpec(start: 50_000_000_000, end: 50_000_000_000 + 65_535)
        // 小 Range 远离主窗口：探针。
        XCTAssertTrue(CloudProbePolicy.isProbe(
            range: tail, hasRangeHeader: true, mainPlayheadOffset: 0))
        // 主窗口未建时小 Range：探针（首探 Cues/moov）。
        XCTAssertTrue(CloudProbePolicy.isProbe(
            range: ByteRangeSpec(start: 0, end: 65_535),
            hasRangeHeader: true, mainPlayheadOffset: nil))
        // 贴近主窗口的小读：顺序读，非探针。
        XCTAssertFalse(CloudProbePolicy.isProbe(
            range: ByteRangeSpec(start: 1_000_000, end: 1_065_535),
            hasRangeHeader: true, mainPlayheadOffset: 0))
        // 大 Range / 无 Range 头：主顺序流，非探针。
        XCTAssertFalse(CloudProbePolicy.isProbe(
            range: ByteRangeSpec(start: 50_000_000_000, end: 51_000_000_000),
            hasRangeHeader: true, mainPlayheadOffset: 0))
        XCTAssertFalse(CloudProbePolicy.isProbe(
            range: ByteRangeSpec(start: 0, end: 65_535),
            hasRangeHeader: false, mainPlayheadOffset: nil))
    }

    // MARK: - lease 捕获复用（切引擎不探针旧 lease）

    func testLeaseCaptureCacheTTLAndLRU() {
        let cache = LeaseCaptureCache(ttl: 60, capacity: 2)
        func entry(_ host: String, at: Date) -> CapturedLeaseUpstream {
            CapturedLeaseUpstream(
                upstreamURL: URL(string: "https://\(host)/a.mkv")!,
                headers: [:], provider: .quark, puus: nil, capturedAt: at)
        }
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        cache.put("k1", entry("dl.quark.cn", at: t0))
        XCTAssertNotNil(cache.get("k1", now: t0.addingTimeInterval(59)))
        // TTL 到期自动失效（过期直链不复用，走重捕获）。
        XCTAssertNil(cache.get("k1", now: t0.addingTimeInterval(61)))
        XCTAssertEqual(cache.count, 0)
        // LRU 容量有界：超容淘汰最旧。
        cache.put("a", entry("dl.quark.cn", at: t0))
        cache.put("b", entry("dl.quark.cn", at: t0))
        _ = cache.get("a", now: t0)
        cache.put("c", entry("dl.quark.cn", at: t0))
        XCTAssertNotNil(cache.get("a", now: t0))
        XCTAssertNil(cache.get("b", now: t0))
        XCTAssertNotNil(cache.get("c", now: t0))
        // 主动失效（403 过期路径）。
        cache.invalidate("a")
        XCTAssertNil(cache.get("a", now: t0))
    }

    func testLeaseKeyIsHashNotLeaseText() {
        let lease = URL(string: "http://127.0.0.1:19979/chunk?id=synthetic-secret&thread=16")!
        let key = LeaseCaptureCache.key(forLeaseURL: lease)
        XCTAssertEqual(key.count, 64)
        XCTAssertFalse(key.contains("synthetic"))
        XCTAssertFalse(key.contains("chunk"))
        // 同 lease 同 key（切引擎命中），不同 lease 不同 key。
        XCTAssertEqual(key, LeaseCaptureCache.key(forLeaseURL: lease))
        let other = URL(string: "http://127.0.0.1:19979/chunk?id=other&thread=16")!
        XCTAssertNotEqual(key, LeaseCaptureCache.key(forLeaseURL: other))
    }

    func testLeaseProbePlanOrderAndExpiryStatuses() {
        // head 冷启快路优先，捕获为空才 tail/offset 绕 jar 缓存 chunk。
        XCTAssertEqual(LeaseProbePlan.attempts.map(\.label),
                       ["head", "tail", "offset64m"])
        XCTAssertEqual(LeaseProbePlan.attempts.first?.rangeHeader, "bytes=0-0")
        XCTAssertTrue(LeaseProbePlan.isExpiredUpstreamStatus(401))
        XCTAssertTrue(LeaseProbePlan.isExpiredUpstreamStatus(403))
        XCTAssertTrue(LeaseProbePlan.isExpiredUpstreamStatus(410))
        // 限流/正常状态不判过期（不失效缓存、不重捕获）。
        XCTAssertFalse(LeaseProbePlan.isExpiredUpstreamStatus(429))
        XCTAssertFalse(LeaseProbePlan.isExpiredUpstreamStatus(503))
        XCTAssertFalse(LeaseProbePlan.isExpiredUpstreamStatus(206))
    }

    func testPrepareReusesCapturedLeaseAcrossEngineSwitch() {
        // 模拟冷启已捕获：同 lease 切引擎新建会话应直接复用
        // 直链多连接（provider=quark、conns>1、captureReused），
        // 不再是 provider=unknown 待探针会话。
        let leaseURL = "http://127.0.0.1:19979/chunk?id=reuse-synthetic&thread=16"
        let key = LeaseCaptureCache.key(forLeaseURL: URL(string: leaseURL)!)
        CloudRangeProxy.shared.leaseCaptureCache.put(key, CapturedLeaseUpstream(
            upstreamURL: URL(string: "https://dl.quark.cn/synthetic.mkv")!,
            headers: ["User-Agent": "synthetic"],
            provider: .quark, puus: "__puus=synthetic",
            capturedAt: Date()))
        defer { CloudRangeProxy.shared.leaseCaptureCache.invalidate(key) }
        let lease = PlayResult(url: leaseURL, format: "mkv")
        let first = PlaybackProxy.prepare(for: lease, startAt: 0)
        let diag1 = CloudRangeProxy.shared.sessionDiagnostics(first.sessionId)
        XCTAssertEqual(diag1?.provider, "quark")
        XCTAssertEqual(diag1?.captureReused, true)
        XCTAssertEqual(diag1?.leaseResolved, true)
        XCTAssertEqual(diag1?.degraded, false)
        XCTAssertGreaterThan(diag1?.connections ?? 0, 1)
        // 切引擎：旧会话 cancel 后新会话仍复用（缓存不随会话销毁）。
        PlaybackProxy.cancel(first.sessionId)
        let second = PlaybackProxy.prepare(for: lease, startAt: 600)
        defer { PlaybackProxy.cancel(second.sessionId) }
        let diag2 = CloudRangeProxy.shared.sessionDiagnostics(second.sessionId)
        XCTAssertEqual(diag2?.provider, "quark")
        XCTAssertEqual(diag2?.captureReused, true)
        XCTAssertGreaterThan(diag2?.connections ?? 0, 1)
        XCTAssertNotEqual(first.sessionId, second.sessionId)
    }

    func testPrepareWithoutCaptureCacheStaysPendingProbe() {
        // 无缓存的 lease 会话：provider=unknown 待探针，未降级、
        // 未复用（serve 时多偏移探针捕获，失败才标 conns=1）。
        let lease = PlayResult(
            url: "http://127.0.0.1:19979/chunk?id=pending-synthetic&thread=16",
            format: "mkv")
        let prepared = PlaybackProxy.prepare(for: lease, startAt: 0)
        defer { PlaybackProxy.cancel(prepared.sessionId) }
        let diag = CloudRangeProxy.shared.sessionDiagnostics(prepared.sessionId)
        XCTAssertEqual(diag?.provider, "unknown")
        XCTAssertEqual(diag?.captureReused, false)
        XCTAssertEqual(diag?.leaseResolved, false)
        XCTAssertEqual(diag?.degraded, false)
    }
}
