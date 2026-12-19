import Foundation

/// JvmRuntime 真实现：经 JvmBridge C 桥调内嵌 OpenJDK Zero。
/// MM_CSP_JVM 未开启（Vendor/OpenJDK 未就位，CI 降级剥离）时退化为
/// Unavailable 行为，保证骨架可独立编译。全部调用走 CspWorker 当前代
/// 大栈串行执行器（插件非线程安全；GCD 小栈会让 Zero 深递归溢出崩溃，
/// 见 CspBigStackExecutor 注释）。
///
/// SpiderHost 契约（host/src/com/marcomovie/host/SpiderHost.java，全部
/// 静态方法 (String, String) -> String）：
///   configure(workDir, androidId)
///   ping("", "")
///   convertDex(spiderJarPath, {"output":…, "dexEntries":[…]})
///   createSpider(convertedJarPath, {"className":…, "ext":…})
///   invokeSpider(handle, {"method":…, "args":[…]})   // args 是数组，不是字符串
///   destroySpider(handle, "")
///   missingClassReport("", "")  // 返回 JSON 数组字符串
///
/// 资源布局（scripts/csp-xcode-postbuild.sh 安装，java.home = App 根）：
///   <App>.app/lib/modules + release  ← Vendor/OpenJDK/java_bundle-<平台>
///   <App>.app/host.jar               ← build/host.jar
/// HotSpot boot path 按可执行文件相对路径探测 lib/modules，
/// java.home 子目录布局会 Failed setting boot class path（模拟器实测）。
final class NativeJvmRuntime: JvmRuntime {
    // JVM 进程内只能点火一次：锁与配置状态进程级（Codex 269c299），
    // 即使未来增加运行时包装实例也不能重复 JNI_CreateJavaVM/configure。
    private static let startLock = NSLock()
    private static var configured = false
    private static var cachedProxyPort: Int?
    private var workDir: URL?

    var isStarted: Bool {
        #if MM_CSP_JVM
        return mm_jvm_is_started()
        #else
        return false
        #endif
    }

    func start(javaHome: URL, hostJar: URL, workDir: URL) throws {
        // 点火与 configure 同样落大栈执行器：JVM 初始化/类加载
        // 递归深度不亚于插件 invoke，调用方线程栈不可控。
        try CspWorker.executeSync {
            try self.startOnExecutor(javaHome: javaHome, hostJar: hostJar, workDir: workDir)
        }
    }

    private func startOnExecutor(javaHome: URL, hostJar: URL, workDir: URL) throws {
        #if MM_CSP_JVM
        Self.startLock.lock()
        defer { Self.startLock.unlock() }
        if isStarted && Self.configured { return }
        try FileManager.default.createDirectory(
            at: workDir.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        if !isStarted {
            var err = [CChar](repeating: 0, count: 2048)
            let ok = mm_jvm_start(javaHome.path, hostJar.path, workDir.path, &err, Int32(err.count))
            guard ok else {
                throw EngineError.parse("JVM 点火失败：\(String(cString: err))")
            }
            AppLogger.shared.log("CSP", "JVM 点火成功 java.home=\(javaHome.path)")
        }
        self.workDir = workDir
        if !Self.configured {
            // configure 必须在点火后、任何 Spider 调用前执行一次：
            // 设置沙盒 workDir（Prefers/Path/Environment 落盘根）、androidId 指纹并启动本地代理。
            _ = try rawCallHost("configure", workDir.path, Self.androidId())
            if let portText = try? rawCallHost("proxyPort", "", ""),
               let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
               (1...65535).contains(port) {
                Self.cachedProxyPort = port
                AppLogger.shared.log("CSP", "本地代理就绪 127.0.0.1:\(port)")
            }
            if let nativePort = NativeMediaProxyServer.shared.ensureStarted() {
                _ = try? rawCallHost("configureNativeProxy", String(nativePort), NativeMediaProxyServer.shared.controlSecret)
                AppLogger.shared.log("CSP", "原生流媒体代理就绪 127.0.0.1:\(nativePort)")
            }
            if let cookieJSON = CspCloudCookieBridge.initialPayloadJSON(
                accounts: AppStore.shared.cloudAccounts) {
                _ = try? rawCallHost("syncCloudCookies", cookieJSON, "")
            }
            Self.configured = true
        }
        #else
        throw EngineError.notImplemented(
            kind: .cspJar,
            integrationPath: "OpenJDK Vendor 未就位（MM_CSP_JVM 未开启），见 Engines/CSP/DESIGN.md")
        #endif
    }

    /// 确保 JVM 已点火并 configure：从 bundle 取 java.home 与 host.jar，
    /// workDir 为沙盒 Application Support/csp。
    func ensureStarted() throws {
        if isStarted && Self.configured { return }
        guard let resource = Bundle.main.resourceURL else {
            throw EngineError.parse("bundle resourceURL 为空")
        }
        let javaHome = resource
        let hostJar = resource.appendingPathComponent("host.jar")
        #if MM_CSP_JVM
        guard FileManager.default.fileExists(
            atPath: javaHome.appendingPathComponent("lib/modules").path) else {
            throw EngineError.parse(
                "bundle 内缺 lib/modules（csp-xcode-postbuild 未安装 java_bundle？）")
        }
        guard FileManager.default.fileExists(atPath: hostJar.path) else {
            throw EngineError.parse("bundle 内缺 host.jar（先跑 scripts/build-host-jar.sh）")
        }
        #endif
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let workDir = support.appendingPathComponent("csp", isDirectory: true)
        try start(javaHome: javaHome, hostJar: hostJar, workDir: workDir)
    }

    /// JVM 点火冒烟（SpiderHost.ping），返回 "ok"。
    func ping() throws -> String {
        try callHost("ping", "", "")
    }

    // MARK: - SpiderHost 调用

    /// 不经 ensureStarted 的原始调用（configure 阶段用，避免递归）。
    /// 调用方须保证 JVM 已点火；内部走大栈串行执行器。
    private func rawCallHost(_ method: String, _ arg1: String, _ arg2: String) throws -> String {
        #if MM_CSP_JVM
        return try CspWorker.executeSync {
            var err = [CChar](repeating: 0, count: 8192)
            guard let raw = mm_jvm_call_host(method, arg1, arg2, &err, Int32(err.count)) else {
                throw EngineError.parse("CSP 调用 \(method) 失败：\(String(cString: err))")
            }
            defer { free(raw) }
            return String(cString: raw)
        }
        #else
        throw EngineError.notImplemented(kind: .cspJar, integrationPath: "MM_CSP_JVM 未开启")
        #endif
    }

    private func callHost(_ method: String, _ arg1: String, _ arg2: String) throws -> String {
        try ensureStarted()
        return try rawCallHost(method, arg1, arg2)
    }

    func convertDex(jarFile: URL, dexEntries: [String], outputJar: URL) throws {
        _ = try convertDexReturningStats(
            jarFile: jarFile, dexEntries: dexEntries, outputJar: outputJar)
    }

    /// 同 convertDex，额外返回 SpiderHost 的 JSON 统计字符串（自测/日志用）。
    func convertDexReturningStats(
        jarFile: URL, dexEntries: [String], outputJar: URL) throws -> String {
        // 契约：convertDex(spiderJarPath, {"output":…, "dexEntries":[…]})
        let payload = Self.convertDexPayload(output: outputJar.path, dexEntries: dexEntries)
        return try callHost("convertDex", jarFile.path, payload)
    }

    func createSpider(convertedJar: URL, className: String, ext: String?) throws -> String {
        // 契约：createSpider(convertedJarPath, {"className":…, "ext":…})
        let payload = Self.createSpiderPayload(className: className, ext: ext)
        return try callHost("createSpider", convertedJar.path, payload)
    }

    func invokeSpider(handle: String, method: String, argsJSON: String) throws -> String {
        // 契约：invokeSpider(handle, {"method":…, "args":[…]})
        // argsJSON 是 CspEngine 编码的参数数组字符串，须解包成数组再嵌入，
        // 不能把字符串本身塞进 args（host 侧 optJSONArray 会取不到）。
        let payload = Self.invokeSpiderPayload(method: method, argsJSON: argsJSON)
        return try callHost("invokeSpider", handle, payload)
    }

    func destroySpider(handle: String) {
        _ = try? callHost("destroySpider", handle, "")
    }

    func missingClassReport() -> [String] {
        guard let text = try? callHost("missingClassReport", "", "") else { return [] }
        return Self.parseMissingClassReport(text)
    }

    func proxyPort() -> Int? {
        if let port = Self.cachedProxyPort { return port }
        guard isStarted, let text = try? rawCallHost("proxyPort", "", ""),
              let port = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else {
            return nil
        }
        Self.cachedProxyPort = port
        return port
    }

    func syncCloudCookies(_ payloadJSON: String) {
        guard isStarted, !payloadJSON.isEmpty else { return }
        _ = try? rawCallHost("syncCloudCookies", payloadJSON, "")
    }

    // MARK: - payload 构造（纯函数，单测覆盖契约形状）

    static func convertDexPayload(output: String, dexEntries: [String]) -> String {
        jsonString(["output": output, "dexEntries": dexEntries])
    }

    static func createSpiderPayload(className: String, ext: String?) -> String {
        jsonString(["className": className, "ext": ext ?? ""])
    }

    static func invokeSpiderPayload(method: String, argsJSON: String) -> String {
        // 零二次序列化快速路径：argsJSON 已经是合法 JSON 数组字符串时直接嵌入，避免 decode + re-encode。
        let trimmed = argsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"),
           let data = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) is [Any],
           let methodData = try? JSONSerialization.data(withJSONObject: [method]),
           let methodArrayStr = String(data: methodData, encoding: .utf8),
           methodArrayStr.count >= 2 {
            let escapedMethod = methodArrayStr.dropFirst().dropLast()
            return "{\"method\":\(escapedMethod),\"args\":\(trimmed)}"
        }
        return jsonString(["method": method, "args": []])
    }

    /// missingClassReport 返回 JSON 数组字符串
    /// [{"kind":"class","name":"android.…","count":3}, …]，压成可读行。
    static func parseMissingClassReport(_ text: String) -> [String] {
        if let data = text.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           let array = parsed as? [[String: Any]] {
            return array.map { item in
                let kind = item["kind"] as? String ?? "class"
                let name = item["name"] as? String ?? "?"
                let count = (item["count"] as? NSNumber)?.intValue ?? 0
                return "\(kind) \(name) x\(count)"
            }
        }
        return text.split(separator: "\n").map(String.init)
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// 稳定 androidId 指纹（16 位 hex，Settings.Secure.ANDROID_ID 形态）：
    /// 首次生成后存 UserDefaults，插件以此做设备绑定时不漂移。
    private static func androidId() -> String {
        let key = "mm.csp.androidId"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            .lowercased().prefix(16)
        UserDefaults.standard.set(String(generated), forKey: key)
        return String(generated)
    }
}
