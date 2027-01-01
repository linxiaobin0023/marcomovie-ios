import SwiftUI

/// 首页筛选（2026-12-27 双击展开；同日整改补远程通道）：
/// 安卓静态证据（apk-analysis VideoFilters/InlineFilters/
/// MobileFilterSheet）：维度 class 类型 / area 国家地区 /
/// year 年份（DIMENSIONS+LABELS），源站 filters 给远程定义
/// （key/name/value[{n,v}]，含 sort/lang/letter/state/tag 等
/// 扩展维度）走 category extend 传参；无远程定义时本地维度
/// = 预设选项（类型 10/地区 10/年份当年起）∪ 已加载条目
/// 资料提取，且 allowedKey（class/genre/area/region/country/
/// year/lang）仍可把条件传给源站。iOS 对齐双通道：
/// 引擎 supportsRemoteFilter 时组装 extend 请求源站筛选，
/// 结果再按已加载资料本地核对（源忽略条件也不串片）；
/// 不支持的引擎（插件/WebView）只本地过滤，面板明示通道。
/// 筛选面板展开/收起口径（Blind Press 复按 2027-01-01 残留）：
/// 手动展开只在停留首页期间有效——离开首页（切 Tab/进详情）
/// 即收起，回首页不再是展开态；再点首页 Tab、点当前分类
/// chip（含「推荐」）同样收起，但保留已选筛选条件。
/// 双击分类条是展开/收起入口：面板开着时双击的第一击会先
/// 落到当前分类 chip 上把面板收起，第二击的双击手势不得
/// 再把面板打开，否则双击关闭永远关不掉。
enum HomeFilterPanelPolicy {
    /// 点当前分类 chip（含推荐 nil）：不重拉、不清选择，只收面板。
    static func collapsesOnCategoryTap(selectedCategoryId: String?,
                                       tappedCategoryId: String?) -> Bool {
        selectedCategoryId == tappedCategoryId
    }

    /// 双击手势想打开面板时，若面板刚被双击第一击的
    /// 同类 chip 点按收起（0.5s 内），这次双击的本意是
    /// 关闭，忽略打开。面板原本关着时第一击无收起记录，
    /// 双击照常打开。
    static func shouldIgnoreDoubleTapOpen(
        lastCategoryTapCollapse: Date?, now: Date) -> Bool {
        guard let lastCategoryTapCollapse else { return false }
        let elapsed = now.timeIntervalSince(lastCategoryTapCollapse)
        return elapsed >= 0 && elapsed < 0.5
    }
}

enum HomeSort: String, CaseIterable, Equatable {
    case recommended
    case ratingDesc
    case yearDesc
    case yearAsc
    case titleAsc

    var title: String {
        switch self {
        case .recommended: return "推荐"
        case .ratingDesc: return "评分高"
        case .yearDesc: return "年份新"
        case .yearAsc: return "年份旧"
        case .titleAsc: return "片名"
        }
    }
}

/// 一次筛选选择；nil = 该维度「全部」。排序默认推荐（源序）。
/// remoteValues/remoteLabels 按归一维度存源站定义的选择
/// （传参值与展示名可不同）；class/area/year 同时镜像到
/// type/area/year 展示名，供本地核对过滤。
struct HomeFilterSelection: Equatable {
    var type: String?
    var area: String?
    var year: String?
    var sort: HomeSort = .recommended
    var remoteValues: [String: String] = [:]
    var remoteLabels: [String: String] = [:]

    /// class/area/year 之外的远程维度数（排序/语言/字母等）。
    private var extraRemoteCount: Int {
        remoteValues.keys.filter {
            !["class", "area", "year"].contains($0)
        }.count
    }

    var isActive: Bool {
        type != nil || area != nil || year != nil
            || sort != .recommended || extraRemoteCount > 0
    }

    var activeCount: Int {
        [type != nil, area != nil, year != nil, sort != .recommended]
            .filter { $0 }.count + extraRemoteCount
    }

    mutating func clear() {
        type = nil
        area = nil
        year = nil
        sort = .recommended
        remoteValues = [:]
        remoteLabels = [:]
    }

    /// 选远程定义选项（choice=nil 为「全部」/再点取消）。
    mutating func pickRemote(dimension: String,
                             choice: SourceFilterChoice?) {
        if let choice {
            remoteValues[dimension] = choice.value
            remoteLabels[dimension] = choice.label
        } else {
            remoteValues[dimension] = nil
            remoteLabels[dimension] = nil
        }
        switch dimension {
        case "class": type = choice?.label
        case "area": area = choice?.label
        case "year": year = choice?.label
        default: break
        }
    }

    /// 选本地维度选项：清掉该维度远程值，extend 走本地键组装。
    mutating func pickLocal(dimension: String, label: String?) {
        remoteValues[dimension] = nil
        remoteLabels[dimension] = nil
        switch dimension {
        case "class": type = label
        case "area": area = label
        case "year": year = label
        default: break
        }
    }
}

/// 本地可选维度：已加载条目提取 ∪ 安卓预设（源没给资料时
/// 面板也不空，远程通道可直接拿预设条件请求源站）。
struct HomeFilterDimensions: Equatable {
    var types: [String] = []
    var areas: [String] = []
    var years: [String] = []

    var hasMetadata: Bool {
        types.count > 1 || areas.count > 1 || years.count > 1
    }
}

enum HomeFilterPolicy {
    /// 单维度选项上限：源资料脏（每条一个类型）时不把面板撑爆。
    static let maxOptions = 24

    /// 安卓 VideoFilters 本地预设（definitions() 静态证据）。
    static let presetTypes = ["剧情", "喜剧", "动作", "爱情", "科幻",
                              "悬疑", "犯罪", "惊悚", "动画", "纪录片"]
    static let presetAreas = ["中国大陆", "中国香港", "中国台湾", "美国",
                              "英国", "日本", "韩国", "法国", "印度", "泰国"]

    static func dimensions(
        from items: [MediaItem],
        currentYear: Int = Calendar.current.component(.year, from: Date())
    ) -> HomeFilterDimensions {
        let extractedTypes = rankedOptions(
            items.flatMap { typeTokens($0.typeName) })
        let extractedAreas = rankedOptions(
            items.compactMap { cleaned($0.area) })
        let extractedYears = rankedYears(
            items.compactMap { yearValue($0.year) })
        let presetYears = (0..<15).map { String(currentYear - $0) }
        return HomeFilterDimensions(
            types: Array((extractedTypes
                + presetTypes.filter { !extractedTypes.contains($0) })
                .prefix(maxOptions)),
            areas: Array((extractedAreas
                + presetAreas.filter { !extractedAreas.contains($0) })
                .prefix(maxOptions)),
            years: rankedYears(extractedYears + presetYears))
    }

    /// 组装源站筛选传参（安卓 remoteValues 口径）：
    /// 有远程定义的维度用定义 key+选择值；无定义的
    /// class/area/year 用维度名作键、展示名作值（地区名
    /// 归一：中国大陆→大陆等）。引擎不支持远程时返回空，
    /// 调用方只做本地过滤并明示。
    static func extend(selection: HomeFilterSelection,
                       definitions: [SourceFilterDefinition],
                       supportsRemote: Bool) -> [String: String] {
        guard supportsRemote else { return [:] }
        var result: [String: String] = [:]
        var covered = Set<String>()
        for definition in definitions {
            covered.insert(definition.dimension)
            if let value = selection.remoteValues[definition.dimension] {
                result[definition.key] = value
            }
        }
        if !covered.contains("class"), let type = selection.type {
            result["class"] = type
        }
        if !covered.contains("area"), let area = selection.area {
            result["area"] = normalizedAreaForRemote(area)
        }
        if !covered.contains("year"), let year = selection.year,
           let value = yearValue(year) {
            result["year"] = value
        }
        return result
    }

    static func normalizedAreaForRemote(_ area: String) -> String {
        area.replacingOccurrences(of: "中国大陆", with: "大陆")
            .replacingOccurrences(of: "中国香港", with: "香港")
            .replacingOccurrences(of: "中国台湾", with: "台湾")
    }

    /// 本地过滤 + 排序，稳定序：同键保持源序（推荐序不打乱）。
    /// - `remoteApplied == false`（纯本地通道）：要求条目具备匹配元数据。
    /// - `remoteApplied == true`（源站已按 extend 筛选返回）：CMS/CSP 列表卡片常省略
    ///   `area`/`year`/细分类字段，或含区间年份（「更早」「2010-2019」）/别名分类，
    ///   此时只剔除**明确有值且冲突**的条目，不把缺失元数据或区间选项全量清空。
    static func apply(_ items: [MediaItem],
                      selection: HomeFilterSelection,
                      remoteApplied: Bool = false) -> [MediaItem] {
        // 未筛选快路径：body 每次求值都调 apply，数百条目
        // 不做无谓全量过滤拷贝。
        guard selection.isActive else { return items }
        var result = items.filter { item in
            if let type = selection.type {
                if remoteApplied {
                    // 源站自声明 class 维度时其 label/value 往往与列表父分类名不同，信任源站结果；
                    // 非声明维度则仅在条目有明确 typeName 且无匹配/包含时剔除。
                    if selection.remoteValues["class"] == nil {
                        let tokens = typeTokens(item.typeName)
                        if !tokens.isEmpty,
                           !tokens.contains(where: { $0 == type || $0.contains(type) || type.contains($0) }) {
                            return false
                        }
                    }
                } else if !typeTokens(item.typeName).contains(type) {
                    return false
                }
            }
            if let area = selection.area {
                if remoteApplied {
                    if cleaned(item.area) != nil, !areaMatches(item.area, area) {
                        return false
                    }
                } else if !areaMatches(item.area, area) {
                    return false
                }
            }
            if let year = selection.year {
                if remoteApplied {
                    // 仅当筛选条件是单一精确 4 位年份（非「更早」「2010-2019」等区间）
                    // 且条目自身带有明确年份且不一致时才剔除。
                    if let exactSelected = exactFourDigitYear(year),
                       let itemYear = yearValue(item.year),
                       itemYear != exactSelected {
                        return false
                    }
                } else if yearValue(item.year) != yearValue(year) {
                    return false
                }
            }
            return true
        }
        switch selection.sort {
        case .recommended:
            break
        case .ratingDesc:
            result = stableSorted(result) {
                ($0.rating ?? -1) > ($1.rating ?? -1)
            }
        case .yearDesc:
            result = stableSorted(result) {
                (Int(yearValue($0.year) ?? "") ?? 0)
                    > (Int(yearValue($1.year) ?? "") ?? 0)
            }
        case .yearAsc:
            result = stableSorted(result) {
                (Int(yearValue($0.year) ?? "") ?? Int.max)
                    < (Int(yearValue($1.year) ?? "") ?? Int.max)
            }
        case .titleAsc:
            result = stableSorted(result) {
                $0.title.localizedCompare($1.title) == .orderedAscending
            }
        }
        return result
    }

    /// 精确单一 4 位年份（「2024」「2024年」返回 `"2024"`；
    /// 区间/模糊标签如「2010-2019」「2010之前」「更早」返回 nil）。
    static func exactFourDigitYear(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasSuffix("年") ? String(trimmed.dropLast()) : trimmed
        guard stripped.count == 4, stripped.allSatisfy(\.isNumber) else {
            return nil
        }
        return stripped
    }

    /// typeName 常是「剧情 / 犯罪」「国产剧、连续剧」式串，拆词。
    /// 转换插件源旧包把 tags 拼成「备注 / 年份 / 地区 / 类型」
    /// （如「更新至第14集 / 2026 / 大陆 / 国产剧」），非类型词
    /// 必须剔除，否则筛选类型行混入更新状态/年份/地区/清晰度
    /// （Blind Press 2027-01-01）。本地过滤与维度提取共用此
    /// 口径，剔除后仍能按真类型命中。
    static func typeTokens(_ typeName: String?) -> [String] {
        guard let typeName else { return [] }
        return typeName
            .components(separatedBy: CharacterSet(charactersIn: "/、,，|·"))
            .compactMap { cleaned($0) }
            .filter { !isNonTypeToken($0) }
    }

    /// 非类型词判定：更新状态、纯年份、纯地区、清晰度/语言标。
    static func isNonTypeToken(_ token: String) -> Bool {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return true }
        // 更新状态：更新至第X集/已完结/连载中/全X集/第X集…
        if value.contains("更新") || value.contains("完结")
            || value.contains("连载") {
            return true
        }
        if value.range(of: #"^(全|共)?\d+\s*集(全)?$"#,
                       options: .regularExpression) != nil
            || value.range(of: #"^第\s*\d+\s*集$"#,
                           options: .regularExpression) != nil {
            return true
        }
        // 纯年份归年份维度，不进类型行。
        if exactFourDigitYear(value) != nil { return true }
        // 纯地区归地区维度（大陆综艺等复合类型保留）。
        let areaOnly: Set<String> = [
            "大陆", "内地", "香港", "台湾", "中国大陆", "中国香港",
            "中国台湾", "美国", "英国", "日本", "韩国", "法国",
            "印度", "泰国", "德国", "加拿大", "澳大利亚", "俄罗斯",
            "西班牙", "意大利", "新加坡", "马来西亚", "越南",
        ]
        if areaOnly.contains(value) { return true }
        // 清晰度/字幕语言标：HD中字/HD国语/4K/蓝光/超清…
        let upper = value.uppercased()
        let qualityMarks = ["HD", "SD", "4K", "8K", "1080P", "720P",
                            "480P", "蓝光", "超清", "高清", "标清"]
        if qualityMarks.contains(where: { upper.contains($0) }) {
            return true
        }
        // 字幕/配音语言标只认整词，不误伤含语言名的真类型。
        if ["中字", "国语", "粤语", "双字", "无字幕", "中英双字"]
            .contains(value) {
            return true
        }
        return false
    }

    /// 年份取首个 4 位数字（「2024」「2024年」都认），无则 nil。
    static func yearValue(_ year: String?) -> String? {
        guard let year else { return nil }
        var digits = ""
        for ch in year {
            if ch.isNumber {
                digits.append(ch)
                if digits.count == 4 { return digits }
            } else if !digits.isEmpty {
                digits = ""
            }
        }
        return nil
    }

    /// 地区匹配容忍「中国大陆」vs「大陆」式包含关系，双向。
    static func areaMatches(_ itemArea: String?, _ selected: String) -> Bool {
        guard let value = cleaned(itemArea) else { return false }
        return value == selected
            || value.contains(selected)
            || selected.contains(value)
    }

    private static func cleaned(_ text: String?) -> String? {
        let value = (text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "未知", value != "其他" else {
            return nil
        }
        return value
    }

    private static func rankedOptions(_ values: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        return counts
            .sorted {
                $0.value != $1.value
                    ? $0.value > $1.value
                    : $0.key.localizedCompare($1.key) == .orderedAscending
            }
            .prefix(maxOptions)
            .map(\.key)
    }

    private static func rankedYears(_ values: [String]) -> [String] {
        Array(Set(values))
            .sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
            .prefix(maxOptions)
            .map { $0 }
    }

    private static func stableSorted(
        _ items: [MediaItem],
        by areInIncreasingOrder: (MediaItem, MediaItem) -> Bool
    ) -> [MediaItem] {
        items.enumerated()
            .sorted {
                if areInIncreasingOrder($0.element, $1.element) { return true }
                if areInIncreasingOrder($1.element, $0.element) { return false }
                return $0.offset < $1.offset
            }
            .map(\.element)
    }
}

/// 分类分页吸附纯逻辑（真分页跟手：拖动中页面随手指移动、
/// 松手按位移+甩动预测吸附到相邻页或回弹，首末不循环）。
enum HomePagerPolicy {
    /// 松手目标页偏移：-1 上一类 / 0 回弹 / 1 下一类。
    /// 位移过页宽 30% 或甩动预测过 55%（且真实位移 >24pt
    /// 防误触）即翻页；无相邻页时回弹。
    static func snapTarget(offset: CGFloat, predictedOffset: CGFloat,
                           width: CGFloat,
                           hasPrevious: Bool, hasNext: Bool) -> Int {
        guard width > 0 else { return 0 }
        let commitByDrag = abs(offset) > width * 0.30
        let commitByFlick = abs(offset) > 24
            && abs(predictedOffset) > width * 0.55
            && (predictedOffset < 0) == (offset < 0)
        guard commitByDrag || commitByFlick else { return 0 }
        if offset < 0 { return hasNext ? 1 : 0 }
        return hasPrevious ? -1 : 0
    }

    /// 拖动中显示偏移：有相邻页 1:1 跟手；到头方向橡皮筋
    /// 阻尼（0.35），明示无更多分类且松手回弹。
    static func resistedOffset(_ translation: CGFloat,
                               hasPrevious: Bool,
                               hasNext: Bool) -> CGFloat {
        if translation < 0, !hasNext { return translation * 0.35 }
        if translation > 0, !hasPrevious { return translation * 0.35 }
        return translation
    }
}

/// 筛选面板（D4 毛玻璃，内嵌分类条下方，对齐安卓 InlineFilters
/// 展开形态）：源站定义维度行在前（类型/地区/年份/排序/语言…），
/// 未被定义覆盖的本地维度行补齐，点击即时生效、可清除、可收起。
/// channelNote 明示当前通道（源站筛选/本地筛选），不冒充。
struct HomeFilterPanel: View {
    let dimensions: HomeFilterDimensions
    let definitions: [SourceFilterDefinition]
    let channelNote: String
    @Binding var selection: HomeFilterSelection
    let onCollapse: () -> Void

    private var coveredDimensions: Set<String> {
        Set(definitions.map(\.dimension))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("筛选")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(MMDesign.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if selection.activeCount > 0 {
                    Text("已选 \(selection.activeCount) 项")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(MMDesign.textSecondary)
                }
                Spacer(minLength: 0)
                if selection.isActive {
                    Button("清除") { selection = HomeFilterSelection() }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                        .frame(minHeight: 44)
                        .accessibilityHint("清除全部筛选条件")
                }
                Button("收起", action: onCollapse)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(MMDesign.textSecondary)
                    .frame(minHeight: 44)
                    .accessibilityHint("收起筛选面板")
            }
            ForEach(definitions, id: \.key) { definition in
                remoteRow(definition)
            }
            if !coveredDimensions.contains("class") {
                localRow(title: "类型", dimension: "class",
                         options: dimensions.types,
                         selected: selection.type)
            }
            if !coveredDimensions.contains("area") {
                localRow(title: "国家 / 地区", dimension: "area",
                         options: dimensions.areas,
                         selected: selection.area)
            }
            if !coveredDimensions.contains("year") {
                localRow(title: "年份", dimension: "year",
                         options: dimensions.years,
                         selected: selection.year)
            }
            if !coveredDimensions.contains("sort") {
                sortRow
            }
            Text(channelNote)
                .font(.caption)
                .foregroundColor(MMDesign.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.vertical, 16)
        .mmGlass(radius: MMDesign.Radius.card)
        .padding(.horizontal, MMDesign.Space.page)
    }

    private func remoteRow(_ definition: SourceFilterDefinition)
        -> some View {
        let selectedValue = selection.remoteValues[definition.dimension]
        return VStack(alignment: .leading, spacing: 8) {
            Text(definition.label)
                .font(.caption.weight(.bold))
                .foregroundColor(MMDesign.textTertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    MMChip(title: "全部", isSelected: selectedValue == nil) {
                        var next = selection
                        next.pickRemote(dimension: definition.dimension,
                                        choice: nil)
                        selection = next
                    }
                    ForEach(definition.choices, id: \.value) { choice in
                        MMChip(title: choice.label,
                               isSelected: selectedValue == choice.value) {
                            var next = selection
                            // 再点已选 = 取消该维度。
                            next.pickRemote(
                                dimension: definition.dimension,
                                choice: selectedValue == choice.value
                                    ? nil : choice)
                            selection = next
                        }
                    }
                }
            }
        }
    }

    private func localRow(title: String, dimension: String,
                          options: [String],
                          selected: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundColor(MMDesign.textTertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    MMChip(title: "全部", isSelected: selected == nil) {
                        var next = selection
                        next.pickLocal(dimension: dimension, label: nil)
                        selection = next
                    }
                    ForEach(options, id: \.self) { option in
                        MMChip(title: option, isSelected: selected == option) {
                            var next = selection
                            next.pickLocal(
                                dimension: dimension,
                                label: selected == option ? nil : option)
                            selection = next
                        }
                    }
                }
            }
        }
    }

    private var sortRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("排序")
                .font(.caption.weight(.bold))
                .foregroundColor(MMDesign.textTertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(HomeSort.allCases, id: \.self) { sort in
                        MMChip(title: sort.title,
                               isSelected: selection.sort == sort) {
                            var next = selection
                            next.sort = sort
                            selection = next
                        }
                    }
                }
            }
        }
    }
}
