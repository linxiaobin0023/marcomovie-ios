import Foundation

/// 根 Tab 单一事实源（2026-12-23 用户决定：下载迁入「我的」，
/// 腾出的位置给短剧）。官方 Liquid Glass TabBar 与 iOS 16–25
/// 自绘 dock 都从这里取顺序/文案/图标，禁止再各写一份硬编码，
/// 避免两套 TabBar 漂移（旧 selection=2/3 硬编码即此类风险）。
enum MMRootTab: Int, CaseIterable {
    case home = 0
    case shortDrama
    case search
    case favorites
    case profile

    var title: String {
        switch self {
        case .home: return "首页"
        case .shortDrama: return "短剧"
        case .search: return "搜索"
        case .favorites: return "收藏"
        case .profile: return "我的"
        }
    }

    /// D4：SF Symbols 细线、黑白灰，未选线框 / 选中填充。
    var icon: String {
        switch self {
        case .home: return "house"
        case .shortDrama: return "play.rectangle"
        case .search: return "magnifyingglass"
        case .favorites: return "heart"
        case .profile: return "person"
        }
    }

    var selectedIcon: String {
        switch self {
        case .home: return "house.fill"
        case .shortDrama: return "play.rectangle.fill"
        case .search: return "magnifyingglass"
        case .favorites: return "heart.fill"
        case .profile: return "person.fill"
        }
    }
}

/// 「我的」页内可被外部路由直达的二级页。下载不再是 Tab，
/// 旧下载入口（旧 Tab 索引 / 历史深链）落到这里 push 下载页，
/// 与用户从「我的」手动点入是同一条导航路径。
enum MMProfileRoute: Hashable {
    case downloads
}

/// 一次根路由解析结果：选哪个 Tab + 是否在「我的」内预推二级页。
struct MMRootLaunchRoute: Equatable {
    var tab: MMRootTab
    var profileRoute: MMProfileRoute? = nil
}

enum MMRootTabRouting {
    /// 再点当前首页 Tab（已在首页又点首页）：系统回顶部，
    /// 首页靠此信号收起筛选面板（onAppear/onDisappear
    /// 在已停留首页时都不发）。切到首页（此前不在首页）
    /// 不算再点，离开首页时面板已收起。
    static func isHomeReselect(current: Int, newValue: Int) -> Bool {
        current == MMRootTab.home.rawValue
            && newValue == MMRootTab.home.rawValue
    }

    /// 新索引（-MMTab）：与 MMRootTab.rawValue 一致，
    /// 0 首页 / 1 短剧 / 2 搜索 / 3 收藏 / 4 我的。
    static func route(forIndex index: Int) -> MMRootLaunchRoute? {
        guard let tab = MMRootTab(rawValue: index) else { return nil }
        return MMRootLaunchRoute(tab: tab)
    }

    /// 旧索引（-MMTabLegacy，2026-12-23 之前）：
    /// 0 首页 / 1 搜索 / 2 收藏 / 3 下载 / 4 我的。
    /// 旧下载（3）不再对应 Tab，映射为「我的」+ push 下载页，
    /// 其余按语义映射到新位置，不按数字直通（否则旧 1 搜索会落到短剧）。
    static func route(forLegacyIndex index: Int) -> MMRootLaunchRoute? {
        switch index {
        case 0: return MMRootLaunchRoute(tab: .home)
        case 1: return MMRootLaunchRoute(tab: .search)
        case 2: return MMRootLaunchRoute(tab: .favorites)
        case 3: return MMRootLaunchRoute(tab: .profile, profileRoute: .downloads)
        case 4: return MMRootLaunchRoute(tab: .profile)
        default: return nil
        }
    }

    /// 启动参数解析（截图/验收直达用，正常启动无参数返回 nil）。
    /// -MMTabLegacy 优先于 -MMTab：显式声明旧语义时不被新索引误读。
    static func launchRoute(arguments: [String]) -> MMRootLaunchRoute? {
        if let legacy = intArgument("-MMTabLegacy", in: arguments) {
            return route(forLegacyIndex: legacy)
        }
        if let index = intArgument("-MMTab", in: arguments) {
            return route(forIndex: index)
        }
        return nil
    }

    /// 是否带任一 Tab 直达参数（引导页抑制判断用）。
    static func hasTabArgument(arguments: [String]) -> Bool {
        arguments.contains("-MMTab") || arguments.contains("-MMTabLegacy")
    }

    private static func intArgument(_ name: String, in arguments: [String]) -> Int? {
        guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
        return Int(arguments[i + 1])
    }
}
