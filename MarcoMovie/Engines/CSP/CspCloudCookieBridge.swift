import Foundation

/// 网盘 Cookie / Token 桥接：将 AppStore 已登录的网盘账号凭据同步至 CSP 沙盒，
/// 使王二小 / 摸鱼儿 / 牛虎 / 潇洒等网盘型 CSP 站可直接复用用户已绑定的夸克/百度/115/阿里云盘凭据。
///
/// 安全约束：
/// - 绝不在日志中输出明文 Cookie / Token，仅记录已同步的网盘类型名；
/// - 启动必扫：每次 sync（含冷启动、账号已删空）都扫描沙盒，
///   当前账号不存在的 provider 一律删除其桥接文件并向 JVM 发
///   置空——此前靠内存 syncedProviders 增量清理，删账号后重启
///   跟踪丢失，残留凭据文件永不清理。
enum CspCloudCookieBridge {

    private static let lock = NSLock()
    private static var syncedProviders = Set<String>()

    /// 从 AppStore 账号列表提取 CSP 沙盒可消费的 provider -> secret 映射（不落日志）。
    static func extractSecrets(from accounts: [CloudAccount]) -> [String: String] {
        var out: [String: String] = [:]
        for account in accounts {
            switch account.kind {
            case .quark:
                if let cookie = trimmedNonEmpty(account.secrets["cookie"]), out["quark"] == nil {
                    out["quark"] = cookie
                }
            case .uc:
                if let cookie = trimmedNonEmpty(account.secrets["cookie"]), out["uc"] == nil {
                    out["uc"] = cookie
                }
            case .pan115:
                if let cookie = trimmedNonEmpty(account.secrets["cookie"]), out["pan115"] == nil {
                    out["pan115"] = cookie
                }
            case .baidu:
                if let raw = trimmedNonEmpty(account.secrets["cookie"]), out["baidu"] == nil {
                    out["baidu"] = raw.contains("BDUSS=") ? raw : "BDUSS=\(raw)"
                }
            case .aliyun:
                let token = trimmedNonEmpty(account.secrets["refreshToken"])
                    ?? trimmedNonEmpty(account.secrets["token"])
                if let token, out["aliyun"] == nil {
                    out["aliyun"] = token
                }
            case .emby, .jellyfin, .alist:
                break
            }
        }
        return out
    }

    /// 全部桥接 provider（含历史 uc 文件名，防旧版残留）。
    static let allProviders = ["quark", "uc", "baidu", "pan115", "aliyun"]

    /// 构造全量同步负载：当前凭据 + 缺席 provider 一律置空。
    /// 永远非空——启动必扫靠它清残留，不能因无账号就跳过。
    static func buildDeltaPayload(accounts: [CloudAccount]) -> [String: String]? {
        let current = extractSecrets(from: accounts)
        lock.lock()
        var delta = current
        for provider in allProviders where current[provider] == nil {
            delta[provider] = ""
        }
        syncedProviders = Set(current.keys)
        lock.unlock()
        return delta
    }

    /// 构造全量负载 JSON（供 JVM 点火后首次同步）：缺席
    /// provider 置空，清 JVM 偏好里的删账号残留。
    static func initialPayloadJSON(accounts: [CloudAccount]) -> String? {
        guard let delta = buildDeltaPayload(accounts: accounts) else { return nil }
        return encodeJSON(delta)
    }

    /// 同步网盘凭据到 CSP 沙盒：
    /// 1. 立即写入标准文本文件（JVM 未启动时先落盘，启动后直接可读）；
    /// 2. 若 JVM 已点火，经 CspWorker 异步调 SpiderHost.syncCloudCookies 同步更新内存中的 FileSharedPreferences。
    static func sync(accounts: [CloudAccount],
                     workDir: URL? = nil,
                     runtime: JvmRuntime? = nil) {
        guard let delta = buildDeltaPayload(accounts: accounts) else { return }
        let baseDir = workDir ?? defaultCspWorkDir()
        if let baseDir {
            writeSandboxFiles(delta: delta, workDir: baseDir)
        }
        guard let json = encodeJSON(delta) else { return }
        let activeProviders = delta.filter { !$0.value.isEmpty }.keys.sorted()
        AppLogger.shared.log("CSP", "网盘凭据同步 providers=\(activeProviders.joined(separator: ","))")

        if let runtime {
            if runtime.isStarted {
                CspWorker.enqueue { runtime.syncCloudCookies(json) }
            }
            return
        }
        // 仅当 CspEngine 已经创建并运行才推送给内存 JVM，绝不在冷启时为同步凭据而构造 CspEngine。
        if let csp = EngineRegistry.shared.existingEngine(for: .cspJar) as? CspEngine {
            csp.syncCloudCookiesIfStarted(json)
        }
    }

    static func writeSandboxFiles(delta: [String: String], workDir: URL) {
        let fm = FileManager.default
        let targetDirs = [
            workDir.appendingPathComponent("external/TV", isDirectory: true),
            workDir.appendingPathComponent("external", isDirectory: true),
            workDir.appendingPathComponent("external/AiWex", isDirectory: true),
            workDir.appendingPathComponent("files/TV", isDirectory: true),
            workDir.appendingPathComponent("files", isDirectory: true)
        ]
        for (provider, value) in delta {
            let names = fileNames(for: provider)
            guard !names.isEmpty else { continue }
            for dir in targetDirs {
                if !value.isEmpty {
                    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                for name in names {
                    let fileURL = dir.appendingPathComponent(name)
                    if value.isEmpty {
                        if fm.fileExists(atPath: fileURL.path) {
                            try? fm.removeItem(at: fileURL)
                        }
                    } else {
                        let newData = Data(value.utf8)
                        // 内容未变时跳过原子写盘，消除重复启动/同步的无效 fsync；
                        // 明文凭据文件限本机用户可读（0600）。
                        if let existing = try? Data(contentsOf: fileURL), existing == newData {
                            try? fm.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: fileURL.path)
                            continue
                        }
                        try? newData.write(to: fileURL, options: .atomic)
                        try? fm.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: fileURL.path)
                    }
                }
            }
        }
    }

    static func resetTrackingForTests() {
        lock.lock()
        syncedProviders.removeAll()
        lock.unlock()
    }

    private static func fileNames(for provider: String) -> [String] {
        switch provider {
        case "quark": return ["quark_cookie.txt", "quark.txt"]
        case "uc": return ["uc_cookie.txt", "uc.txt"]
        case "baidu": return ["baidu.txt", "baidu_cookie.txt"]
        case "pan115": return ["115_cookie.txt", "115.txt"]
        case "aliyun": return ["aliyun.txt", "token.txt", "ali_token.txt"]
        default: return []
        }
    }

    private static func defaultCspWorkDir() -> URL? {
        try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("csp", isDirectory: true)
    }

    private static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
            return nil
        }
        return t
    }

    private static func encodeJSON(_ dict: [String: String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
