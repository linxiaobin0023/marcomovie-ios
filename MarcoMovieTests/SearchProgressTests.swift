import XCTest
@testable import MarcoMovie

/// Blind Press S1/T3（2026-12-25）纯逻辑测试：
/// S1 聚合搜索 29 条后 26s 仍「正在搜索」无完成态；
/// T3 空关键词提交零反馈。
final class SearchProgressTests: XCTestCase {

    // MARK: S1 根因量化：无总时限时 106 源理论最长约 112s

    func testWorstCaseWithoutOverallDeadline() {
        // 106 源 ÷ 并发 8 = 14 波 × 单源 8s = 112s，26s 未收尾是
        // 设计上限问题，不是状态机卡死。
        XCTAssertEqual(AggregateSearchProgress.worstCaseSeconds(totalSources: 106), 112)
        XCTAssertEqual(AggregateSearchProgress.worstCaseSeconds(totalSources: 8), 8)
        XCTAssertEqual(AggregateSearchProgress.worstCaseSeconds(totalSources: 9), 16)
        XCTAssertEqual(AggregateSearchProgress.worstCaseSeconds(totalSources: 0), 0)
        // 总时限必须显著小于无封顶上限，整轮才有界收尾。
        XCTAssertLessThan(AggregateSearchProgress.overallDeadlineSeconds,
                          AggregateSearchProgress.worstCaseSeconds(totalSources: 106))
    }

    // MARK: S1 总时限截断：有效超时有界、尾部不再新启

    func testEffectiveTimeoutCappedByRemaining() {
        // 剩余充足：给满单源 8s，不截断。
        XCTAssertEqual(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 20), 8)
        XCTAssertEqual(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 8), 8)
        // 剩余不足单源上限：截断到剩余，在飞源最迟总时限时刻返回。
        XCTAssertEqual(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 3.5), 3.5)
        XCTAssertEqual(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 1), 1)
        // 剩余不足 1s：不再新启，该源计无响应收尾。
        XCTAssertNil(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 0.9))
        XCTAssertNil(AggregateSearchProgress.effectiveTimeout(remainingSeconds: 0))
        XCTAssertNil(AggregateSearchProgress.effectiveTimeout(remainingSeconds: -5))
    }

    func testDeadlineTruncationFlag() {
        XCTAssertFalse(AggregateSearchProgress.isDeadlineTruncated(effectiveTimeout: 8))
        XCTAssertTrue(AggregateSearchProgress.isDeadlineTruncated(effectiveTimeout: 3.5))
    }

    // MARK: S1 进度与完成态文案

    func testSearchingTextShowsCompletedProgress() {
        XCTAssertEqual(
            AggregateSearchProgress.searchingText(completedSources: 73,
                                                  totalSources: 106,
                                                  cardCount: 29),
            "正在搜索 106 个源…已完成 73/106，已出 29 条")
        // 已完成数钳制在 [0, 总数]，不出现 107/106 或负数。
        XCTAssertEqual(
            AggregateSearchProgress.searchingText(completedSources: 999,
                                                  totalSources: 106,
                                                  cardCount: 29),
            "正在搜索 106 个源…已完成 106/106，已出 29 条")
        XCTAssertEqual(
            AggregateSearchProgress.searchingText(completedSources: -1,
                                                  totalSources: 106,
                                                  cardCount: 0),
            "正在搜索 106 个源…已完成 0/106，已出 0 条")
    }

    func testFinishedTextAlwaysPresentWithFailedCount() {
        // 无失败也必出完成态（旧实现 userNotice=nil 时无声收尾）。
        XCTAssertEqual(
            AggregateSearchProgress.finishedText(totalSources: 106,
                                                 cardCount: 29,
                                                 failedSources: 0),
            "已搜完 106 个源，共 29 条")
        // 有无响应（含总时限未轮到）明示数量。
        XCTAssertEqual(
            AggregateSearchProgress.finishedText(totalSources: 106,
                                                 cardCount: 29,
                                                 failedSources: 12),
            "已搜完 106 个源，共 29 条，12 个源无响应")
        // 无响应数钳制不超过总源数。
        XCTAssertEqual(
            AggregateSearchProgress.finishedText(totalSources: 3,
                                                 cardCount: 0,
                                                 failedSources: 99),
            "已搜完 3 个源，共 0 条，3 个源无响应")
    }

    func testFinishedEmptyText() {
        XCTAssertEqual(
            AggregateSearchProgress.finishedEmptyText(totalSources: 106,
                                                      failedSources: 0),
            "已搜完 106 个源，没有找到结果，换个关键词试试。")
        XCTAssertEqual(
            AggregateSearchProgress.finishedEmptyText(totalSources: 106,
                                                      failedSources: 12),
            "已搜完 106 个源，12 个源无响应，其余源没有找到结果，换个关键词再试。")
    }

    // MARK: T3 空关键词判定

    func testEmptyKeywordDetection() {
        XCTAssertTrue(AggregateSearchProgress.isEmptyKeyword(""))
        XCTAssertTrue(AggregateSearchProgress.isEmptyKeyword("   "))
        XCTAssertTrue(AggregateSearchProgress.isEmptyKeyword(" \n\t "))
        XCTAssertFalse(AggregateSearchProgress.isEmptyKeyword("云"))
        XCTAssertFalse(AggregateSearchProgress.isEmptyKeyword(" 云 "))
        XCTAssertEqual(AggregateSearchProgress.emptyKeywordHint, "请输入关键词再搜索")
    }

    // MARK: 复按 第一次回车不搜（预测候选条吞提交）

    func testHardwareReturnInterceptedForPredictiveLanguages() {
        // 英文/无语言标识：硬件回车由搜索框接管，不等候选条放行。
        XCTAssertTrue(SearchSubmitPolicy
            .shouldInterceptHardwareReturn(primaryLanguage: "en"))
        XCTAssertTrue(SearchSubmitPolicy
            .shouldInterceptHardwareReturn(primaryLanguage: "en-US"))
        XCTAssertTrue(SearchSubmitPolicy
            .shouldInterceptHardwareReturn(primaryLanguage: nil))
        XCTAssertTrue(SearchSubmitPolicy
            .shouldInterceptHardwareReturn(primaryLanguage: ""))
    }

    func testHardwareReturnInterceptedForCompositionLanguagesToo() {
        // 第三轮复按诊断实证：中文拼音键盘下英文词是 marked
        // text，旧「组字语言不截」让第一次回车被 IME 提交组字
        // 串吞掉。搜索框回车恒接管，unmarkText 提交的正是同一
        // 串文本，选候选上屏汉字不经回车、合同不破。
        for language in ["zh", "zh-Hans", "zh-Hant", "ja", "ko-KR"] {
            XCTAssertTrue(SearchSubmitPolicy
                .isCompositionLanguage(language), language)
            XCTAssertTrue(SearchSubmitPolicy
                .shouldInterceptHardwareReturn(primaryLanguage: language),
                language)
        }
        XCTAssertFalse(SearchSubmitPolicy.isCompositionLanguage("en"))
        XCTAssertFalse(SearchSubmitPolicy.isCompositionLanguage(nil))
    }

    func testSubmitDedupOnlySwallowsSameKeywordWithinWindow() {
        // 同次回车多路触发：窗内同词只处理第一次。
        XCTAssertFalse(SearchSubmitPolicy.shouldProcessSubmit(
            now: 100.1, lastSubmitAt: 100, keyword: "Avengers",
            lastKeyword: "Avengers"))
        // 换词立刻回车：真提交，不吞（空提交后打字回车同理）。
        XCTAssertTrue(SearchSubmitPolicy.shouldProcessSubmit(
            now: 100.1, lastSubmitAt: 100, keyword: "Avengers",
            lastKeyword: ""))
        XCTAssertTrue(SearchSubmitPolicy.shouldProcessSubmit(
            now: 100.1, lastSubmitAt: 100, keyword: "Batman",
            lastKeyword: "Avengers"))
        // 超窗同词再回车：重新搜索，不吞。
        XCTAssertTrue(SearchSubmitPolicy.shouldProcessSubmit(
            now: 100.5, lastSubmitAt: 100, keyword: "Avengers",
            lastKeyword: "Avengers"))
        // 首次提交（无历史）必处理。
        XCTAssertTrue(SearchSubmitPolicy.shouldProcessSubmit(
            now: 100, lastSubmitAt: 0, keyword: "Avengers",
            lastKeyword: ""))
    }

    // MARK: 品味 完成态无响应降次要（数据不删）

    func testFinishedTextPartsDemoteFailedCount() {
        let parts = AggregateSearchProgress.finishedTextParts(
            totalSources: 106, cardCount: 29, failedSources: 12)
        XCTAssertEqual(parts.primary, "已搜完 106 个源，共 29 条")
        XCTAssertEqual(parts.secondary, "12 个源无响应")
        // 全句拼回不丢数（VoiceOver 口径不变）。
        XCTAssertEqual(
            AggregateSearchProgress.finishedText(
                totalSources: 106, cardCount: 29, failedSources: 12),
            "已搜完 106 个源，共 29 条，12 个源无响应")
        let clean = AggregateSearchProgress.finishedTextParts(
            totalSources: 106, cardCount: 29, failedSources: 0)
        XCTAssertNil(clean.secondary)
    }
}

/// Blind Press 复按（2026-12-25）首页纯逻辑：刷新浮层文案、
/// Hero 类型串去重。浮层位置/对比度靠实按验收，此处只锁文案与去重。
final class HomeRefreshHeroTextTests: XCTestCase {

    func testRefreshFeedbackText() {
        XCTAssertEqual(HomeRefreshFeedback.refreshing.text, "正在刷新")
        XCTAssertEqual(HomeRefreshFeedback.done.text, "已刷新")
        XCTAssertEqual(HomeRefreshFeedback.failed.text, "刷新失败，先看现在的")
    }

    func testHeroMetaDedup() {
        XCTAssertEqual(
            HeroTextPolicy.dedupedParts(["2026", "中国大陆", "电视剧"]),
            ["2026", "中国大陆", "电视剧"])
        // 「剧情·剧情」式重复只留一个，顺序不变。
        XCTAssertEqual(
            HeroTextPolicy.dedupedParts(["剧情", "剧情", "爱情"]),
            ["剧情", "爱情"])
        XCTAssertEqual(
            HeroTextPolicy.dedupedParts([nil, " ", "电影", "电影"]),
            ["电影"])
        XCTAssertEqual(HeroTextPolicy.dedupedParts([nil, nil]), [])
    }

    func testHeroTagDescriptionDedupAndMetaExclusion() {
        // 截图实样：标签串内重复 + 与 meta 行「电视剧」重复。
        XCTAssertEqual(
            HeroTextPolicy.dedupedTagDescription(
                "国产剧 / 连续剧 / 连续 / 剧情 / 爱情 / 奇幻 / 电视剧 / 古装 / 国产",
                excluding: ["2026", "中国大陆", "电视剧"]),
            "国产剧 / 连续剧 / 连续 / 剧情 / 爱情 / 奇幻 / 古装 / 国产")
        XCTAssertEqual(
            HeroTextPolicy.dedupedTagDescription("剧情 / 剧情 / 爱情"),
            "剧情 / 爱情")
        // 全部与 meta 重复：整行隐藏（空串）。
        XCTAssertEqual(
            HeroTextPolicy.dedupedTagDescription(
                "电视剧 / 剧情 / 电视剧", excluding: ["电视剧", "剧情"]),
            "")
    }

    func testHeroProseDescriptionUntouched() {
        // 散文（无斜杠或长句）原样保留，不按标签串切。
        let prose = "他回到了故乡，发现一切都变了。"
        XCTAssertEqual(HeroTextPolicy.dedupedTagDescription(prose), prose)
        let longSlash = "这是一个很长的句子用来说明剧情走向 / 另一个同样很长的句子继续说明 / 第三个长句收尾"
        XCTAssertEqual(
            HeroTextPolicy.dedupedTagDescription(longSlash), longSlash)
    }
}
