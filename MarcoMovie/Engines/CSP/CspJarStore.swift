import Foundation

/// 只在订阅导入/恢复时启动任务。一个地址和校验值对应一个任务，
/// 不同地址的相同内容在串行转换前再按 MD5 合并。
final class CspJarStore {
    typealias PreparedJar = DexConversionPipeline.PreparedJar
    typealias ImportTask = Task<PreparedJar, Error>

    private enum State {
        case preparing(ImportTask, String)
        case ready(PreparedJar)
        case failed(Error)
    }

    private let runtime: JvmRuntime
    private let lock = NSLock()
    private var imports: [CspJarReference: State] = [:]

    init(runtime: JvmRuntime) {
        self.runtime = runtime
    }

    /// 调用路径只读导入结果。大 jar 转换期间由既有错误提示给出当前进度。
    func prepared(for config: SourceConfig) throws -> PreparedJar {
        guard let ref = CspJarReference(config) else {
            throw EngineError.invalidConfig("CSP 源缺少 jar 地址")
        }
        switch lock.withLock({ imports[ref] }) {
        case .ready(let jar): return jar
        case .failed(let error): throw error
        case .preparing(_, let progress):
            // 冷启动的首页加载可能与后台恢复同时发生，已导入的版本可直接使用。
            if let md5 = try cachedDigest(ref), let jar = try DexConversionPipeline.cached(md5: md5) {
                return jar
            }
            throw EngineError.emptyResult("CSP 插件正在\(progress)，请稍后刷新")
        case nil:
            throw EngineError.invalidConfig("CSP 插件尚未导入，请刷新订阅或重新保存源")
        }
    }

    func schedule(_ ref: CspJarReference, restore: Bool, data: Data? = nil) -> ImportTask {
        lock.withLock {
            if case .preparing(let task, _) = imports[ref] { return task }
            let task = Task.detached(priority: .utility) {
                do {
                    let jar = try await self.prepare(ref, restore: restore, data: data)
                    self.lock.withLock { self.imports[ref] = .ready(jar) }
                    return jar
                } catch {
                    let failure = (error as? EngineError) ?? .parse("CSP 导入失败：\(error.localizedDescription)")
                    self.lock.withLock { self.imports[ref] = .failed(failure) }
                    AppLogger.shared.log("CSP", failure.localizedDescription)
                    throw failure
                }
            }
            imports[ref] = .preparing(task, "下载")
            return task
        }
    }

    private func cachedDigest(_ ref: CspJarReference) throws -> String? {
        if let md5 = ref.md5 { return md5 }
        let version = try DexConversionPipeline.versionFile(address: ref.address)
        return try? String(contentsOf: version, encoding: .utf8)
    }

    private func prepare(_ ref: CspJarReference, restore: Bool, data: Data?) async throws -> PreparedJar {
        #if !MM_CSP_JVM
        if runtime is NativeJvmRuntime {
            throw EngineError.notImplemented(kind: .cspJar, integrationPath: "当前构建未包含 OpenJDK")
        }
        #endif
        var input = data
        if input == nil, (restore || ref.md5 != nil), let digest = try cachedDigest(ref) {
            if let jar = try DexConversionPipeline.cached(md5: digest) { return jar }
            // 转换器升级或上次被中断时，优先复用通过内容校验的原始 dex。
            let source = try DexConversionPipeline.jarDirectory(md5: digest).appendingPathComponent("spider.jar")
            if let raw = try? Data(contentsOf: source), DexConversionPipeline.md5Hex(of: raw) == digest {
                input = raw
            }
        }
        let bytes: Data
        if let input {
            bytes = input
        } else {
            guard let url = URL(string: ref.address), let scheme = url.scheme?.lowercased(),
                  ["https", "http"].contains(scheme), url.host != nil else {
                throw EngineError.invalidConfig("CSP jar 需要有效的 HTTP(S) 地址")
            }
            do {
                bytes = try await HTTPClient.shared.getData(url: url)
            } catch {
                throw EngineError.network("CSP jar 下载失败：\(error.localizedDescription)")
            }
        }

        let md5 = DexConversionPipeline.md5Hex(of: bytes)
        if let expected = ref.md5, expected != md5 {
            throw EngineError.invalidConfig("CSP jar 的 MD5 与订阅不符，已停止导入")
        }
        let manifest = try DexConversionPipeline.probeManifest(jarData: bytes)
        try manifest.requirePureJava()
        lock.withLock {
            if case .preparing(let task, _) = imports[ref] {
                imports[ref] = .preparing(task, "转换")
            }
        }
        // Zero 冷转真实 jar 在模拟器上约 3 分钟，导入队列可能还有其他插件。
        let jar = try await CspWorker.run(timeout: 600, stage: "插件转换") { [runtime] in
            if let cached = try DexConversionPipeline.cached(md5: md5) { return cached }
            return try DexConversionPipeline.convert(bytes, md5: md5, manifest: manifest, runtime: runtime)
        }
        if ref.md5 == nil {
            let path = try DexConversionPipeline.versionFile(address: ref.address)
            try Data(md5.utf8).write(to: path, options: .atomic)
        }
        return jar
    }
}
