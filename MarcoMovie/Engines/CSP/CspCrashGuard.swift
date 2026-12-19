import Foundation

/// CSP 崩溃哨兵隔离：JVM native 崩溃（SIGABRT/PAC，如花卷站
/// CompilationPolicy 路径）无法在进程内捕获，子进程隔离在 iOS
/// 不可行。退而求其次：每次 JNI invoke 前落盘哨兵文件（api+方法），
/// 正常返回后删除；下次启动发现哨兵残留 = 上次进程死在该站
/// invoke 中，将该 api 记入黑名单后续直接跳过，不再拖死 App。
/// 误伤面：用户在 invoke 中强杀 App 也会记黑名单（该站被跳过，
/// 其余源不受影响；重装/清数据可恢复）。
enum CspCrashGuard {
    private static let blacklistKey = "cspCrashBlacklist"
    private static let blacklistVersionKey = "cspCrashBlacklistVersion"
    private static var markerURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("csp-inflight.json")
    }

    /// 启动时调用一次：残留哨兵 → 黑名单。
    /// 黑名单按转换管线版本失效：崩溃根治（大栈执行器+StackGuard，
    /// converterVersion v5）后旧黑名单必须清掉，否则 AiNew 类站
    /// 永远被隔离、修复永不生效。清后若仍崩，哨兵会重新记入。
    static func checkOnLaunch() {
        let version = DexConversionPipeline.converterVersion
        if UserDefaults.standard.string(forKey: blacklistVersionKey) != version {
            UserDefaults.standard.removeObject(forKey: blacklistKey)
            UserDefaults.standard.set(version, forKey: blacklistVersionKey)
            try? FileManager.default.removeItem(at: markerURL)
            AppLogger.shared.log(
                "CSP", "崩溃黑名单已按管线版本 \(version) 重置，隔离站恢复试跑")
            return
        }
        guard let data = try? Data(contentsOf: markerURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let api = obj["api"] as? String else { return }
        var list = UserDefaults.standard.stringArray(forKey: blacklistKey) ?? []
        if !list.contains(api) {
            list.append(api)
            UserDefaults.standard.set(list, forKey: blacklistKey)
        }
        try? FileManager.default.removeItem(at: markerURL)
        AppLogger.shared.log(
            "CSP", "崩溃哨兵: 上次进程死于 \(api) \(obj["method"] as? String ?? "")，"
                + "该站已隔离跳过（黑名单 \(list.count) 个）")
    }

    static func isBlacklisted(api: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: blacklistKey) ?? []).contains(api)
    }

    static func begin(api: String, name: String, method: String) {
        let obj: [String: Any] = ["api": api, "name": name, "method": method,
                                  "ts": Date().timeIntervalSince1970]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: markerURL, options: .atomic)
        }
    }

    static func end() {
        try? FileManager.default.removeItem(at: markerURL)
    }
}
