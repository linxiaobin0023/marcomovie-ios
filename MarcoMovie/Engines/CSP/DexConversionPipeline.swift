import CryptoKit
import Foundation

/// CSP jar 导入时转换管线（CSP 线 C，设计见 DESIGN.md §3）。
///
/// 本文件只含不依赖 JVM 的部分：缓存目录布局、md5、jar 清单探查
/// （解析 zip 中央目录判定 dex 数量 / 是否含 .so / assets），
/// 这样导入阶段就能标注 needsNative 与多 dex，不必等 JVM 点火。
/// 真正的 dex2jar + ASM frame 修复经 `JvmRuntime.convertDex` 在 JVM 内执行。

/// 一个 jar 的转换状态（UI 徽标与导入进度用）。
enum CspConversionState: Equatable {
    case notStarted
    case downloading
    case converting
    case ready(needsNative: Bool)
    case failed(String)
}

/// jar 清单探查结果。
struct CspJarManifest: Equatable {
    /// dex 条目名（classes.dex、classes2.dex…），按名排序。
    var dexEntries: [String]
    /// arm64 .so 条目名（lib/arm64-v8a/*.so）。
    var nativeLibraries: [String]
    /// 是否含 assets/ 条目。
    var hasAssets: Bool

    var needsNative: Bool { !nativeLibraries.isEmpty }
}

enum DexConversionPipeline {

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
        let dir = try cacheRoot().appendingPathComponent(md5, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func isConverted(md5: String) -> Bool {
        guard let dir = try? jarDirectory(md5: md5) else { return false }
        return FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("converted.jar").path)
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
            !name.contains("/") && name.hasPrefix("classes") && name.hasSuffix(".dex")
        }.sorted()
        let natives = names.filter {
            $0.hasPrefix("lib/arm64-v8a/") && $0.hasSuffix(".so")
        }.sorted()
        let assets = names.contains { $0.hasPrefix("assets/") }
        guard !dex.isEmpty else {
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
    var sourceURL: String
    var dexEntries: [String]
    var nativeLibraries: [String]
    var hasAssets: Bool
    /// dex2jar/ASM 工具版本标识，工具升级时据此失效缓存重转。
    var converterVersion: String
    var convertedAt: Date?
    var conversionSeconds: Double?
}
