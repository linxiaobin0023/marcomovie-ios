import XCTest
@testable import MarcoMovie

/// 豆瓣评分匹配：标题精确 + 年份校验，防同名不同片串分。
final class DoubanRatingTests: XCTestCase {

    private typealias Item = DoubanRatingService.SuggestItem

    func testNormalize() {
        XCTAssertEqual(DoubanRatingService.normalize("肖申克的救赎 "), "肖申克的救赎")
        XCTAssertEqual(DoubanRatingService.normalize("The Shawshank: Redemption!"),
                       "theshawshankredemption")
        XCTAssertEqual(DoubanRatingService.normalize("云初令（2026）"), "云初令2026")
    }

    func testPickExactTitleAndYear() {
        let candidates = [
            Item(id: "1", title: "云初令", year: "2025"),
            Item(id: "2", title: "云初令", year: "2026"),
            Item(id: "3", title: "云初令外传", year: "2026"),
        ]
        XCTAssertEqual(DoubanRatingService.pick(candidates, title: "云初令", year: "2026")?.id, "2")
        // 年份对不上不凑数
        XCTAssertNil(DoubanRatingService.pick(candidates, title: "云初令", year: "2024"))
        // 无年份取首个精确匹配
        XCTAssertEqual(DoubanRatingService.pick(candidates, title: "云初令", year: nil)?.id, "1")
        // 标题不精确不匹配
        XCTAssertNil(DoubanRatingService.pick(candidates, title: "云初", year: nil))
    }

    func testQueryVariantsStripSeason() {
        XCTAssertEqual(DoubanRatingService.queryVariants("某某 第二季"),
                       ["某某 第二季", "某某"])
        XCTAssertEqual(DoubanRatingService.queryVariants("云初令"), ["云初令"])
    }

    func testYearPrefix() {
        XCTAssertEqual(DoubanRatingService.yearPrefix("2026-01-01"), "2026")
        XCTAssertNil(DoubanRatingService.yearPrefix("未知"))
        XCTAssertNil(DoubanRatingService.yearPrefix(nil))
    }
}
