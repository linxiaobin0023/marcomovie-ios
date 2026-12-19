import CryptoKit
import Foundation

/// CSP jar 导入时转换管线（CSP 线 C，设计见 DESIGN.md §3）。
///
/// 同一订阅的多个站点可共享一份插件。手动添加的源也接受 ;md5; 后缀。
struct CspJarReference: Hashable {
    let address: String
    let md5: String?

    init?(_ raw: String?, base: URL? = nil, md5: String? = nil) {
        guard let raw else { return nil }
        let marker = raw.range(of: ";md5;", options: [.backwards, .caseInsensitive])
        let path = marker.map { String(raw[..<$0.lowerBound]) } ?? raw
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        address = URL(string: trimmed, relativeTo: base)?.absoluteString ?? trimmed
        let suffix = marker.map { String(raw[$0.upperBound...]) }
        self.md5 = (suffix ?? md5)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    init?(_ config: SourceConfig) {
        self.init(config.jar, md5: config.jarMD5)
    }
}

/// jar 清单探查结果。
struct CspJarManifest: Equatable {
    /// dex 条目名（classes.dex、classes2.dex…），按名排序。
    var dexEntries: [String]
    /// 包括 assets/ 下的保护库及所有 ABI 的 .so。
    var nativeLibraries: [String]
    /// 是否含 assets/ 条目。
    var hasAssets: Bool

    var needsNative: Bool { !nativeLibraries.isEmpty }

    func requirePureJava() throws {
        guard !needsNative else {
            throw EngineError.invalidConfig(
                "CSP needsNative：插件含 \(nativeLibraries.count) 个 Android 原生库（\(nativeLibraries.prefix(2).joined(separator: "、"))），当前仅支持纯 Java 插件")
        }
    }
}

enum DexConversionPipeline {
    // v3 在 ASM 重写时接入 Android 的 AES 填充名适配，旧 class 缓存需重建。
    static let converterVersion = "dex2jar-2.4+asm-frames-v3"
    typealias PreparedJar = (convertedJar: URL, manifest: CspJarManifest)

    // MARK: - 缓存布局
    //
    // Application Support/csp/jars/<md5>/
    //   spider.jar      原始 jar（下载落盘）
    //   converted.jar   dex2jar + ASM 修复后的 class jar（JVM 转换产出）
    //   meta.json       CspJarMeta（清单、工具版本、转换耗时）

    static func cacheRoot() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let root = base.appendingPathComponent("csp/jars", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func jarDirectory(md5: String) throws -> URL {
        guard md5.utf8.count == 32, md5.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw EngineError.invalidConfig("CSP jar 的 MD5 应为 32 位十六进制数")
        }
        let dir = try cacheRoot().appendingPathComponent(md5, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func readMeta(convertedJar: URL) throws -> CspJarMeta {
        let path = convertedJar.deletingLastPathComponent().appendingPathComponent("meta.json")
        return try JSONDecoder().decode(CspJarMeta.self, from: Data(contentsOf: path))
    }

    /// 未指定 MD5 的订阅用 URL 摘要记录最后一次成功导入的版本，启动时无需重新下载。
    static func versionFile(address: String) throws -> URL {
        try cacheRoot().appendingPathComponent("url-" + md5Hex(of: Data(address.utf8)))
    }

    static func cached(md5: String) throws -> PreparedJar? {
        let jar = try jarDirectory(md5: md5).appendingPathComponent("converted.jar")
        guard let meta = try? readMeta(convertedJar: jar), meta.md5 == md5,
              meta.converterVersion == converterVersion,
              let size = try? jar.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size == meta.convertedBytes else { return nil }
        let manifest = CspJarManifest(dexEntries: meta.dexEntries,
                                      nativeLibraries: meta.nativeLibraries,
                                      hasAssets: meta.hasAssets)
        try manifest.requirePureJava()
        return (jar, manifest)
    }

    /// 在 CspWorker 上执行，SpiderHost 原子提交 converted.jar，再提交可用标记 meta.json。
    static func convert(_ data: Data, md5: String, manifest: CspJarManifest,
                        runtime: JvmRuntime) throws -> PreparedJar {
        let dir = try jarDirectory(md5: md5)
        let input = dir.appendingPathComponent("spider.jar")
        let output = dir.appendingPathComponent("converted.jar")
        try data.write(to: input, options: .atomic)
        let start = Date()
        let raw = try runtime.convertDex(jarFile: input, dexEntries: manifest.dexEntries, outputJar: output)
        guard var values = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let count = values["classCount"] as? Int, count > 0 else {
            throw EngineError.parse("CSP 转换结果没有 Java 类")
        }
        values.removeValue(forKey: "output")
        let stats = String(decoding: try JSONSerialization.data(withJSONObject: values), as: UTF8.self)
        guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw EngineError.parse("CSP 转换未生成有效的 jar 文件")
        }
        let meta = CspJarMeta(md5: md5, convertedBytes: size, dexEntries: manifest.dexEntries,
                              nativeLibraries: manifest.nativeLibraries, hasAssets: manifest.hasAssets,
                              converterVersion: converterVersion, convertedAt: Date(),
                              conversionSeconds: Date().timeIntervalSince(start), convertStats: stats)
        try JSONEncoder().encode(meta).write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        AppLogger.shared.log("CSP", "jar 转换完成 md5=\(md5) dex=\(manifest.dexEntries.count)")
        return (output, manifest)
    }

    // MARK: - md5（与 TVBox 配置 ;md5; 后缀语义一致，作缓存键）

    static func md5Hex(of data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - jar 清单探查（zip 中央目录，不解压）

    /// 解析 zip 中央目录列出条目名。非 zip / 损坏抛 `EngineError.parse`。
    static func probeManifest(jarData: Data) throws -> CspJarManifest {
        let names = try zipEntryNames(jarData)
        // dex 只认根目录条目（classes.dex / classes2.dex…）。
        let dex = names.filter { name in
            name.hasPrefix("classes") && name.hasSuffix(".dex")
                && name.dropFirst(7).dropLast(4).allSatisfy { $0.isASCII && $0.isNumber }
        }.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        let natives = names.filter { $0.lowercased().hasSuffix(".so") }.sorted()
        let assets = names.contains { $0.hasPrefix("assets/") }
        guard !dex.isEmpty || !natives.isEmpty else {
            throw EngineError.parse("jar 内无 classes.dex，不是 CSP 插件 jar")
        }
        return CspJarManifest(dexEntries: dex, nativeLibraries: natives, hasAssets: assets)
    }

    /// zip 中央目录解析：定位 EOCD（签名 0x06054b50）→ 遍历中央目录条目
    /// （签名 0x02014b50）取文件名。只读元数据，不解压、不校验 CRC。
    static func zipEntryNames(_ data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw EngineError.parse("jar 文件过小") }

        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }

        // EOCD 在文件尾部（注释最长 64KB），从尾向前找签名。
        var eocd = -1
        let scanStart = max(0, bytes.count - 22 - 65536)
        var i = bytes.count - 22
        while i >= scanStart {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw EngineError.parse("jar 不是合法 zip（无中央目录）") }

        let entryCount = u16(eocd + 10)
        var cursor = u32(eocd + 16)  // 中央目录偏移
        var names: [String] = []
        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count, u32(cursor) == 0x0201_4b50 else {
                throw EngineError.parse("jar 中央目录损坏")
            }
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let nameStart = cursor + 46
            guard nameStart + nameLength <= bytes.count else {
                throw EngineError.parse("jar 中央目录条目越界")
            }
            let nameBytes = Array(bytes[nameStart..<(nameStart + nameLength)])
            names.append(String(decoding: nameBytes, as: UTF8.self))
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        return names
    }
}

/// 转换元数据（meta.json 内容，Codable 落盘）。
struct CspJarMeta: Codable, Equatable {
    var md5: String
    var convertedBytes: Int
    var dexEntries: [String]
    var nativeLibraries: [String]
    var hasAssets: Bool
    /// dex2jar/ASM 工具版本标识，工具升级时据此失效缓存重转。
    var converterVersion: String
    var convertedAt: Date?
    var conversionSeconds: Double?
    var convertStats: String?
}
