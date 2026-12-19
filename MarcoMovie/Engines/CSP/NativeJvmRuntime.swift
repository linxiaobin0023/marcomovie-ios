import Foundation

/// JvmRuntime 真实现：经 JvmBridge C 桥调内嵌 OpenJDK Zero。
/// MM_CSP_JVM 未开启（Vendor/OpenJDK 未就位，CI 降级剥离）时退化为
/// Unavailable 行为，保证骨架可独立编译。全部调用走串行队列（插件非线程安全）。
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
/// HotSpot 自身探测 lib/lib/modules，Java 类库按 java.home 读取 lib/modules。
final class NativeJvmRuntime: JvmRuntime {
    static let shared = NativeJvmRuntime()
    private init() {}

    // JVM 进程内只能点火一次。锁和配置状态必须是进程级，即使未来增加
    // 运行时包装实例，也不能再次调用 JNI_CreateJavaVM 或重复 configure。
    // CspWorker 串行执行 JNI，isStarted 仅供自测和状态读取。
    private static let startLock = NSLock()
    private static var configured = false

    var isStarted: Bool {
        Self.startLock.withLock { Self.configured }
    }

    func start(javaHome: URL, hostJar: URL, workDir: URL) throws {
        #if MM_CSP_JVM
        Self.startLock.lock()
        defer { Self.startLock.unlock() }
        if Self.configured { return }
        try FileManager.default.createDirectory(
            at: workDir.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        if !mm_jvm_is_started() {
            var err = [CChar](repeating: 0, count: 2048)
            let ok = mm_jvm_start(javaHome.path, hostJar.path, workDir.path, &err, Int32(err.count))
            guard ok else {
                throw EngineError.parse("JVM 点火失败：\(String(cString: err))")
            }
            AppLogger.shared.log("CSP", "JVM 点火成功 java.home=\(javaHome.path)")
        }
        _ = try rawCallHost("configure", workDir.path, Self.androidId())
        Self.configured = true
        #else
        throw EngineError.notImplemented(
            kind: .cspJar,
            integrationPath: "OpenJDK Vendor 未就位（MM_CSP_JVM 未开启），见 Engines/CSP/DESIGN.md")
        #endif
    }

    /// 确保 JVM 已点火并 configure：从 bundle 取 java.home 与 host.jar，
    /// workDir 为沙盒 Application Support/csp。
    func ensureStarted() throws {
        if isStarted { return }
        guard let resource = Bundle.main.resourceURL else {
            throw EngineError.parse("bundle resourceURL 为空")
        }
        let javaHome = resource
        let hostJar = resource.appendingPathComponent("host.jar")
        #if MM_CSP_JVM
        for path in ["lib/lib/modules", "lib/modules", "host.jar", "conf/security/java.security",
                     "lib/csp-modules/java/util/logging/Logger.class", "lib/csp-modules/sun/misc/Unsafe.class"] {
            guard FileManager.default.fileExists(atPath: javaHome.appendingPathComponent(path).path) else {
                throw EngineError.parse("CSP 运行时缺少 \(path)，请检查构建资源")
            }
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
    /// 调用方须保证 JVM 已点火，并由 CspWorker 串行执行。
    private func rawCallHost(_ method: String, _ arg1: String, _ arg2: String) throws -> String {
        #if MM_CSP_JVM
        var err = [CChar](repeating: 0, count: 8192)
        guard let raw = mm_jvm_call_host(method, arg1, arg2, &err, Int32(err.count)) else {
            throw EngineError.parse("CSP 调用 \(method) 失败：\(String(cString: err))")
        }
        defer { free(raw) }
        return String(cString: raw)
        #else
        throw EngineError.notImplemented(kind: .cspJar, integrationPath: "MM_CSP_JVM 未开启")
        #endif
    }

    private func callHost(_ method: String, _ arg1: String, _ arg2: String) throws -> String {
        try ensureStarted()
        return try rawCallHost(method, arg1, arg2)
    }

    func convertDex(jarFile: URL, dexEntries: [String], outputJar: URL) throws -> String {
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
        do {
            _ = try callHost("destroySpider", handle, "")
        } catch {
            AppLogger.shared.log("CSP", "释放实例失败：\(error.localizedDescription)")
        }
    }

    func missingClassReport() -> [String] {
        guard isStarted else { return [] }
        do {
            return Self.parseMissingClassReport(try rawCallHost("missingClassReport", "", ""))
        } catch {
            return ["缺失统计读取失败：\(error.localizedDescription)"]
        }
    }

    func missingClassReportWithTimeout() async -> [String] {
        do {
            return try await CspWorker.run(timeout: 3, stage: "缺失统计") {
                self.missingClassReport()
            }
        } catch {
            return [error.localizedDescription]
        }
    }

    // MARK: - payload 构造（纯函数，单测覆盖契约形状）

    static func convertDexPayload(output: String, dexEntries: [String]) -> String {
        jsonString(["output": output, "dexEntries": dexEntries])
    }

    static func createSpiderPayload(className: String, ext: String?) -> String {
        jsonString(["className": className, "ext": ext ?? ""])
    }

    static func invokeSpiderPayload(method: String, argsJSON: String) -> String {
        let args: [Any]
        if let data = argsJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data),
           let array = parsed as? [Any] {
            args = array
        } else {
            args = []
        }
        return jsonString(["method": method, "args": args])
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
