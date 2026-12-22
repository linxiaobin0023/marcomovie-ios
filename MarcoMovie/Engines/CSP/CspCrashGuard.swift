import Foundation
import UIKit

/// CSP 崩溃哨兵隔离：JVM native 崩溃（SIGABRT/PAC）无法在进程内
/// 捕获。每次 JNI invoke 前落盘独立哨兵文件，正常返回后删除；
/// 下次启动发现残留只说明上次进程在 invoke 中消失——真崩溃、
/// 用户强杀、装新版被系统终止长得一模一样（2026-12-22 实测：
/// sim-preview 装新版 terminate 时花卷 createSpider 在途，旧逻辑
/// 直接永久黑名单，之后每次点播只剩「好」按钮，再没重试过）。
///
/// 因此残留只记一次观察（strike），连续两次无成功 invoke 的
/// 残留才临时隔离 30 分钟；任一次 invoke 成功清观察与隔离；
/// 隔离可由用户在弹窗一键解除重试。正常终止/退后台清哨兵，
/// 不把装新版与强杀误记为崩溃。
enum CspCrashGuard {
    static let quarantineDuration: TimeInterval = 30 * 60
    static let strikeWindow: TimeInterval = 24 * 60 * 60
    static let strikesToQuarantine = 2

    private static let legacyBlacklistKey = "cspCrashBlacklist"
    private static let blacklistVersionKey = "cspCrashBlacklistVersion"
    private static let strikesKey = "cspCrashStrikes"
    private static let quarantineKey = "cspCrashQuarantine"
    private static var observersInstalled = false
    private static let lock = NSLock()

    private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }
    private static var markerDir: URL {
        documentsURL.appendingPathComponent("csp-inflight", isDirectory: true)
    }
    private static var legacyMarkerURL: URL {
        documentsURL.appendingPathComponent("csp-inflight.json")
    }

    // MARK: - 启动检查

    static func checkOnLaunch(now: Date = Date(),
                              defaults: UserDefaults = .standard,
                              directory: URL? = nil) {
        installTerminationObservers()
        let dir = directory ?? markerDir
        let version = DexConversionPipeline.converterVersion
        if defaults.string(forKey: blacklistVersionKey) != version {
            defaults.removeObject(forKey: legacyBlacklistKey)
            defaults.removeObject(forKey: strikesKey)
            defaults.removeObject(forKey: quarantineKey)
            defaults.set(version, forKey: blacklistVersionKey)
            clearMarkers(in: dir)
            AppLogger.shared.log(
                "CSP", "崩溃隔离已按管线版本 \(version) 重置，隔离站恢复试跑")
            return
        }
        // 旧版永久黑名单无时间戳、无崩溃证据，迁移即清除：
        // 否则误隔离站永远恢复不了（本次花卷即此形态）。
        if defaults.stringArray(forKey: legacyBlacklistKey) != nil {
            defaults.removeObject(forKey: legacyBlacklistKey)
            AppLogger.shared.log(
                "CSP", "旧版永久崩溃黑名单已迁移清除，改观察+临时隔离")
        }
        let markers = readMarkers(in: dir)
        clearMarkers(in: dir)
        for marker in markers {
            recordResidual(api: marker.api, method: marker.method,
                           now: now, defaults: defaults)
        }
    }

    /// 一次残留哨兵的处理（可单测）：记观察，连续达阈值才隔离。
    static func recordResidual(api: String, method: String, now: Date,
                               defaults: UserDefaults) {
        lock.lock(); defer { lock.unlock() }
        var strikes = loadStrikes(defaults)
        let recent = (strikes[api] ?? [])
            .filter { now.timeIntervalSince1970 - $0 < strikeWindow }
        let updated = recent + [now.timeIntervalSince1970]
        strikes[api] = updated
        saveStrikes(strikes, defaults)
        if updated.count >= strikesToQuarantine {
            var quarantine = loadQuarantine(defaults)
            quarantine[api] = now.timeIntervalSince1970 + quarantineDuration
            saveQuarantine(quarantine, defaults)
            AppLogger.shared.log(
                "CSP", "崩溃哨兵: \(api) \(method) 连续 \(updated.count) 次"
                    + "进程异常消失，临时隔离 30 分钟（可手动解除重试）")
        } else {
            AppLogger.shared.log(
                "CSP", "崩溃哨兵: 上次进程在 \(api) \(method) 中消失"
                    + "（可能是强杀/装新版），记观察 \(updated.count)/"
                    + "\(strikesToQuarantine)，不隔离、允许重试")
        }
    }

    // MARK: - 隔离查询 / 解除 / 成功清账

    static func isQuarantined(api: String, now: Date = Date(),
                              defaults: UserDefaults = .standard) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var quarantine = loadQuarantine(defaults)
        guard let expiry = quarantine[api] else { return false }
        if now.timeIntervalSince1970 >= expiry {
            quarantine.removeValue(forKey: api)
            saveQuarantine(quarantine, defaults)
            return false
        }
        return true
    }

    /// 用户在弹窗点「解除隔离并重试」：只解隔离，观察保留——
    /// 若真崩溃，再次残留会重新隔离，不会被反复点穿。
    static func clearQuarantine(api: String,
                                defaults: UserDefaults = .standard) {
        lock.lock(); defer { lock.unlock() }
        var quarantine = loadQuarantine(defaults)
        quarantine.removeValue(forKey: api)
        saveQuarantine(quarantine, defaults)
        AppLogger.shared.log("CSP", "用户解除隔离重试: \(api)")
    }

    /// 任一次 invoke 成功：该站活着，观察与隔离全清。
    static func recordSuccess(api: String,
                              defaults: UserDefaults = .standard) {
        lock.lock(); defer { lock.unlock() }
        var strikes = loadStrikes(defaults)
        var quarantine = loadQuarantine(defaults)
        guard strikes[api] != nil || quarantine[api] != nil else { return }
        strikes.removeValue(forKey: api)
        quarantine.removeValue(forKey: api)
        saveStrikes(strikes, defaults)
        saveQuarantine(quarantine, defaults)
        AppLogger.shared.log("CSP", "崩溃观察已清（invoke 成功）: \(api)")
    }

    // MARK: - 哨兵文件（每次 invoke 独立文件，并发互不覆盖）

    @discardableResult
    static func begin(api: String, name: String, method: String,
                      directory: URL? = nil) -> URL {
        let dir = directory ?? markerDir
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).json")
        let obj: [String: Any] = ["api": api, "name": name, "method": method,
                                  "ts": Date().timeIntervalSince1970]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: url, options: .atomic)
        }
        return url
    }

    static func end(_ marker: URL) {
        try? FileManager.default.removeItem(at: marker)
    }

    /// 正常终止/退后台：清全部哨兵。装新版 terminate 与用户强杀
    /// 前系统会发 willTerminate；退后台后被系统回收也不算崩溃。
    static func clearAllMarkers(directory: URL? = nil) {
        clearMarkers(in: directory ?? markerDir)
    }

    private static func installTerminationObservers() {
        lock.lock(); defer { lock.unlock() }
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willTerminateNotification,
                           object: nil, queue: nil) { _ in
            clearAllMarkers()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                           object: nil, queue: nil) { _ in
            clearAllMarkers()
        }
    }

    private struct Marker { let api: String; let method: String }

    private static func readMarkers(in dir: URL) -> [Marker] {
        var urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        // 旧版单文件哨兵一并读入迁移。
        if dir == markerDir,
           FileManager.default.fileExists(atPath: legacyMarkerURL.path) {
            urls.append(legacyMarkerURL)
        }
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data)
                      as? [String: Any],
                  let api = obj["api"] as? String else { return nil }
            return Marker(api: api, method: obj["method"] as? String ?? "")
        }
    }

    private static func clearMarkers(in dir: URL) {
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        if dir == markerDir {
            try? FileManager.default.removeItem(at: legacyMarkerURL)
        }
    }

    // MARK: - 持久化（JSON，避免 UserDefaults 字典类型坑）

    private static func loadStrikes(_ defaults: UserDefaults) -> [String: [Double]] {
        guard let data = defaults.data(forKey: strikesKey),
              let decoded = try? JSONDecoder().decode(
                  [String: [Double]].self, from: data) else { return [:] }
        return decoded
    }

    private static func saveStrikes(_ strikes: [String: [Double]],
                                    _ defaults: UserDefaults) {
        if strikes.isEmpty {
            defaults.removeObject(forKey: strikesKey)
        } else if let data = try? JSONEncoder().encode(strikes) {
            defaults.set(data, forKey: strikesKey)
        }
    }

    private static func loadQuarantine(_ defaults: UserDefaults) -> [String: Double] {
        guard let data = defaults.data(forKey: quarantineKey),
              let decoded = try? JSONDecoder().decode(
                  [String: Double].self, from: data) else { return [:] }
        return decoded
    }

    private static func saveQuarantine(_ quarantine: [String: Double],
                                       _ defaults: UserDefaults) {
        if quarantine.isEmpty {
            defaults.removeObject(forKey: quarantineKey)
        } else if let data = try? JSONEncoder().encode(quarantine) {
            defaults.set(data, forKey: quarantineKey)
        }
    }
}
