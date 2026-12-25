import Foundation

/// 订阅内置「配置｜中心 / 我的｜网盘」类 CSP 源的原生识别与状态口径。
///
/// 安卓版行为（静态分析）：识别订阅中的配置中心站点，原生面板管理
/// 五家网盘账号，保存后把 Cookie/Token 同步写入本机配置目录供
/// spider 读取（quark_cookie.txt 等），留空不覆盖已有账号。
/// iOS 对应：账号只存 AppStore 一份（扫码/手动添加共用），
/// 同步走既有 CspCloudCookieBridge，不另存明文副本。
enum ConfigCenterPolicy {

    /// 归一化源名：去 emoji/符号/分隔符/空白，只留文字数字，
    /// 使「🐮配置｜中心🐮」「配置中心」「我的 | 网盘」同口径。
    static func normalizedName(_ name: String) -> String {
        String(name.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }).lowercased()
    }

    /// 是否配置中心类源：仅 CSP JAR（截图与安卓均为 jar spider），
    /// 名称命中配置中心/我的网盘。普通影视源名含「网盘」二字
    /// （如「网盘影视」）不误判——必须整名归一后精确等于或
    /// 以其结尾且前缀仅为订阅品牌短词（≤4 字）。
    static func isConfigCenter(_ source: SourceConfig) -> Bool {
        guard source.kind == .cspJar else { return false }
        let name = normalizedName(source.name)
        for key in ["配置中心", "我的网盘", "网盘配置"] {
            if name == key { return true }
            if name.hasSuffix(key), name.count - key.count <= 4 { return true }
        }
        return false
    }

    static func detected(in sources: [SourceConfig]) -> [SourceConfig] {
        sources.filter { $0.enabled && isConfigCenter($0) }
    }

    /// 五家网盘配置状态：以凭据桥实际可注入的 secret 为准，
    /// 有账号但 secret 为空不算已配置。只回布尔，不回明文。
    static func providerStatus(accounts: [CloudAccount])
        -> [(kind: CloudProviderKind, configured: Bool)] {
        let secrets = CspCloudCookieBridge.extractSecrets(from: accounts)
        let mapping: [(CloudProviderKind, String)] = [
            (.quark, "quark"), (.uc, "uc"), (.baidu, "baidu"),
            (.aliyun, "aliyun"), (.pan115, "pan115")
        ]
        return mapping.map { kind, key in
            (kind, !(secrets[key] ?? "").isEmpty)
        }
    }
}
