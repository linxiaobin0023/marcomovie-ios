import XCTest
@testable import MarcoMovie

/// 模型层基础测试：Codable 往返与默认值。CI 不跑测试，供本地 Xcode 运行。
final class ModelTests: XCTestCase {

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    }

    // MARK: - AppSettings 默认值

    func testAppSettingsDefaults() {
        let settings = AppSettings()
        XCTAssertFalse(settings.keepAliveEnabled)
        XCTAssertEqual(settings.updateFeedURL, "")
        XCTAssertFalse(settings.preferMPVPlayer)
    }

    func testAppSettingsDecodesMissingFieldsWithDefaults() throws {
        let data = Data("{}".utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings, AppSettings())
    }

    func testAppSettingsRoundTrip() throws {
        let settings = AppSettings(keepAliveEnabled: true,
                                   updateFeedURL: "https://example.com/feed.json",
                                   preferMPVPlayer: true)
        XCTAssertEqual(try roundTrip(settings), settings)
    }

    // MARK: - SourceConfig / SourceKind

    func testSourceKindAllCasesHaveDisplayName() {
        XCTAssertEqual(SourceKind.allCases.count, 6)
        for kind in SourceKind.allCases {
            XCTAssertFalse(kind.displayName.isEmpty, "\(kind) 缺 displayName")
        }
    }

    func testSourceConfigDefaults() {
        let source = SourceConfig(name: "示例源", kind: .httpCms, api: "https://example.com/api")
        XCTAssertNil(source.ext)
        XCTAssertNil(source.jar)
        XCTAssertTrue(source.headers.isEmpty)
        XCTAssertTrue(source.enabled)
        XCTAssertEqual(source.order, 0)
    }

    func testSourceConfigRoundTrip() throws {
        let source = SourceConfig(name: "示例源",
                                  kind: .cspJar,
                                  api: "csp_XPath",
                                  ext: "{\"key\":\"value\"}",
                                  jar: "https://example.com/spider.jar",
                                  headers: ["Referer": "https://example.com"],
                                  enabled: false,
                                  order: 3)
        XCTAssertEqual(try roundTrip(source), source)
    }

    // MARK: - 媒体模型

    func testMediaItemRoundTrip() throws {
        let item = MediaItem(id: "123",
                             title: "示例影片",
                             posterURL: "https://example.com/poster.jpg",
                             remarks: "更新至12集",
                             year: "2026",
                             area: "中国大陆",
                             typeName: "电视剧",
                             description: "简介")
        XCTAssertEqual(try roundTrip(item), item)
    }

    func testMediaDetailRoundTrip() throws {
        let detail = MediaDetail(
            item: MediaItem(id: "1", title: "示例影片"),
            lines: [PlayLine(id: "line1", name: "线路一", episodes: [
                PlayEpisode(id: "ep1", title: "第1集", urlHint: "https://example.com/1.m3u8"),
                PlayEpisode(id: "ep2", title: "第2集", urlHint: "https://example.com/2.m3u8")
            ])]
        )
        XCTAssertEqual(try roundTrip(detail), detail)
    }

    func testPlayResultRoundTrip() throws {
        let result = PlayResult(url: "https://example.com/play.m3u8",
                                headers: ["Referer": "https://example.com"],
                                format: "m3u8")
        XCTAssertEqual(try roundTrip(result), result)
    }

    func testMediaCategoryRoundTrip() throws {
        let category = MediaCategory(id: "2", name: "电视剧")
        XCTAssertEqual(try roundTrip(category), category)
    }

    // MARK: - 记录模型（日期经 ISO8601 往返只断言关键字段）

    func testFavoriteRecordRoundTrip() throws {
        let record = FavoriteRecord(sourceId: UUID(),
                                    sourceName: "示例源",
                                    item: MediaItem(id: "9", title: "收藏影片"))
        let decoded = try roundTrip(record)
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.sourceId, record.sourceId)
        XCTAssertEqual(decoded.sourceName, "示例源")
        XCTAssertEqual(decoded.item, record.item)
    }

    func testHistoryRecordRoundTrip() throws {
        let record = HistoryRecord(sourceId: UUID(),
                                   sourceName: "示例源",
                                   item: MediaItem(id: "9", title: "历史影片"),
                                   episodeTitle: "第3集",
                                   positionSeconds: 600,
                                   durationSeconds: 2700)
        let decoded = try roundTrip(record)
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.episodeTitle, "第3集")
        XCTAssertEqual(decoded.positionSeconds, 600)
        XCTAssertEqual(decoded.durationSeconds, 2700)
    }

    func testHistoryRecordStoredEpisodeAndLegacyDecode() throws {
        let ep = PlayEpisode(id: "ep3", title: "第3集",
                             urlHint: "https://example.com/ep3", flag: "线路一")
        let record = HistoryRecord(sourceId: UUID(), sourceName: "示例源",
                                   item: MediaItem(id: "9", title: "历史影片"),
                                   episodeTitle: "第3集", episode: ep,
                                   lineName: "线路一",
                                   positionSeconds: 600, durationSeconds: 2700)
        let decoded = try roundTrip(record)
        XCTAssertEqual(decoded.storedEpisode, ep)
        XCTAssertEqual(decoded.lineName, "线路一")
        // 旧存档无集字段：解码成功且 storedEpisode 为 nil（走旧路径）。
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","sourceId":"\(UUID().uuidString)",
         "sourceName":"旧源","item":{"id":"9","title":"历史影片"},
         "episodeTitle":"第3集","positionSeconds":600,
         "durationSeconds":2700,"updatedAt":0}
        """
        let legacy = try JSONDecoder().decode(HistoryRecord.self,
                                              from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.storedEpisode)
        XCTAssertEqual(legacy.episodeTitle, "第3集")
    }

    func testAppearanceModeDefaultRoundTripAndLegacy() throws {
        XCTAssertEqual(AppSettings().appearanceMode, "system")
        var settings = AppSettings()
        settings.appearanceMode = "dark"
        XCTAssertEqual(try roundTrip(settings).appearanceMode, "dark")
        // 旧存档无 appearanceMode 字段 → 默认跟随系统。
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(legacy.appearanceMode, "system")
        XCTAssertNil(MMAppearanceMode.system.colorScheme)
        XCTAssertEqual(MMAppearanceMode.dark.colorScheme, .dark)
        XCTAssertEqual(MMAppearanceMode.light.colorScheme, .light)
    }

    func testDownloadRecordDefaultsAndRoundTrip() throws {
        let record = DownloadRecord(title: "示例下载", url: "https://example.com/file.mp4")
        XCTAssertEqual(record.state, "pending")
        XCTAssertEqual(record.progress, 0)
        let decoded = try roundTrip(record)
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.title, "示例下载")
        XCTAssertEqual(decoded.url, "https://example.com/file.mp4")
    }
}
