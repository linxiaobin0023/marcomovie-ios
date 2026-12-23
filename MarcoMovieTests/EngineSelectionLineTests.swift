import XCTest
@testable import MarcoMovie

final class EngineSelectionLineTests: XCTestCase {
    override func setUp() { EngineFailureMemory.resetForTests() }
    override func tearDown() { EngineFailureMemory.resetForTests() }

    func testHLSDefaultsToAVPlayerEvenWhenPreferMPV() {
        let r = PlayResult(url: "http://h.example/play/0.m3u8?line=x", format: "m3u8")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true, preferFS: false), .avPlayer)
    }
    func testMP4KeepsPreferMPV() {
        let r = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true, preferFS: false),
                       PlayerEngineSelection.isMPVAvailable ? .mpv : .avPlayer)
    }
    func testKnownFailureNotRetried() {
        let r = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        EngineFailureMemory.recordFailure(kind: .mpv, result: r)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: r, preferMPV: true, preferFS: false), .avPlayer)
        // 不同格式类不受影响
        let hls = PlayResult(url: "http://h.example/play/0.m3u8", format: "m3u8")
        XCTAssertFalse(EngineFailureMemory.isKnownFailed(kind: .mpv, result: hls))
    }

    func testDefaultSettingsRouteMP4AndHLSToAVPlayer() {
        let defaultPreferMPV = AppSettings().preferMPVPlayer
        XCTAssertFalse(defaultPreferMPV)
        let mp4 = PlayResult(url: "http://h.example/play/0.mp4", format: "mp4")
        let hls = PlayResult(url: "http://h.example/play/0.m3u8", format: "m3u8")
        let mkv = PlayResult(url: "http://h.example/play/0.mkv", format: "mkv")
        // 首帧路由：mp4 默认 FS（可用时），否则 AV。
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mp4, preferMPV: defaultPreferMPV, preferFS: false),
                       PlayerEngineSelection.isFSAvailable ? .fsPlayer : .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: hls, preferMPV: defaultPreferMPV, preferFS: false), .avPlayer)
        XCTAssertEqual(PlayerEngineSelection.preferredKind(for: mkv, preferMPV: defaultPreferMPV, preferFS: false),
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
