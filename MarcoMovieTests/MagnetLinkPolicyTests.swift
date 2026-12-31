import XCTest
@testable import MarcoMovie

/// 砍 BT（2026-12-31）：磁力识别与明确不支持、旧 BT 记录兼容解码、
/// HTTP/m3u8 路由判定不受影响。
final class MagnetLinkPolicyTests: XCTestCase {

    func testIsMagnetDetection() {
        XCTAssertTrue(MagnetLinkPolicy.isMagnet(
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"))
        XCTAssertTrue(MagnetLinkPolicy.isMagnet("  MAGNET:?xt=urn:btih:aa"))
        XCTAssertFalse(MagnetLinkPolicy.isMagnet("https://example.com/a.mp4"))
        XCTAssertFalse(MagnetLinkPolicy.isMagnet("https://example.com/a.m3u8"))
        XCTAssertFalse(MagnetLinkPolicy.isMagnet(""))
        XCTAssertTrue(MagnetLinkPolicy.unsupportedMessage.contains("不支持磁力/BT"))
    }

    func testEnqueueMagnetRejectedNotQueued() {
        let before = AppStore.shared.downloads.count
        let created = DownloadManager.shared.enqueue(
            title: "磁力测试",
            url: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        XCTAssertNil(created)
        XCTAssertEqual(AppStore.shared.downloads.count, before)
    }

    func testLegacyTorrentRecordStillDecodes() throws {
        let record = DownloadRecord(
            title: "旧BT", url: "magnet:?xt=urn:btih:aa", state: "downloading",
            kind: "torrent", infoHash: "aa", fileIndex: 2)
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(DownloadRecord.self, from: data)
        XCTAssertTrue(decoded.isTorrent)
        XCTAssertEqual(decoded.infoHash, "aa")
        // 旧记录不算活跃任务
        XCTAssertFalse(DownloadManager.shared.isActive(decoded))
    }

    func testHttpAndM3u8RoutingUnaffected() {
        XCTAssertTrue(DownloadManager.isM3U8(url: "https://example.com/live/index.m3u8"))
        XCTAssertTrue(DownloadManager.isM3U8(url: "https://example.com/a.m3u8?token=x"))
        XCTAssertFalse(DownloadManager.isM3U8(url: "https://example.com/movie.mp4"))
        XCTAssertFalse(MagnetLinkPolicy.isMagnet("https://example.com/movie.mp4"))
    }
}
