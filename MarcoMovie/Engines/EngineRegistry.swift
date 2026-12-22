import Foundation

/// 引擎注册表：按 `SourceKind` 返回引擎实例并缓存。
///
/// 引擎实例无状态（占位引擎将来会持有 JS/Node/Python 运行时，
/// 运行时昂贵且需复用），因此每种 kind 全局只保留一个实例。
/// 线程安全：缓存读写加锁，可从任意队列调用。
final class EngineRegistry {
    static let shared = EngineRegistry()

    private var cache: [SourceKind: SourceEngine] = [:]
    private let lock = NSLock()

    private init() {}

    /// 按源配置的 kind 返回对应引擎（缓存复用）。
    func engine(for config: SourceConfig) -> SourceEngine {
        engine(for: config.kind)
    }

    /// 仅返回已创建的引擎实例，绝不触发新实例构造（供启动凭据同步等场景避免无故初始化引擎）。
    func existingEngine(for kind: SourceKind) -> SourceEngine? {
        lock.lock()
        defer { lock.unlock() }
        return cache[kind]
    }

    /// 按 kind 返回对应引擎（缓存复用）。
    func engine(for kind: SourceKind) -> SourceEngine {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[kind] {
            return cached
        }
        let engine = Self.makeEngine(for: kind)
        cache[kind] = engine
        AppLogger.shared.log("ENGINE", "创建引擎实例 kind=\(kind)")
        return engine
    }

    private static func makeEngine(for kind: SourceKind) -> SourceEngine {
        switch kind {
        case .httpCms:
            return HttpCmsEngine()
        case .quickJS:
            return JSEngine()
        case .nodeDrpy:
            return DrpyEngine()
        case .python:
            #if MM_PYTHON_ENGINE
            return PythonSpiderEngine()
            #else
            return PythonEngine() // CI 降级（未拉到 Python XCFramework）时的占位
            #endif
        case .cspJar:
            return CspEngine()
        case .webView:
            return WebViewEngine()
        case .hgPlugin:
            return HGPluginEngine()
        }
    }
}
