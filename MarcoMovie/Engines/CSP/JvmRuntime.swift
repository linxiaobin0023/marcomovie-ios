import Foundation

/// 内嵌 JVM 边界（CSP 线 C，设计见 DESIGN.md §1/§2）。
///
/// 真实现 `NativeJvmRuntime`（接线时新增）经 C 桥 `mm_jvm_*` 调 JNI：
/// `JNI_CreateJavaVM` 起 OpenJDK Zero（进程内单实例、永不销毁），
/// Java 侧入口为 host.jar 的 `com.marcomovie.host.SpiderHost` 静态方法。
/// 本协议把 Swift 侧需要的全部 JVM 能力收口，引擎与管线不直接碰 JNI。
///
/// 线程模型：实现内部用一条串行队列执行全部调用（插件非线程安全）；
/// 超时只能放弃等待、无法中断 Zero 解释线程，超时后该源降级（已知边界）。
protocol JvmRuntime: AnyObject {
    /// JVM 是否已点火成功。
    var isStarted: Bool { get }

    /// 点火 JVM（幂等）。javaHome 为 bundle 内 java.home 目录，
    /// hostJar 为随包 host.jar（契约层 + shim + dex2jar/ASM），
    /// workDir 为沙盒 csp 目录（user.home / tmp / Prefers 落盘）。
    func start(javaHome: URL, hostJar: URL, workDir: URL) throws

    /// dex→class 转换：读 jar 内全部 dex，dex2jar 转 class 后过 ASM
    /// COMPUTE_FRAMES 修复（invokedynamic 缺 stackmap，预验证已确认必需），
    /// 写出 convertedJar。耗时量级十几秒到一分钟（Zero 解释），必须后台调用。
    func convertDex(jarFile: URL, dexEntries: [String], outputJar: URL) throws

    /// 加载（或复用）某 jar 的 classloader 并为源建 Spider 实例。
    /// className 为完整类名（com.github.catvod.spider.XPath），ext 为源扩展参数。
    /// 返回实例句柄（host 侧注册表 id），后续 invoke 用。
    func createSpider(convertedJar: URL, className: String, ext: String?) throws -> String

    /// 调用 Spider 方法，返回 CatVod JSON 字符串。
    /// method 对齐 Spider 签名：homeContent / categoryContent / detailContent /
    /// searchContent / playerContent；args 为 JSON 编码的参数数组字符串，
    /// 由 host 侧按签名解包（避免 JNI 侧逐类型编组）。
    func invokeSpider(handle: String, method: String, argsJSON: String) throws -> String

    /// 销毁 Spider 实例（调 destroy() 并注销句柄）；jar 的 classloader 保留复用。
    func destroySpider(handle: String)

    /// 缺失类/方法统计（shim 补齐优先级依据），host 侧累计后回读。
    func missingClassReport() -> [String]

    /// 本地 CSP HTTP 代理监听端口（127.0.0.1:<port>/proxy）；未启动时返回 nil。
    func proxyPort() -> Int?

    /// 将宿主网盘凭据 JSON 同步到 JVM 沙盒文件与 SharedPreferences。
    func syncCloudCookies(_ payloadJSON: String)
}

extension JvmRuntime {
    func proxyPort() -> Int? { nil }
    func syncCloudCookies(_ payloadJSON: String) {}
}

/// JVM 未接入时的占位实现：所有能力明确抛 notImplemented 并带阶段信息，
/// 让 CspEngine 在接线前行为可诊断（而非崩溃或假成功）。
final class UnavailableJvmRuntime: JvmRuntime {
    var isStarted: Bool { false }

    private func fail(_ stage: String) throws -> Never {
        throw EngineError.notImplemented(
            kind: .cspJar,
            integrationPath: "OpenJDK Zero JVM 未接入（卡在 \(stage)）；"
                + "路线：Gluon ios-tools XCFramework PoC → 自建 openjdk/mobile，见 Engines/CSP/DESIGN.md")
    }

    func start(javaHome: URL, hostJar: URL, workDir: URL) throws { try fail("JVM 点火") }
    func convertDex(jarFile: URL, dexEntries: [String], outputJar: URL) throws { try fail("dex 转换") }
    func createSpider(convertedJar: URL, className: String, ext: String?) throws -> String { try fail("Spider 实例化") }
    func invokeSpider(handle: String, method: String, argsJSON: String) throws -> String { try fail("Spider 调用") }
    func destroySpider(handle: String) {}
    func missingClassReport() -> [String] { [] }
}
