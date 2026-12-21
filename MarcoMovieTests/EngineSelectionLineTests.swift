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
}
