import XCTest
@testable import MarcoMovie

final class EngineSelectionLineTests: XCTestCase {
    override func setUp() { EngineFailureMemory.resetForTests() }
    override func tearDown() { EngineFailureMemory.resetForTests() }

    func testHLSDefaultsToAVPlayerEvenWhenPreferMPV() {
        let r = PlayResult(url: "http://h.example/play/0.m3u8?line=x", format: "m3u8")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true), .avPlayer)
    }
    func testMP4KeepsPreferMPV() {
        let r = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
    }
    func testKnownFailureNotRetried() {
        let r = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        EngineFailureMemory.recordFailure(kind: .mpv, result: r)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true), .avPlayer)
        // 不同格式类不受影响
        let hls = PlayResult(url: "http://h.example/play/0.m3u8", format: "m3u8")
        XCTAssertFalse(EngineFailureMemory.isKnownFailed(kind: .mpv, result: hls))
    }

    func testDefaultSettingsDualEngineRouting() {
        let defaultPreferMPV = AppSettings().preferMPVPlayer
        XCTAssertFalse(defaultPreferMPV)
        let mp4 = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        let hls = PlayResult(url: "http://h.example/play/0.m3u8", format: "m3u8")
        let mkv = PlayResult(url: "http://h.example/play/0.mkv", format: "mkv")
        // 双引擎路由：mpv 主力——mp4/mkv 直走 mpv，HLS 默认 AVPlayer（PiP/AirPlay）。
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mp4, preferMPV: defaultPreferMPV),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: defaultPreferMPV), .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mkv, preferMPV: defaultPreferMPV),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
    }

    func testFailureMemoryUsesSourceURLAfter302Resolution() {
        let lineA = PlayResult(
            url: "http://cdn.example/px/hash/blob.mp4",
            format: "mp4",
            sourceURL: "http://proxy.example/play/0.mp4?line=lineA"
        )
        let lineB = PlayResult(
            url: "http://cdn.example/px/hash/other.mp4",
            format: "mp4",
            sourceURL: "http://proxy.example/play/0.mp4?line=lineB"
        )
        EngineFailureMemory.recordFailure(kind: .mpv, result: lineA)
        XCTAssertTrue(EngineFailureMemory.isKnownFailed(kind: .mpv, result: lineA))
        XCTAssertFalse(EngineFailureMemory.isKnownFailed(kind: .mpv, result: lineB))
    }

    func testPlayURLPreResolverHelpers() {
        XCTAssertFalse(PlayURLPreResolver.shouldPreResolve(urlString: "file:///tmp/a.mp4"))
        XCTAssertFalse(PlayURLPreResolver.shouldPreResolve(urlString: "http://127.0.0.1:9978/proxy"))
        XCTAssertTrue(PlayURLPreResolver.shouldPreResolve(urlString: "http://proxy.example:8899/play/0.mp4"))

        // 秒播剪枝：m3u8 与默认 AVPlayer 的 mp4 0ms 跳过预探测；未知格式或 preferMPV=true 的 mp4 才探测。
        let hlsRes = PlayResult(url: "https://cdn.example/master.m3u8", format: "m3u8")
        let mp4Res = PlayResult(url: "https://cdn.example/play/0.mp4", format: "mp4")
        let unknownRes = PlayResult(url: "https://cdn.example/play/12345", format: nil)
        XCTAssertFalse(PlayURLPreResolver.shouldPreResolve(result: hlsRes, preferMPV: false))
        XCTAssertFalse(PlayURLPreResolver.shouldPreResolve(result: hlsRes, preferMPV: true))
        XCTAssertFalse(PlayURLPreResolver.shouldPreResolve(result: mp4Res, preferMPV: false))
        XCTAssertTrue(PlayURLPreResolver.shouldPreResolve(result: mp4Res, preferMPV: true))
        XCTAssertTrue(PlayURLPreResolver.shouldPreResolve(result: unknownRes, preferMPV: false))

        // 伪装 .mp4 经 302 跳转成 .m3u8 或返回 mpegurl Content-Type 时识别为 m3u8。
        let m3u8Loc = URL(string: "https://cdn.example/stream/file.m3u8?token=1")!
        XCTAssertEqual(PlayURLPreResolver.detectFormat(url: m3u8Loc, contentType: nil, fallback: "mp4"), "m3u8")
        let disguised = URL(string: "https://cdn.example/play/0.mp4")!
        XCTAssertEqual(PlayURLPreResolver.detectFormat(url: disguised, contentType: "application/vnd.apple.mpegurl", fallback: "mp4"), "m3u8")

        // 跨主机重定向剥离 Cookie/Authorization，保留 Referer。
        let oldURL = URL(string: "https://origin.example/play/0.mp4")!
        let crossURL = URL(string: "https://cdn.other.net/video.mp4")!
        let headers = ["Cookie": "sid=1", "Authorization": "Bearer x", "Referer": "https://origin.example/"]
        let sanitized = PlayURLPreResolver.sanitizedHeaders(headers, from: oldURL, to: crossURL)
        XCTAssertNil(sanitized["Cookie"])
        XCTAssertNil(sanitized["Authorization"])
        XCTAssertEqual(sanitized["Referer"], "https://origin.example/")

        // https -> http 含凭据头禁止降级。
        let httpTarget = URL(string: "http://cdn.other.net/video.mp4")!
        XCTAssertFalse(PlayURLPreResolver.isAllowedRedirect(from: oldURL, to: httpTarget, headers: headers))
        XCTAssertTrue(PlayURLPreResolver.isAllowedRedirect(from: oldURL, to: httpTarget, headers: ["Referer": "https://origin.example/"]))
    }

    // MARK: - 双引擎（AVPlayer + mpv）路由与 fallback

    func testAvailableKindsAreDualEngineOnly() {
        // 砍 FSPlayer 后可用引擎只剩 AV + mpv（mpv 未编入时仅 AV）。
        XCTAssertEqual(PlayerEngineSelection.availableKinds,
                       PlayerEngineSelection.isMPVAvailable ? [.avPlayer, .mpv] : [.avPlayer])
        XCTAssertEqual(PlayerEngineKind.allCases.count, 2)
    }

    func testNextManualKindTogglesBetweenAVAndMPV() {
        if PlayerEngineSelection.isMPVAvailable {
            XCTAssertEqual(PlayerEngineSelection.nextManualKind(after: .avPlayer), .mpv)
            XCTAssertEqual(PlayerEngineSelection.nextManualKind(after: .mpv), .avPlayer)
        } else {
            XCTAssertEqual(PlayerEngineSelection.nextManualKind(after: .avPlayer), .avPlayer)
        }
    }

    func testDualEngineRoutingMatrix() {
        // HLS 恒 AV（preferMPV 也不例外，分片证书/PiP/AirPlay）。
        let hls = PlayResult(url: "http://h.example/play/0.m3u8", format: "m3u8")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false), .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: true), .avPlayer)
        // mp4 直走 mpv 主力（接替原 FS 位置，AV mp4 有有声无画/TLS 史），
        // 与 preferMPV 无关；mov/m4v 保持 AV 原生，preferMPV 才走 mpv。
        let mp4 = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mp4, preferMPV: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mp4, preferMPV: true),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        // 无 format 提示的 .mp4 直链同口径。
        let mp4Ext = PlayResult(url: "http://h.example/play/0.mp4")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mp4Ext, preferMPV: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        for fmt in ["mov", "m4v"] {
            let r = PlayResult(url: "http://h.example/play/0.\(fmt)", format: fmt)
            // mov/m4v 同 mp4 走 mpv（moov 尾探+多连接），AV 兜底。
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: false),
                           PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer, fmt)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true),
                           PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer, fmt)
        }
        // AV 不支持容器恒 mpv，与 preferMPV 无关。
        for fmt in ["mkv", "flv", "avi", "ts", "webm"] {
            let r = PlayResult(url: "http://h.example/play/0.\(fmt)", format: fmt)
            XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: false),
                           PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer, fmt)
        }
        // 无后缀无线索直链默认 AV 嗅探（多为 HLS），失败再 fallback mpv。
        let unknown = PlayResult(url: "http://h.example/play/12345")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: unknown, preferMPV: false), .avPlayer)
    }

    func testCloudLeaseNonHLSRoutesToMPV() {
        // 网盘非 HLS（chunk lease，含 mp4）直走 mpv 吃多连接代理，不落 AV 单连接。
        let saved = AppStore.shared.settings.cloudAccelEnabled
        if !saved {
            var settings = AppStore.shared.settings
            settings.cloudAccelEnabled = true
            AppStore.shared.saveSettings(settings)
        }
        defer {
            if AppStore.shared.settings.cloudAccelEnabled != saved {
                var settings = AppStore.shared.settings
                settings.cloudAccelEnabled = saved
                AppStore.shared.saveSettings(settings)
            }
        }
        let leaseMP4 = PlayResult(
            url: "http://127.0.0.1:19979/chunk?chunk=1&id=synthetic&thread=16",
            format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: leaseMP4, preferMPV: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
    }

    func testDualEngineFallbackMatrix() {
        // AV 可播片源：AV <-> mpv 互兜。
        let mp4 = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .mpv, for: mp4), .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .avPlayer, for: mp4),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .mpv), .avPlayer)
        // AV 不支持容器：mpv 失败绝不兜 AV 静默黑屏，无第三引擎时停在 mpv
        // （由上层报错/换线收口）；AV 失败直走 mpv。
        let mkv = PlayResult(url: "http://h.example/play/0.mkv", format: "mkv")
        if PlayerEngineSelection.isMPVAvailable {
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .mpv, for: mkv), .mpv)
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(from: .avPlayer, for: mkv), .mpv)
        }
        // lease 未带 format + 集名 REMUX 线索：同上不兜 AV。
        let lease = PlayResult(url: "http://127.0.0.1:19979/chunk?id=synthetic&thread=16")
        if PlayerEngineSelection.isMPVAvailable {
            XCTAssertEqual(PlayerEngineSelection.fallbackKind(
                from: .mpv, for: lease,
                titleHint: "[50.4GB]Movie.2160p.REMUX.HEVC.TrueHD.mkv"), .mpv)
        }
    }

    func testFailureMemoryDualEngine() {
        // AV 失败（HLS）-> 下次直走 mpv，不重试已知失败组合。
        let hls = PlayResult(url: "http://h.example/play/0.m3u8?line=d", format: "m3u8")
        EngineFailureMemory.recordFailure(kind: .avPlayer, result: hls)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
        // mpv 失败（mkv，AV 不支持）：不因失败记忆落 AV，仍停 mpv。
        let mkv = PlayResult(url: "http://h.example/play/0.mkv?line=d", format: "mkv")
        EngineFailureMemory.recordFailure(kind: .mpv, result: mkv)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mkv, preferMPV: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
    }

    func testSessionStopAllClearsActiveState() {
        let session = PlayerSession()
        session.activeURL = "http://example.com/a.mp4"
        session.activeKind = .avPlayer
        session.stopAll()
        XCTAssertNil(session.activeURL)
        XCTAssertNil(session.activeKind)
        XCTAssertNil(session.avEngine.loadedURL)
        XCTAssertNil(session.mpvEngine.loadedURL)
        XCTAssertEqual(session.avEngine.state, .idle)
        XCTAssertEqual(session.mpvEngine.state, .idle)
    }
}
