import XCTest
@testable import MarcoMovie

/// Tab 调整（2026-12-23）：首页/短剧/搜索/收藏/我的，下载迁入「我的」。
/// 只测纯逻辑映射，不依赖模拟器；两套 TabBar 共用 MMRootTab 单一事实源，
/// 此处锁定顺序与旧索引语义，防硬编码漂移回归。
final class RootTabRoutingTests: XCTestCase {

    func testTabOrderAndTitles() {
        XCTAssertEqual(MMRootTab.allCases, [.home, .shortDrama, .search, .favorites, .profile])
        XCTAssertEqual(MMRootTab.allCases.map(\.title),
                       ["首页", "短剧", "搜索", "收藏", "我的"])
        XCTAssertEqual(MMRootTab.allCases.map(\.rawValue), [0, 1, 2, 3, 4])
    }

    func testTabIconsAreDistinctAndNonEmpty() {
        let icons = MMRootTab.allCases.map(\.icon)
        let selected = MMRootTab.allCases.map(\.selectedIcon)
        XCTAssertTrue(icons.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(selected.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(Set(icons).count, icons.count)
        // 下载图标不再出现在 Tab 上（已迁入「我的」入口）。
        XCTAssertFalse(icons.contains("arrow.down"))
        XCTAssertFalse(selected.contains("arrow.down"))
    }

    func testNewIndexRouting() {
        XCTAssertEqual(MMRootTabRouting.route(forIndex: 0)?.tab, .home)
        XCTAssertEqual(MMRootTabRouting.route(forIndex: 1)?.tab, .shortDrama)
        XCTAssertEqual(MMRootTabRouting.route(forIndex: 2)?.tab, .search)
        XCTAssertEqual(MMRootTabRouting.route(forIndex: 3)?.tab, .favorites)
        XCTAssertEqual(MMRootTabRouting.route(forIndex: 4)?.tab, .profile)
        XCTAssertNil(MMRootTabRouting.route(forIndex: 5))
        XCTAssertNil(MMRootTabRouting.route(forIndex: -1))
        // 新索引不预推二级页。
        for index in 0...4 {
            XCTAssertNil(MMRootTabRouting.route(forIndex: index)?.profileRoute)
        }
    }

    /// 旧索引按语义映射不按数字直通：旧 1 搜索→新 2、旧 2 收藏→新 3，
    /// 旧 3 下载→「我的」+ push 下载页（旧下载深链兼容）。
    func testLegacyIndexRouting() {
        XCTAssertEqual(MMRootTabRouting.route(forLegacyIndex: 0),
                       MMRootLaunchRoute(tab: .home))
        XCTAssertEqual(MMRootTabRouting.route(forLegacyIndex: 1),
                       MMRootLaunchRoute(tab: .search))
        XCTAssertEqual(MMRootTabRouting.route(forLegacyIndex: 2),
                       MMRootLaunchRoute(tab: .favorites))
        XCTAssertEqual(MMRootTabRouting.route(forLegacyIndex: 3),
                       MMRootLaunchRoute(tab: .profile, profileRoute: .downloads))
        XCTAssertEqual(MMRootTabRouting.route(forLegacyIndex: 4),
                       MMRootLaunchRoute(tab: .profile))
        XCTAssertNil(MMRootTabRouting.route(forLegacyIndex: 5))
        XCTAssertNil(MMRootTabRouting.route(forLegacyIndex: -1))
    }

    func testLaunchArgumentParsing() {
        XCTAssertNil(MMRootTabRouting.launchRoute(arguments: ["MarcoMovie"]))
        XCTAssertEqual(MMRootTabRouting.launchRoute(arguments: ["-MMTab", "1"])?.tab,
                       .shortDrama)
        XCTAssertEqual(MMRootTabRouting.launchRoute(arguments: ["-MMTabLegacy", "3"]),
                       MMRootLaunchRoute(tab: .profile, profileRoute: .downloads))
        // 显式旧语义优先于新索引，避免旧脚本参数被误读。
        XCTAssertEqual(
            MMRootTabRouting.launchRoute(arguments: ["-MMTab", "1", "-MMTabLegacy", "1"])?.tab,
            .search)
        // 参数缺值/非数字不崩、回落 nil（正常启动首页）。
        XCTAssertNil(MMRootTabRouting.launchRoute(arguments: ["-MMTab"]))
        XCTAssertNil(MMRootTabRouting.launchRoute(arguments: ["-MMTab", "abc"]))
        XCTAssertNil(MMRootTabRouting.launchRoute(arguments: ["-MMTab", "9"]))
    }

    func testHasTabArgument() {
        XCTAssertTrue(MMRootTabRouting.hasTabArgument(arguments: ["-MMTab", "0"]))
        XCTAssertTrue(MMRootTabRouting.hasTabArgument(arguments: ["-MMTabLegacy", "3"]))
        XCTAssertFalse(MMRootTabRouting.hasTabArgument(arguments: []))
    }

    // MARK: - 下载入口角标

    private func record(state: String, kind: String? = nil) -> DownloadRecord {
        var record = DownloadRecord(title: "示例", url: "https://example.com/a.mp4",
                                    state: state)
        record.kind = kind
        return record
    }

    func testDownloadsEntrySummary() {
        XCTAssertEqual(DownloadsEntrySummary.valueText(records: []), "暂无下载")
        XCTAssertEqual(
            DownloadsEntrySummary.valueText(records: [record(state: "completed")]),
            "1 个任务")
        XCTAssertEqual(
            DownloadsEntrySummary.valueText(records: [
                record(state: "downloading"),
                record(state: "pending", kind: "torrent"),
                record(state: "completed"),
                record(state: "paused"),
                record(state: "failed"),
            ]),
            "2 个下载中")
        XCTAssertEqual(
            DownloadsEntrySummary.activeCount(records: [
                record(state: "paused"), record(state: "completed"),
            ]),
            0)
    }
}
