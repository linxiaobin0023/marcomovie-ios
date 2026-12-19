import XCTest
@testable import MarcoMovie

final class TorrentTests: XCTestCase {

    // MARK: - 磁力解析

    func testMagnetHexV1() {
        let uri = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
            + "&dn=Test%20Movie&tr=udp%3A%2F%2Ftracker.example.com%3A6969"
        let magnet = TorrentMagnet.parse(uri)
        XCTAssertEqual(magnet?.infoHash, "0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(magnet?.displayName, "Test Movie")
        XCTAssertEqual(magnet?.trackers, ["udp://tracker.example.com:6969"])
    }

    func testMagnetUppercaseHexNormalized() {
        let magnet = TorrentMagnet.parse(
            "magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567")
        XCTAssertEqual(magnet?.infoHash, "0123456789abcdef0123456789abcdef01234567")
    }

    func testMagnetBase32() {
        // 20 字节全零 -> base32 全 A
        let magnet = TorrentMagnet.parse(
            "magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        XCTAssertEqual(magnet?.infoHash, String(repeating: "00", count: 20))
    }

    func testMagnetV2Multihash() {
        let hash = "1220" + String(repeating: "ab", count: 32)
        let magnet = TorrentMagnet.parse("magnet:?xt=urn:btmh:\(hash)")
        XCTAssertEqual(magnet?.infoHash, hash)
    }

    func testMagnetInvalid() {
        XCTAssertNil(TorrentMagnet.parse("https://example.com/file.torrent"))
        XCTAssertNil(TorrentMagnet.parse("magnet:?dn=NoHash"))
        XCTAssertNil(TorrentMagnet.parse("magnet:?xt=urn:btih:xyz"))
        XCTAssertNil(TorrentMagnet.parse("magnet:?xt=urn:btih:0123"))
        XCTAssertFalse(TorrentMagnet.isMagnet("https://example.com"))
        XCTAssertTrue(TorrentMagnet.isMagnet("  magnet:?xt=urn:btih:aa"))
    }

    func testBase32DecodeKnownVector() {
        // RFC 4648: "MY======" -> "f"，无填充形态 "MY"
        XCTAssertEqual(TorrentMagnet.base32Decode("MY"), Data("f".utf8))
        XCTAssertEqual(TorrentMagnet.base32Decode("MZXW6"), Data("foo".utf8))
        XCTAssertNil(TorrentMagnet.base32Decode("MZXW6!"))
    }

    // MARK: - HTTP Range

    func testRangeFull() {
        XCTAssertEqual(HTTPRange.parse(nil, fileSize: 100), 0...99)
        XCTAssertEqual(HTTPRange.parse("", fileSize: 100), 0...99)
    }

    func testRangeExplicit() {
        XCTAssertEqual(HTTPRange.parse("bytes=10-19", fileSize: 100), 10...19)
        XCTAssertEqual(HTTPRange.parse("bytes=90-999", fileSize: 100), 90...99)
        XCTAssertEqual(HTTPRange.parse("bytes=0-", fileSize: 100), 0...99)
    }

    func testRangeSuffix() {
        XCTAssertEqual(HTTPRange.parse("bytes=-10", fileSize: 100), 90...99)
        XCTAssertEqual(HTTPRange.parse("bytes=-999", fileSize: 100), 0...99)
    }

    func testRangeInvalid() {
        XCTAssertNil(HTTPRange.parse("bytes=100-", fileSize: 100))
        XCTAssertNil(HTTPRange.parse("bytes=50-40", fileSize: 100))
        XCTAssertNil(HTTPRange.parse("items=0-10", fileSize: 100))
        XCTAssertNil(HTTPRange.parse("bytes=abc-def", fileSize: 100))
        XCTAssertNil(HTTPRange.parse("bytes=0-10", fileSize: 0))
    }

    // MARK: - 模型兼容

    func testDownloadRecordTorrentRoundTrip() throws {
        let record = DownloadRecord(
            title: "磁力测试", url: "magnet:?xt=urn:btih:aa", state: "downloading",
            kind: "torrent", infoHash: "aa", fileIndex: 2)
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(DownloadRecord.self, from: data)
        XCTAssertTrue(decoded.isTorrent)
        XCTAssertEqual(decoded.infoHash, "aa")
        XCTAssertEqual(decoded.fileIndex, 2)
    }

    func testDownloadRecordLegacyJSONDecodes() throws {
        // 旧数据无 kind/infoHash/fileIndex 字段
        let json = """
        {"id":"\(UUID().uuidString)","title":"旧下载","url":"https://example.com/a.mp4",
         "state":"completed","progress":1,"createdAt":0}
        """
        let decoded = try JSONDecoder().decode(
            DownloadRecord.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.isTorrent)
        XCTAssertNil(decoded.infoHash)
    }

    func testContentType() {
        XCTAssertEqual(TorrentManager.contentType(for: "a/b.mp4"), "video/mp4")
        XCTAssertEqual(TorrentManager.contentType(for: "a.mkv"), "video/x-matroska")
        XCTAssertEqual(TorrentManager.contentType(for: "a.bin"),
                       "application/octet-stream")
    }
}
