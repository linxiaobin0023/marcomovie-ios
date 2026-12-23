import Darwin
import Foundation

#if MM_CSP_JVM
/// CSPRuntime.framework 按需动态加载器：
/// 将 ~6.5MB、含 3,968 个 Pre-main 静态构造器的 OpenJDK Zero 彻底移出主二进制；
/// 冷启动零映射、零构造器开销，仅首次使用 CSP 源时在 CspWorker 后台大栈线程 dlopen(RTLD_GLOBAL)。
final class CSPRuntimeAPI {
    typealias StartFn = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafeMutablePointer<CChar>?, Int32
    ) -> Bool
    typealias IsStartedFn = @convention(c) () -> Bool
    typealias CallHostFn = @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafeMutablePointer<CChar>?, Int32
    ) -> UnsafeMutablePointer<CChar>?
    typealias FreeStrFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias SetSelfHandleFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

    let start: StartFn
    let isStarted: IsStartedFn
    let callHost: CallHostFn
    let freeStr: FreeStrFn

    private static let lock = NSLock()
    private static var cached: CSPRuntimeAPI?
    private static var lastError: String?

    static var isLoaded: Bool {
        lock.withLock { cached != nil }
    }

    static var loadError: String? {
        lock.withLock { lastError }
    }

    static func load() -> CSPRuntimeAPI? {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let t0 = CFAbsoluteTimeGetCurrent()
        // 优先 privateFrameworksURL（兼容 LiveContainer 路径重映射），再回退 @rpath。
        var candidates: [String] = []
        if let fwDir = Bundle.main.privateFrameworksURL {
            candidates.append(fwDir.appendingPathComponent("CSPRuntime.framework/CSPRuntime").path)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Frameworks/CSPRuntime.framework/CSPRuntime").path)
        candidates.append("@rpath/CSPRuntime.framework/CSPRuntime")

        var handle: UnsafeMutableRawPointer?
        var errMsg = ""
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW | RTLD_GLOBAL) {
                handle = h
                break
            }
            if let cErr = dlerror() {
                errMsg = String(cString: cErr)
            }
        }
        guard let handle else {
            let msg = "CSPRuntime.framework dlopen 失败: \(errMsg)"
            lock.withLock { lastError = msg }
            AppLogger.shared.log("CSP", msg)
            return nil
        }
        func sym<T>(_ name: String) -> T? {
            guard let ptr = dlsym(handle, name) else {
                errMsg = "缺少导出符号 \(name)"
                return nil
            }
            return unsafeBitCast(ptr, to: T.self)
        }
        guard let fnStart: StartFn = sym("mm_jvm_start"),
              let fnIsStarted: IsStartedFn = sym("mm_jvm_is_started"),
              let fnCallHost: CallHostFn = sym("mm_jvm_call_host"),
              let fnFreeStr: FreeStrFn = sym("mm_jvm_free_str") else {
            let msg = "CSPRuntime.framework 符号解析失败: \(errMsg)"
            lock.withLock { lastError = msg }
            AppLogger.shared.log("CSP", msg)
            return nil
        }
        if let setHandlePtr = dlsym(handle, "mm_jvm_set_self_handle") {
            let fnSetSelf = unsafeBitCast(setHandlePtr, to: SetSelfHandleFn.self)
            fnSetSelf(handle)
        }
        let api = CSPRuntimeAPI(start: fnStart, isStarted: fnIsStarted, callHost: fnCallHost, freeStr: fnFreeStr)
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        lock.withLock {
            if cached == nil {
                cached = api
                lastError = nil
            }
        }
        AppLogger.shared.log("CSP", "CSPRuntime.framework 按需 dlopen 就绪 (\(ms)ms)")
        return lock.withLock { cached }
    }

    private init(start: StartFn, isStarted: IsStartedFn, callHost: CallHostFn, freeStr: FreeStrFn) {
        self.start = start
        self.isStarted = isStarted
        self.callHost = callHost
        self.freeStr = freeStr
    }
}
#endif

/// JvmRuntime 真实现：经 CSPRuntime.framework 按需 dlopen 调内嵌 OpenJDK Zero。
/// MM_CSP_JVM 未开启（Vendor/OpenJDK 未就位，CI 降级剥离）时退化为
/// Unavailable 行为，保证骨架可独立编译。全部调用走 CspWorker 当前代
/// 大栈串行执行器（插件非线程安全；GCD 小栈会让 Zero 深递归溢出崩溃）。
///
/// 资源布局（scripts/csp-xcode-postbuild.sh 安装，java.home = CSPRuntime.framework 根）：
///   <App>.app/Frameworks/CSPRuntime.framework/lib/lib/modules + lib/modules + release + host.jar
final class NativeJvmRuntime: JvmRuntime {
    // JVM 进程内只能点火一次：锁与配置状态进程级（Codex 269c299），
    // 即使未来增加运行时包装实例也不能重复 JNI_CreateJavaVM/configure。
    private static let startLock = NSLock()
    private static var configured = false
    private static var cachedProxyPort: Int?
    private var workDir: URL?

    static var isRuntimeLoaded: Bool {
        #if MM_CSP_JVM
        return CSPRuntimeAPI.isLoaded
        #else
        return false
        #endif
    }

    /// 供单元测试验证按需 dlopen CSPRuntime.framework 与导出符号完整性（不重复点火 JVM）。
    static func runRuntimeSelfTest() -> (ok: Bool, loadMs: Double, detail: String)? {
        #if MM_CSP_JVM
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let api = CSPRuntimeAPI.load() else {
            return (false, 0, CSPRuntimeAPI.loadError ?? "load failed")
        }
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let started = api.isStarted()
        return (true, ms, "loaded started=\(started)")
        #else
        return nil
        #endif
    }

    var isStarted: Bool {
        #if MM_CSP_JVM
        // 关键：未 dlopen 前直接返回 false，绝不为了查询状态误触发加载 OpenJDK Zero！
        guard CSPRuntimeAPI.isLoaded, let api = CSPRuntimeAPI.load() else { return false }
        return api.isStarted()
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
        guard let api = CSPRuntimeAPI.load() else {
            throw EngineError.parse(CSPRuntimeAPI.loadError ?? "CSPRuntime.framework 加载失败")
        }
        try FileManager.default.createDirectory(
            at: workDir.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        if !api.isStarted() {
            // SIGPIPE 必须全进程忽略：网盘分片代理（jar 内 Java chunk 服务）与
            // AVPlayer 之间频繁断连重连 Range，写已关闭 socket 触发 SIGPIPE；
            // 信号若落到原生线程，内嵌 Zero VM 的 bsd 信号处理走
            // fetch_frame_from_context -> ShouldNotCallThis 致命错误整进程退出
            // （2026-12-22 花卷夸克原画点播实测 hs_err os_bsd_zero.cpp:92）。
            // JVM 本身也要求 SIGPIPE 被忽略（写失败以 EPIPE 异常返回 Java）。
            signal(SIGPIPE, SIG_IGN)
            var err = [CChar](repeating: 0, count: 2048)
            let ok = api.start(javaHome.path, hostJar.path, workDir.path, &err, Int32(err.count))
            guard ok else {
                throw EngineError.parse("JVM 点火失败：\(String(cString: err))")
            }
            // 点火期间 JVM 可能装自己的信号处理，点火后再次确认 SIGPIPE 忽略。
            signal(SIGPIPE, SIG_IGN)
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

    /// 确保 JVM 已点火并 configure：从 CSPRuntime.framework 取 java.home 与 host.jar，
    /// workDir 为沙盒 Application Support/csp。
    func ensureStarted() throws {
        if isStarted && Self.configured { return }
        let frameworkDir = (Bundle.main.privateFrameworksURL
                            ?? Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true))
            .appendingPathComponent("CSPRuntime.framework", isDirectory: true)
        let javaHome = frameworkDir
        let hostJar = frameworkDir.appendingPathComponent("host.jar")
        #if MM_CSP_JVM
        // 检查真实实体文件 lib/lib/modules（HotSpot os::set_boot_path 实际读取路径），
        // 不依赖软链 lib/modules，避免 LiveContainer 解压丢软链时误报缺失。
        guard FileManager.default.fileExists(
            atPath: javaHome.appendingPathComponent("lib/lib/modules").path) else {
            throw EngineError.parse(
                "CSPRuntime.framework 内缺 lib/lib/modules（csp-xcode-postbuild 未安装 java_bundle？）")
        }
        guard FileManager.default.fileExists(atPath: hostJar.path) else {
            throw EngineError.parse("CSPRuntime.framework 内缺 host.jar（先跑 scripts/build-host-jar.sh）")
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
        guard let api = CSPRuntimeAPI.load() else {
            throw EngineError.parse(CSPRuntimeAPI.loadError ?? "CSPRuntime.framework 未加载")
        }
        return try CspWorker.executeSync {
            var err = [CChar](repeating: 0, count: 8192)
            guard let raw = api.callHost(method, arg1, arg2, &err, Int32(err.count)) else {
                throw EngineError.parse("CSP 调用 \(method) 失败：\(String(cString: err))")
            }
            defer { api.freeStr(raw) }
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

    /// 网盘上游捕获槽（Java 守卫记录的 CDN 直链+请求头+__puus）。
    /// action=clear 清上游保留 __puus；action=read 返回 JSON 文本。
    /// JVM 未点火返回 nil。直链/cookie 只在内存交棒，绝不落日志。
    func cloudCapture(action: String) -> String? {
        guard isStarted else { return nil }
        return try? rawCallHost("cloudCapture", action, "")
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
