import Compression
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
    /// assets/*.guard 加密载荷条目（native 守卫壳，见 GuardDecryptor）。
    var guardEntries: [String] = []
    /// 本清单来自守卫壳解密后的真 jar（配置 api 的 *Guard 后缀需剥掉）。
    var wasGuardUnwrapped: Bool = false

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

    /// 转换管线版本：改写规则变化时 bump，旧 converted.jar 自动失效重转。
    /// v2: ASM 增加 PKCS7Padding→PKCS5Padding、/None/→/ECB/ 算法名改写。
    /// v5: 递归调用环注入 StackGuard 栈深守卫（AiNew 崩溃根治）。
    // v7: CipherCompat 运行时 PKCS7 转发（Codex 269c299），旧 class 缓存需重建。
    static let converterVersion = "dex2jar-2.4+asm-frames-v7-ciphercompat"

    static func isConverted(md5: String) -> Bool {
        guard let dir = try? jarDirectory(md5: md5) else { return false }
        guard FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("converted.jar").path)
        else { return false }
        // meta.json 版本不符（旧管线产物）视为未转换，触发重转。
        guard let metaData = try? Data(
            contentsOf: dir.appendingPathComponent("meta.json")),
            let meta = try? JSONDecoder().decode(CspJarMeta.self, from: metaData)
        else { return false }
        return meta.converterVersion == converterVersion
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
        // .so 不只在 lib/：王二小/摸鱼儿的 native 守卫把 .so 藏在
        // assets/（Java 层自提取 System.load），只认 lib/ 会假阴性。
        // assets 下的 .guard 大载荷是加密真 dex，同样属 native 守卫。
        let natives = names.filter {
            ($0.hasPrefix("lib/arm64-v8a/") && $0.hasSuffix(".so"))
                || ($0.hasPrefix("assets/") && $0.hasSuffix(".so"))
                || ($0.hasPrefix("assets/") && $0.hasSuffix(".guard"))
        }.sorted()
        let assets = names.contains { $0.hasPrefix("assets/") }
        guard !dex.isEmpty else {
            throw EngineError.parse("jar 内无 classes.dex，不是 CSP 插件 jar")
        }
        let guards = names.filter {
            $0.hasPrefix("assets/") && $0.hasSuffix(".guard")
        }.sorted()
        return CspJarManifest(
            dexEntries: dex, nativeLibraries: natives, hasAssets: assets,
            guardEntries: guards)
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


// MARK: - native 守卫壳解密（王二小 DexNative 壳，2026-12-19 PoC）
//
// 壳 jar 结构：classes.dex 只有 *Guard 桩 + DexNative，assets/*.guard 是
// 加密的真 jar，assets/*.so 运行时解密后 DexClassLoader 加载。逆向证明
// 解密是固定 S-box 字节替换：cipher = rol1(plain) XOR 0x5F，仅 4 个
// 明文字节例外（0x2B/0xAB/0xAD/0xAE 两两交换，疑似故意扰动）。
// 纯代码复现，不需要模拟 .so。S-box 可能随版本轮换，解密后以 zip
// 魔数校验，失败明确报错（不静默降级成壳 dex 跑出 UnsatisfiedLinkError）。

enum GuardDecryptor {

    /// 密文字节 → 明文字节：plain = ror1(cipher XOR 0x5F)，4 例外取逆表值。
    static func decryptByte(_ cipher: UInt8) -> UInt8 {
        switch cipher {
        case 0x02: return 0x2B
        case 0x04: return 0xAB
        case 0x08: return 0xAD
        case 0x09: return 0xAE
        default:
            let x = cipher ^ 0x5F
            return (x >> 1) | (x << 7)
        }
    }

    static func decrypt(_ data: Data) -> Data {
        Data(data.map(decryptByte))
    }

    /// 若 jar 是 DexNative 守卫壳（assets/*.guard + 壳 dex 含 DexNative），
    /// 解密 guard 载荷返回真 jar 数据；非壳 jar 返回 nil。
    /// 是壳但解密后非 zip（S-box 轮换等）抛 EngineError.parse 明确报错。
    static func unwrapGuardJar(jarData: Data, manifest: CspJarManifest) throws -> Data? {
        guard let guardEntry = manifest.guardEntries.first else { return nil }
        // DexNative 标记在壳 dex 内，jar 条目多为 deflate 压缩，
        // 不能在原始 jar 字节里找，必须提取 dex 后查。
        let hasDexNative = manifest.dexEntries.contains { entry in
            DexConversionPipeline.extractEntry(entry, from: jarData)?
                .range(of: Data("DexNative".utf8)) != nil
        }
        guard hasDexNative else {
            throw EngineError.parse(
                "jar 含 \(guardEntry) 加密载荷但无 DexNative 壳标记，无法解壳")
        }
        guard let payload = DexConversionPipeline.extractEntry(guardEntry, from: jarData) else {
            throw EngineError.parse("守卫壳载荷 \(guardEntry) 提取失败（zip 条目损坏）")
        }
        let plain = decrypt(payload)
        guard plain.count >= 4, plain[0] == 0x50, plain[1] == 0x4B,
              plain[2] == 0x03, plain[3] == 0x04 else {
            throw EngineError.parse(
                "守卫壳解密失败：产物非 zip（S-box 可能已随版本轮换），"
                + "该 jar 暂不可用")
        }
        return plain
    }
}

extension DexConversionPipeline {

    /// 从 zip 中提取单个条目内容（stored/deflate），失败返回 nil。
    /// 中央目录定位同 zipEntryNames；本地头跳过 name/extra 到数据区。
    static func extractEntry(_ entryName: String, from data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        func u16(_ o: Int) -> Int { Int(bytes[o]) | (Int(bytes[o + 1]) << 8) }
        func u32(_ o: Int) -> Int {
            Int(bytes[o]) | (Int(bytes[o + 1]) << 8)
                | (Int(bytes[o + 2]) << 16) | (Int(bytes[o + 3]) << 24)
        }
        var eocd = -1
        let scanStart = max(0, bytes.count - 22 - 65536)
        var i = bytes.count - 22
        while i >= scanStart {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return nil }
        let entryCount = u16(eocd + 10)
        var cursor = u32(eocd + 16)
        for _ in 0..<entryCount {
            guard cursor + 46 <= bytes.count, u32(cursor) == 0x0201_4b50 else { return nil }
            let method = u16(cursor + 10)
            let compressedSize = u32(cursor + 20)
            let uncompressedSize = u32(cursor + 24)
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let localOffset = u32(cursor + 42)
            let nameStart = cursor + 46
            guard nameStart + nameLength <= bytes.count else { return nil }
            let name = String(
                decoding: bytes[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            cursor = nameStart + nameLength + extraLength + commentLength
            guard name == entryName else { continue }
            guard localOffset + 30 <= bytes.count, u32(localOffset) == 0x0403_4b50
            else { return nil }
            let dataStart = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28)
            guard dataStart + compressedSize <= bytes.count else { return nil }
            let payload = Data(bytes[dataStart..<(dataStart + compressedSize)])
            if method == 0 { return payload }
            if method == 8 { return inflate(payload, expectedSize: uncompressedSize) }
            return nil
        }
        return nil
    }

    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        let capacity = max(expectedSize, data.count * 4, 65_536)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(
                    dstBase, capacity, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.count = written
        return output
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
