import Foundation

/// 播放缺网盘 Cookie 判定（纯逻辑，单测覆盖关键词矩阵）。
///
/// 触发三重门（缺一不可，防误弹打扰）：
/// 1. provider 可推断：msg 关键词 > urlHint 域名 > 线路名/flag > proxy `do=`；
/// 2. 无该网盘账号，或 msg 明确含登录/Cookie 失效语义；
/// 3. 播放确实失败（调用方只在解析/加载失败路径询问）。
/// 会员过期 / 分享失效 / 风控文案不弹窗，只展示原 msg。
/// 预解析失败永不询问本判定（调用方静默）；用户点「暂不」后
/// provider+源冷却 7 天，同会话同 provider 只弹一次，扫码成功清冷却。
enum CloudLoginDetector {

    /// msg 语义分类。
    enum Signal: Equatable {
        /// 明确缺登录/Cookie（请先登录、未获取到 cookie、扫码登录…）。
        case loginRequired
        /// 有凭据但失效（cookie 已过期、登录失效、重新登录…）。
        case credentialExpired
        /// 明确不是登录问题（会员、分享失效、风控、频繁…），不弹窗。
        case notLoginIssue
        /// 无明确语义。
        case unknown
    }

    /// 一次弹窗请求（UI 层附带重试上下文后呈现）。
    struct Prompt: Identifiable, Equatable {
        var id: String { "\(provider.rawValue)|\(sourceId)" }
        let provider: CloudProviderKind
        /// 源站原始文案（可能为空，UI 用默认文案）。
        let message: String
        let sourceId: String
        /// true = 已有账号但凭据失效，重扫更新现有账号不新增。
        let isExpired: Bool
    }

    // MARK: - provider 推断

    /// 网盘 provider 关键词（msg/线路名/flag 通用；顺序即优先级，
    /// UC 须在夸克前判：部分站线路名同时带「夸克/UC」时 msg 优先，
    /// 本函数只看单个文本，调用方按信号强度分层调用）。
    private static let providerKeywords: [(CloudProviderKind, [String])] = [
        (.uc, ["uc网盘", "uc 网盘", "ucpan", "drive.uc", "fast.uc", "uc_cookie", "uc cookie"]),
        (.quark, ["夸克", "quark", "pan.quark"]),
        (.baidu, ["百度网盘", "百度云", "baidu", "pan.baidu", "bduss"]),
        (.pan115, ["115网盘", "115 网盘", "115pan", "pan115", "115_cookie"]),
        (.aliyun, ["阿里云盘", "阿里云", "aliyun", "alipan", "refresh_token"]),
    ]

    /// 从单个文本推断 provider（msg 优先调用，线路名兜底）。
    /// 裸「uc」/「115」太易误伤（线路名「UC高清」「115线路」），
    /// 只认带网盘语境的组合词；线路名场景由 inferFromLineName 放宽。
    static func inferProvider(fromText text: String?) -> CloudProviderKind? {
        guard let text, !text.isEmpty else { return nil }
        let lower = text.lowercased()
        for (provider, keywords) in providerKeywords {
            if keywords.contains(where: { lower.contains($0) }) {
                return provider
            }
        }
        return nil
    }

    /// 线路名/flag 推断：网盘站线路名常直接叫「夸克」「UC」「百度」，
    /// 此场景放宽裸词，但仍要求整名以网盘词为主（避免「UC浏览器线路」类误伤
    /// 概率低，接受；三重门还有无账号+播放失败两道）。
    static func inferFromLineName(_ name: String?) -> CloudProviderKind? {
        guard let name, !name.isEmpty else { return nil }
        if let provider = inferProvider(fromText: name) { return provider }
        let lower = name.lowercased()
        if lower.contains("uc") { return .uc }
        if lower.contains("115") { return .pan115 }
        if lower.contains("阿里") { return .aliyun }
        if lower.contains("百度") { return .baidu }
        return nil
    }

    /// urlHint 域名推断（分享链接域名最可靠）。
    static func inferFromURLHint(_ hint: String?) -> CloudProviderKind? {
        guard let hint, !hint.isEmpty else { return nil }
        let lower = hint.lowercased()
        if lower.contains("drive.uc.cn") || lower.contains("fast.uc.cn")
            || lower.contains("pc-api.uc.cn") { return .uc }
        if lower.contains("pan.quark.cn") || lower.contains("drive-pc.quark.cn") { return .quark }
        if lower.contains("pan.baidu.com") || lower.contains("yun.baidu.com") { return .baidu }
        if lower.contains("115.com") || lower.contains("115cdn") { return .pan115 }
        if lower.contains("aliyundrive.com") || lower.contains("alipan.com") { return .aliyun }
        return nil
    }

    /// proxy 直链 `do=` 参数推断（CSP 本地代理 http://127.0.0.1:9978/proxy?do=quark&id=…）。
    static func inferFromProxyURL(_ url: String?) -> CloudProviderKind? {
        guard let url, let components = URLComponents(string: url),
              let doValue = components.queryItems?.first(where: { $0.name == "do" })?.value
        else { return nil }
        switch doValue.lowercased() {
        case "quark": return .quark
        case "uc": return .uc
        case "baidu": return .baidu
        case "115", "pan115": return .pan115
        case "aliyun", "ali", "alipan": return .aliyun
        default: return nil
        }
    }

    /// 分层推断：msg > urlHint 域名 > 线路名/flag > proxy do=。
    static func inferProvider(message: String?,
                              urlHint: String?,
                              lineName: String?,
                              flag: String?,
                              proxyURL: String?) -> CloudProviderKind? {
        inferProvider(fromText: message)
            ?? inferFromURLHint(urlHint)
            ?? inferFromLineName(lineName)
            ?? inferFromLineName(flag)
            ?? inferFromProxyURL(proxyURL)
    }

    // MARK: - msg 语义分类

    private static let notLoginKeywords = [
        "会员", "vip", "分享已失效", "分享失效", "链接已失效", "链接失效",
        "文件不存在", "已被删除", "已删除", "风控", "频繁", "操作太快",
        "提取码错误", "提取码不正确", "密码错误", "空间不足", "转存失败",
        "限速", "非会员",
    ]

    private static let expiredKeywords = [
        "cookie已过期", "cookie 已过期", "cookie失效", "cookie 失效",
        "登录已失效", "登录失效", "登陆失效", "重新登录", "重新登陆",
        "凭据失效", "token已过期", "token 已过期", "token失效",
        "bduss失效", "登录状态已过期", "会话已过期",
    ]

    private static let loginRequiredKeywords = [
        "请先登录", "请登录", "未登录", "需要登录", "扫码登录", "扫码登陆",
        "未获取到cookie", "未获取到 cookie", "没有cookie", "没有 cookie",
        "缺少cookie", "缺少 cookie", "cookie为空", "cookie 为空",
        "请填写cookie", "请填写 cookie", "请配置cookie", "请配置 cookie",
        "cookie未配置", "未配置cookie", "请先扫码", "登录后", "登陆后",
        "还没有配置", "没有配置", "未配置", "配置中心登录", "(auth)",
        "登录失败", "登陆失败",
        "no cookie", "cookie is empty", "login required", "please login",
    ]

    static func classify(message: String?) -> Signal {
        guard let message, !message.isEmpty else { return .unknown }
        let lower = message.lowercased()
        // 失效语义最具体，先判；「重新登录」同时含登录词，不能被 loginRequired 抢。
        if expiredKeywords.contains(where: { lower.contains($0) }) {
            return .credentialExpired
        }
        if loginRequiredKeywords.contains(where: { lower.contains($0) }) {
            return .loginRequired
        }
        if notLoginKeywords.contains(where: { lower.contains($0) }) {
            return .notLoginIssue
        }
        return .unknown
    }

    // MARK: - 三重门判定

    /// 播放失败时是否应弹窗扫码。返回 nil = 不弹（走原错误展示）。
    /// - accounts: 当前网盘账号（判无账号/已有账号）。
    /// - respectCooldown: 预解析等静默路径传 true 也不会被调用；
    ///   引擎错误卡的「扫码登录」按钮是用户主动点，不走本判定。
    static func prompt(error: Error,
                       lineName: String?,
                       episode: PlayEpisode?,
                       proxyURL: String? = nil,
                       sourceId: String,
                       accounts: [CloudAccount],
                       now: Date = Date(),
                       defaults: UserDefaults = .standard,
                       respectCooldown: Bool = true) -> Prompt? {
        let message: String
        let structuredProvider: CloudProviderKind?
        if case EngineError.cloudLoginRequired(let provider, let msg) = error {
            structuredProvider = provider
            message = msg
        } else {
            structuredProvider = nil
            // emptyResult 把 msg 包成「结果为空：<msg>」，弹窗只展示原 msg。
            var text = error.localizedDescription
            for prefix in ["结果为空：", "结果为空:"] where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
            }
            message = text
        }
        let signal = classify(message: message)
        if signal == .notLoginIssue { return nil }
        guard let provider = structuredProvider ?? inferProvider(
            message: message,
            urlHint: episode?.urlHint,
            lineName: lineName,
            flag: episode?.flag,
            proxyURL: proxyURL) else { return nil }
        let hasAccount = accounts.contains { $0.kind == provider }
        // 第二道门：无账号（任何失败形态）或 msg 明确失效/需登录。
        // 有账号且 msg 无登录语义 → 不是缺 cookie，不弹。
        let isExpired = hasAccount && signal == .credentialExpired
        guard !hasAccount || signal == .credentialExpired || signal == .loginRequired
        else { return nil }
        if respectCooldown {
            if isCoolingDown(provider: provider, sourceId: sourceId, now: now, defaults: defaults) {
                return nil
            }
            if sessionShown.contains(provider) { return nil }
        }
        return Prompt(provider: provider,
                      message: message,
                      sourceId: sourceId,
                      isExpired: isExpired)
    }

    /// 引擎加载失败（无 msg）时错误卡是否挂扫码按钮：
    /// provider 可推断且无账号才挂；有账号时加载失败多为源站/网络，不挂。
    static func engineErrorProvider(lineName: String?,
                                    episode: PlayEpisode?,
                                    proxyURL: String?,
                                    accounts: [CloudAccount]) -> CloudProviderKind? {
        guard let provider = inferProvider(message: nil,
                                           urlHint: episode?.urlHint,
                                           lineName: lineName,
                                           flag: episode?.flag,
                                           proxyURL: proxyURL),
              !accounts.contains(where: { $0.kind == provider })
        else { return nil }
        return provider
    }

    // MARK: - 冷却（暂不 7 天 / 同会话只弹一次 / 成功清冷却）

    static let cooldownInterval: TimeInterval = 7 * 24 * 3600
    private static let cooldownKeyPrefix = "mm.cloudLoginCooldown."
    /// 同会话已弹过的 provider（进程内，重启清零）。
    private static var sessionShown = Set<CloudProviderKind>()
    private static let sessionLock = NSLock()

    static func markShown(_ prompt: Prompt) {
        sessionLock.lock()
        sessionShown.insert(prompt.provider)
        sessionLock.unlock()
    }

    /// 用户点「暂不」/取消扫码：provider+源冷却 7 天。
    static func recordDeclined(_ prompt: Prompt,
                               now: Date = Date(),
                               defaults: UserDefaults = .standard) {
        defaults.set(now.timeIntervalSince1970,
                     forKey: cooldownKeyPrefix + prompt.id)
        markShown(prompt)
    }

    /// 扫码成功：清该 provider 全部源冷却 + 会话标记。
    static func recordSuccess(provider: CloudProviderKind,
                              defaults: UserDefaults = .standard) {
        let prefix = cooldownKeyPrefix + provider.rawValue + "|"
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
        sessionLock.lock()
        sessionShown.remove(provider)
        sessionLock.unlock()
    }

    static func isCoolingDown(provider: CloudProviderKind,
                              sourceId: String,
                              now: Date = Date(),
                              defaults: UserDefaults = .standard) -> Bool {
        let key = cooldownKeyPrefix + "\(provider.rawValue)|\(sourceId)"
        let declinedAt = defaults.double(forKey: key)
        guard declinedAt > 0 else { return false }
        return now.timeIntervalSince1970 - declinedAt < cooldownInterval
    }

    static func resetSessionForTests() {
        sessionLock.lock()
        sessionShown.removeAll()
        sessionLock.unlock()
    }
}
