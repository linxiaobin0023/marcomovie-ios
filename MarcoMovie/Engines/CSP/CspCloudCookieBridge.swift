import Foundation

/// 网盘 Cookie / Token 桥接：将 AppStore 已登录的网盘账号凭据同步至 CSP 沙盒，
/// 使王二小 / 摸鱼儿 / 牛虎 / 潇洒等网盘型 CSP 站可直接复用用户已绑定的夸克/百度/115/阿里云盘凭据。
///
/// 安全约束：
/// - 绝不在日志中输出明文 Cookie / Token，仅记录已同步的网盘类型名；
/// - 仅在曾经由宿主同步过某 provider 且之后被删除时才清理对应文件/偏好键，避免误抹除插件内自助登录态。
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

    /// 构造本次增量同步负载（含当前非空凭据 + 之前同步过但现已删除的 provider 置空）。
    /// 无变更且无非空凭据时返回 nil。
    static func buildDeltaPayload(accounts: [CloudAccount]) -> [String: String]? {
        let current = extractSecrets(from: accounts)
        lock.lock()
        var delta = current
        for prev in syncedProviders where current[prev] == nil {
            delta[prev] = ""
        }
        syncedProviders = Set(current.keys)
        lock.unlock()
        return delta.isEmpty ? nil : delta
    }

    /// 构造全量非空负载 JSON（供 JVM 点火后首次同步）。
    static func initialPayloadJSON(accounts: [CloudAccount]) -> String? {
        let current = extractSecrets(from: accounts)
        guard !current.isEmpty else { return nil }
        lock.lock()
        syncedProviders.formUnion(current.keys)
        lock.unlock()
        return encodeJSON(current)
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
        if let csp = EngineRegistry.shared.engine(for: .cspJar) as? CspEngine {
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
                        // 内容未变时跳过原子写盘，消除重复启动/同步的 25+ 次无效 fsync。
                        if let existing = try? Data(contentsOf: fileURL), existing == newData {
                            continue
                        }
                        try? newData.write(to: fileURL, options: .atomic)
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
