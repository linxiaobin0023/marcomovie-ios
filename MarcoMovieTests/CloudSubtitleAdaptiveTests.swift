import Foundation
import XCTest
@testable import MarcoMovie

/// 网盘同目录字幕发现 + 连接数自适应单测（mock 文件列表，
/// 合成时间，不触网）。对应 2026-12-27 真机三问题修复。
final class CloudSubtitleAdaptiveTests: XCTestCase {

    private func file(_ name: String, folder: Bool = false,
                      size: Int64? = 100_000) -> CloudItem {
        CloudItem(id: name, name: name, isFolder: folder, size: size)
    }

    // MARK: 同目录字幕匹配

    func testExactStemMatchWins() {
        let siblings = [
            file("Movie.2024.1080p.mkv", size: 9_000_000_000),
            file("Movie.2024.1080p.srt"),
            file("Other.srt"),
            file("Movie.2024.1080p.chs.ass"),
        ]
        let result = CloudSubtitleMatcher.candidates(
            videoName: "Movie.2024.1080p.mkv", siblings: siblings)
        XCTAssertEqual(result.first?.name, "Movie.2024.1080p.srt")
        XCTAssertTrue(result.contains { $0.name.hasSuffix(".chs.ass") })
        XCTAssertFalse(result.contains { $0.name == "Other.srt" })
    }

    func testLanguageSuffixPreference() {
        let siblings = [
            file("Show.S01E02.mkv"),
            file("Show.S01E02.eng.srt"),
            file("Show.S01E02.cht.srt"),
            file("Show.S01E02.chs.srt"),
        ]
        let result = CloudSubtitleMatcher.candidates(
            videoName: "Show.S01E02.mkv", siblings: siblings)
        XCTAssertEqual(result.map(\.name), [
            "Show.S01E02.chs.srt",
            "Show.S01E02.cht.srt",
            "Show.S01E02.eng.srt",
        ])
    }

    func testEpisodeMismatchExcluded() {
        let siblings = [
            file("Show.S01E02.mkv"),
            file("Show.S01E03.chs.srt"),
            file("Show.S01E02.chs.srt"),
        ]
        let result = CloudSubtitleMatcher.candidates(
            videoName: "Show.S01E02.mkv", siblings: siblings)
        XCTAssertEqual(result.map(\.name), ["Show.S01E02.chs.srt"])
    }

    func testEpisodeTokenWithDifferentReleaseName() {
        // 视频带发布组后缀、字幕只有剧名+集号+语言：集号一致
        // 且标题前缀共享时采用。
        let siblings = [
            file("MyShow.S02E05.2160p.WEB-DL.mkv"),
            file("MyShow.S02E05.chs.vtt"),
            file("OtherShow.S02E05.chs.srt"),
        ]
        let result = CloudSubtitleMatcher.candidates(
            videoName: "MyShow.S02E05.2160p.WEB-DL.mkv",
            siblings: siblings)
        XCTAssertEqual(result.map(\.name), ["MyShow.S02E05.chs.vtt"])
    }

    func testSingleSubtitleFallbackAndNoGuess() {
        // 唯一字幕兜底（movie.mkv + subtitle.srt 形态）。
        XCTAssertEqual(
            CloudSubtitleMatcher.candidates(
                videoName: "movie.mkv",
                siblings: [file("movie.mkv"), file("subtitle.srt")]
            ).map(\.name),
            ["subtitle.srt"])
        // 多字幕无匹配不猜。
        XCTAssertTrue(CloudSubtitleMatcher.candidates(
            videoName: "movie.mkv",
            siblings: [file("movie.mkv"), file("a.srt"), file("b.ass")]
        ).isEmpty)
        // 唯一字幕但集号明确不一致不采用（防串集）。
        XCTAssertTrue(CloudSubtitleMatcher.candidates(
            videoName: "Show.S01E02.mkv",
            siblings: [file("Show.S01E02.mkv"),
                       file("Show.S01E03.srt")]
        ).isEmpty)
        // 无字幕明示路径：候选为空。
        XCTAssertTrue(CloudSubtitleMatcher.candidates(
            videoName: "movie.mkv",
            siblings: [file("movie.mkv"), file("poster.jpg"),
                       file("subs", folder: true)]
        ).isEmpty)
    }

    func testOversizedAndUnsupportedExcluded() {
        let siblings = [
            file("movie.mkv"),
            file("movie.srt", size: 50 * 1024 * 1024),
            file("movie.sub"),
            file("movie.idx"),
        ]
        XCTAssertTrue(CloudSubtitleMatcher.candidates(
            videoName: "movie.mkv", siblings: siblings).isEmpty)
    }

    func testChineseEpisodeToken() {
        XCTAssertEqual(
            CloudSubtitleMatcher.episodeToken(in: "某剧 第12集"),
            "e12")
        XCTAssertEqual(
            CloudSubtitleMatcher.episodeToken(in: "Show.S01E02.1080p"),
            "s1e2")
        XCTAssertNil(CloudSubtitleMatcher.episodeToken(in: "Movie.2024"))
    }

    // MARK: subt 字段提取与请求头策略

    func testSubtitleURLFieldExtract() {
        let dict: [String: Any] = [
            "subt": "https://cdn.example.com/a.chs.srt",
        ]
        XCTAssertEqual(
            SubtitleURLField.extract(
                from: dict, stringValue: SubscriptionParser.stringValue),
            "https://cdn.example.com/a.chs.srt")
        let arrayDict: [String: Any] = [
            "subtitle": ["not-a-url", "https://cdn.example.com/b.ass"],
        ]
        XCTAssertEqual(
            SubtitleURLField.extract(
                from: arrayDict,
                stringValue: SubscriptionParser.stringValue),
            "https://cdn.example.com/b.ass")
        XCTAssertNil(SubtitleURLField.extract(
            from: ["subt": ""], stringValue: SubscriptionParser.stringValue))
        XCTAssertNil(SubtitleURLField.extract(
            from: [:], stringValue: SubscriptionParser.stringValue))
    }

    func testSubtitleHeadersPolicy() {
        let playHeaders = ["Cookie": "__puus=x", "User-Agent": "UA",
                           "Authorization": "Bearer y"]
        // 同 host 全量透传（网盘字幕直链需要 __puus）。
        let same = ExternalSubtitleLoader.headers(
            forSubtitleURL: URL(string: "https://dl.quark.cn/a.srt")!,
            playURL: URL(string: "https://dl.quark.cn/movie.mkv")!,
            playHeaders: playHeaders)
        XCTAssertEqual(same["Cookie"], "__puus=x")
        // 跨 host 剥离凭据，保留 UA。
        let cross = ExternalSubtitleLoader.headers(
            forSubtitleURL: URL(string: "https://other.example.com/a.srt")!,
            playURL: URL(string: "https://dl.quark.cn/movie.mkv")!,
            playHeaders: playHeaders)
        XCTAssertNil(cross["Cookie"])
        XCTAssertNil(cross["Authorization"])
        XCTAssertEqual(cross["User-Agent"], "UA")
        // 回环代理全量透传。
        let loop = ExternalSubtitleLoader.headers(
            forSubtitleURL: URL(string: "http://127.0.0.1:8899/proxy?s=1")!,
            playURL: nil, playHeaders: playHeaders)
        XCTAssertEqual(loop["Cookie"], "__puus=x")
    }

    // MARK: 连接数自适应

    func testAdaptiveUpProbeAfterStreak() {
        var adaptive = CloudAdaptiveConnections(current: 4)
        // streak 未达标不上探。
        for i in 0..<(CloudAdaptiveConnections.upProbeSuccessThreshold - 1) {
            XCTAssertNil(adaptive.recordSuccess(now: Double(i), cap: 24))
        }
        XCTAssertEqual(
            adaptive.recordSuccess(now: 100, cap: 24), 8)
        XCTAssertEqual(adaptive.current, 8)
    }

    func testAdaptiveCooldownAfterDowngrade() {
        var adaptive = CloudAdaptiveConnections(current: 16)
        let verdict = adaptive.recordThrottle(now: 100)
        XCTAssertEqual(verdict.current, 8)
        XCTAssertFalse(verdict.shouldDegrade)
        // 冷却期内成功不累计上探。
        for i in 0..<50 {
            XCTAssertNil(adaptive.recordSuccess(
                now: 100 + Double(i) * 0.1, cap: 24))
        }
        XCTAssertEqual(adaptive.current, 8)
        // 冷却后 streak 达标恢复。
        var probed: Int?
        for i in 0..<CloudAdaptiveConnections.upProbeSuccessThreshold {
            probed = adaptive.recordSuccess(now: 200 + Double(i), cap: 24)
        }
        XCTAssertEqual(probed, 12)
    }

    func testAdaptiveThrottleFloorAndDegradeThreshold() {
        var adaptive = CloudAdaptiveConnections(current: 4)
        XCTAssertEqual(adaptive.recordThrottle(now: 0).current, 2)
        // 下限 2 不再减半到 1，也不立即降级。
        let second = adaptive.recordThrottle(now: 1)
        XCTAssertEqual(second.current, 2)
        XCTAssertFalse(second.shouldDegrade)
        // 连续限流无成功达阈值才降级（直链过期形态）。
        var degrade = false
        for i in 2..<CloudAdaptiveConnections.throttleDegradeThreshold {
            degrade = adaptive.recordThrottle(now: Double(i)).shouldDegrade
        }
        XCTAssertTrue(degrade)
        // 一次成功清零连续限流计数。
        var recovered = CloudAdaptiveConnections(current: 2)
        for i in 0..<(CloudAdaptiveConnections.throttleDegradeThreshold - 1) {
            _ = recovered.recordThrottle(now: Double(i))
        }
        _ = recovered.recordSuccess(now: 100, cap: 24)
        XCTAssertFalse(recovered.recordThrottle(now: 101).shouldDegrade)
    }

    func testAdaptiveCapByPathKind() {
        let quark = CloudAccelPolicy.policy(for: .quark)
        XCTAssertEqual(
            CloudAdaptiveConnections.cap(policy: quark, pathKind: .wifi), 24)
        XCTAssertEqual(
            CloudAdaptiveConnections.cap(policy: quark, pathKind: .expensive), 8)
        XCTAssertEqual(
            CloudAdaptiveConnections.cap(policy: quark, pathKind: .constrained), 4)
        // 局域网服务上探不越界。
        let emby = CloudAccelPolicy.policy(for: .emby)
        XCTAssertEqual(
            CloudAdaptiveConnections.cap(policy: emby, pathKind: .wifi), 2)
    }

    func testQuarkPolicyTuning() {
        let quark = CloudAccelPolicy.policy(for: .quark)
        XCTAssertEqual(quark.connections, 16)
        XCTAssertEqual(quark.maxConnections, 24)
        XCTAssertEqual(quark.chunkBytes, 1024 * 1024)
        XCTAssertEqual(quark.prefetchWindowBytes, 96 * 1024 * 1024)
        XCTAssertEqual(quark.cacheBytes, 128 * 1024 * 1024)
    }

    // MARK: 字幕编码 / SMI（双引擎复核补缺）

    private let srtSample = """
    1
    00:00:01,000 --> 00:00:03,000
    你好，世界

    2
    00:00:04,500 --> 00:00:06,000
    第二句
    """

    func testSubtitleUTF16LEWithBOM() {
        var data = Data([0xFF, 0xFE])
        data.append(srtSample.data(using: .utf16LittleEndian)!)
        let cues = SubtitleParser.parse(data: data, fileName: "a.srt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.first?.text, "你好，世界")
        XCTAssertEqual(cues.first?.start, 1)
    }

    func testSubtitleUTF16NoBOM() {
        let data = srtSample.data(using: .utf16LittleEndian)!
        let cues = SubtitleParser.parse(data: data, fileName: "a.srt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.last?.text, "第二句")
    }

    func testSubtitleUTF8BOMAndGBK() {
        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(srtSample.data(using: .utf8)!)
        XCTAssertEqual(
            SubtitleParser.parse(data: bom, fileName: "a.srt").count, 2)
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbData = srtSample.data(
            using: String.Encoding(rawValue: gb))!
        let cues = SubtitleParser.parse(data: gbData, fileName: "a.srt")
        XCTAssertEqual(cues.first?.text, "你好，世界")
    }

    func testSubtitleSMIParseAndCandidate() {
        let smi = """
        <SAMI><BODY>
        <SYNC Start=1000><P Class=CNCC>第一句<br>第二行
        <SYNC Start=3000><P Class=CNCC>&nbsp;
        <SYNC Start=4500><P Class=CNCC>第三句
        </BODY></SAMI>
        """
        let cues = SubtitleParser.parse(
            data: smi.data(using: .utf8)!, fileName: "a.smi")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.first?.start, 1)
        XCTAssertEqual(cues.first?.end, 3)
        XCTAssertEqual(cues.first?.text, "第一句\n第二行")
        let result = CloudSubtitleMatcher.candidates(
            videoName: "Movie.mkv",
            siblings: [file("Movie.mkv"), file("Movie.smi")])
        XCTAssertEqual(result.first?.name, "Movie.smi")
    }

    func testSubtitleSMIBilingualTakesFirstTrack() {
        // 双语 SMI 同一 SYNC 两轨并列：取首个非空轨，不粘连；
        // &NBSP; 大写清屏点不显示；Start 单引号属性可解析。
        let smi = """
        <SAMI><BODY>
        <SYNC Start=1000><P Class=ENCC>Hello<P Class=KRCC>안녕
        <SYNC Start='3000'><P Class=ENCC>&NBSP;<P Class=KRCC>&nbsp;
        <SYNC Start=4500><P Class=ENCC>It&#39;s &lt;ok&gt;
        </BODY></SAMI>
        """
        let cues = SubtitleParser.parse(
            data: smi.data(using: .utf8)!, fileName: "a.smi")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.first?.text, "Hello")
        XCTAssertEqual(cues.first?.end, 3)
        XCTAssertEqual(cues.last?.text, "It's <ok>")
    }

    func testLanguageBonusTokenBoundariesAvoidFalsePositives() {
        // Disc/Screen/Scene 含 "sc" 子串，Watch 含 "tc" 子串，French 含 "en" 子串，
        // 均不得误判为简中/繁中/英文压过真实中文字幕。
        let siblings = [
            file("Movie.2024.Disc1.eng.srt"),
            file("Movie.2024.Scene.French.srt"),
            file("Movie.2024.Watch.zh-Hant.srt"),
            file("Movie.2024.sc.srt"),
        ]
        let ranked = CloudSubtitleMatcher.candidates(
            videoName: "Movie.2024.mkv", siblings: siblings)
        XCTAssertEqual(ranked.map(\.name), [
            "Movie.2024.sc.srt",
            "Movie.2024.Watch.zh-Hant.srt",
            "Movie.2024.Disc1.eng.srt",
            "Movie.2024.Scene.French.srt",
        ])
    }

    func testExternalSubtitleRedirectStripsCredentialsCrossHost() {
        var req = URLRequest(url: URL(string: "https://cdn.other.example/sub.srt")!)
        req.setValue("__puus=secret", forHTTPHeaderField: "Cookie")
        req.setValue("Bearer tok", forHTTPHeaderField: "Authorization")
        req.setValue("UA", forHTTPHeaderField: "User-Agent")

        let cross = ExternalSubtitleLoader.sanitizedRedirectRequest(
            req, from: URL(string: "https://dl.quark.cn/file"))
        XCTAssertNotNil(cross)
        XCTAssertNil(cross?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(cross?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(cross?.value(forHTTPHeaderField: "User-Agent"), "UA")

        let same = ExternalSubtitleLoader.sanitizedRedirectRequest(
            req, from: URL(string: "https://cdn.other.example/init"))
        XCTAssertEqual(same?.value(forHTTPHeaderField: "Cookie"), "__puus=secret")

        let badScheme = ExternalSubtitleLoader.sanitizedRedirectRequest(
            URLRequest(url: URL(string: "file:///etc/passwd")!),
            from: URL(string: "https://cdn.other.example/init"))
        XCTAssertNil(badScheme)
    }

    func testSubtitleDecodeHandlesDataSlice() {
        var prefixed = Data([0xAA, 0xBB, 0xEF, 0xBB, 0xBF])
        prefixed.append(srtSample.data(using: .utf8)!)
        // startIndex == 2 的 Data 子切片：不得越界崩溃。
        let slice = prefixed[2...]
        XCTAssertEqual(slice.startIndex, 2)
        let cues = ExternalSubtitleLoader.parse(data: slice, fileName: "a.srt")
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues.first?.text, "你好，世界")
    }

    func testAdaptiveBurstThrottleCoalescedInSingleWave() {
        // 24 路并发在同一突发窗口（0.5s 内）同时 429：
        // 只合并减半一次（24 -> 12）且仅计 1 波，不直接打穿到底也不永久降级。
        var adaptive = CloudAdaptiveConnections(current: 24)
        var last = (current: 24, shouldDegrade: false)
        for i in 0..<24 {
            last = adaptive.recordThrottle(now: 10.0 + Double(i) * 0.02)
        }
        XCTAssertEqual(last.current, 12)
        XCTAssertFalse(last.shouldDegrade)
        // 超过突发合并窗后的新一波才继续减半（12 -> 6）。
        let nextWave = adaptive.recordThrottle(now: 11.0)
        XCTAssertEqual(nextWave.current, 6)
        XCTAssertFalse(nextWave.shouldDegrade)
    }
}
