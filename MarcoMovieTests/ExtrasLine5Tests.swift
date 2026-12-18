import XCTest
@testable import MarcoMovie

final class SubtitleParserTests: XCTestCase {
    func testSRT() {
        let srt = """
        1
        00:00:01,000 --> 00:00:03,500
        你好，<i>世界</i>

        2
        00:01:02,000 --> 00:01:05,000
        第二行
        续行
        """
        let cues = SubtitleParser.parse(data: Data(srt.utf8), fileName: "a.srt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "你好，世界")
        XCTAssertEqual(cues[1].start, 62.0, accuracy: 0.001)
        XCTAssertEqual(cues[1].text, "第二行\n续行")
    }

    func testVTT() {
        let vtt = """
        WEBVTT

        00:00.500 --> 00:02.000 align:center
        <c.yellow>字幕</c>

        NOTE 这是注释块

        00:03.000 --> 00:04.000
        第二条
        """
        let cues = SubtitleParser.parse(data: Data(vtt.utf8), fileName: "a.vtt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 0.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "字幕")
    }

    func testASS() {
        let ass = """
        [Script Info]
        Title: test

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(10,10)}你好\\N世界,带逗号
        Dialogue: 0,0:00:05.00,0:00:06.50,Default,,0,0,0,,第二条
        """
        let cues = SubtitleParser.parse(data: Data(ass.utf8), fileName: "a.ass")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].text, "你好\n世界,带逗号")
        XCTAssertEqual(cues[1].end, 6.5, accuracy: 0.001)
    }

    func testCueLookup() {
        let cues = [SubtitleCue(start: 0, end: 2, text: "a"),
                    SubtitleCue(start: 3, end: 5, text: "b")]
        XCTAssertEqual(SubtitleParser.cue(at: 1, in: cues)?.text, "a")
        XCTAssertNil(SubtitleParser.cue(at: 2.5, in: cues))
        XCTAssertEqual(SubtitleParser.cue(at: 4, in: cues)?.text, "b")
        XCTAssertNil(SubtitleParser.cue(at: 9, in: cues))
    }
}

final class SecretVaultTests: XCTestCase {
    func testRoundTrip() {
        let stored = SecretVault.encrypt("p@ssw0rd-密码")
        XCTAssertTrue(stored.hasPrefix("enc:v1:"))
        XCTAssertFalse(stored.contains("p@ssw0rd"))
        XCTAssertEqual(SecretVault.decrypt(stored), "p@ssw0rd-密码")
    }

    func testPlaintextPassthroughAndEmpty() {
        XCTAssertEqual(SecretVault.decrypt("old-plaintext"), "old-plaintext")
        XCTAssertEqual(SecretVault.encrypt(""), "")
        XCTAssertEqual(SecretVault.decrypt(""), "")
    }

    func testSettingsEncodeEncryptsSecrets() throws {
        var settings = AppSettings()
        settings.webdavPassword = "secret123"
        settings.tmdbAPIKey = "tmdb-key-456"
        let data = try JSONEncoder().encode(settings)
        let text = String(data: data, encoding: .utf8)!
        XCTAssertFalse(text.contains("secret123"))
        XCTAssertFalse(text.contains("tmdb-key-456"))
        XCTAssertTrue(text.contains("enc:v1:"))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded.webdavPassword, "secret123")
        XCTAssertEqual(decoded.tmdbAPIKey, "tmdb-key-456")
    }

    func testPlaintextDetection() {
        let plain = Data(#"{"webdavPassword":"abc"}"#.utf8)
        XCTAssertTrue(AppSettings.storedJSONHasPlaintextSecrets(plain))
        let encrypted = Data(#"{"webdavPassword":"enc:v1:xyz"}"#.utf8)
        XCTAssertFalse(AppSettings.storedJSONHasPlaintextSecrets(encrypted))
        let empty = Data(#"{"webdavPassword":""}"#.utf8)
        XCTAssertFalse(AppSettings.storedJSONHasPlaintextSecrets(empty))
    }
}

final class TMDBCleanTests: XCTestCase {
    func testCleanTitle() {
        XCTAssertEqual(TMDBService.clean("庆余年 更新至12集"), "庆余年")
        XCTAssertEqual(TMDBService.clean("流浪地球 [HD]"), "流浪地球")
    }
}
