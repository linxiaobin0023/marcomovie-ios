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
    // v8: CompatibleDexReader 构造器跨指令/多级继承重写 + FishNative/WexNative 纯 Java shim + Java8 接口版本修复。
    // v9: 0 构造器类父类为 host 类（如抽象枚举父类 Enum）时按 host 构造器签名补转发构造器
    //     （王二小 20261221 新 jar merge.z0.h 无 <init> 致全站 NoSuchMethodError）。
    // v10: LazyDex 跨类构造器需求持久化+缓存命中校验（重启后王二小
    //     NoSuchMethodError 根治）；同时重置崩溃黑名单，让此前被
    //     强杀/失败隔离的站（如花卷）恢复试跑，修复才真正生效。
    static let converterVersion = "dex2jar-2.4+asm-frames-v10-ctor-native-itf-enum-lazy"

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
        if isZipMagic(plain) {
            return plain
        }
        // S-box 轮换兜底：固定表未命中 zip 魔数时，依次尝试通用字节替换族
        // （旋转-异或 / 偏移-异或）与壳内 .so 静态 256 字节置换表，均以
        // 完整 zip 中央目录 + classes.dex 探查校验，零误报。
        let soPayloads = manifest.nativeLibraries
            .filter { $0.hasSuffix(".so") }
            .compactMap { DexConversionPipeline.extractEntry($0, from: jarData) }
        if let recovered = recoverRotatedPayload(payload, soPayloads: soPayloads) {
            AppLogger.shared.log(
                "CSP", "守卫壳触发 S-box 轮换兜底解壳成功 entry=\(guardEntry) 策略=\(recovered.strategy)")
            return recovered.data
        }
        throw EngineError.parse(
            "守卫壳解密失败：产物非 zip（S-box 已轮换且兜底策略未命中），"
            + "该 jar 暂不可用")
    }

    private static func isZipMagic(_ data: Data) -> Bool {
        data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B
            && data[2] == 0x03 && data[3] == 0x04
    }

    /// 针对 S-box 轮换的纯 Swift 兜底恢复（<5ms，全量校验 zip 中央目录 + classes.dex）：
    ///   1. 旋转-异或族：plain = ror_k(c ^ m) / ror_k(c) ^ m（8 × 256 × 2）
    ///   2. 偏移-异或族：plain = (c &- d) ^ m / (c ^ m) &- d（256 × 2，d 由首字节 'P' 唯一反推）
    ///   3. 壳内 .so 静态 256 字节双射表扫描（正向与逆表）
    static func recoverRotatedPayload(
        _ payload: Data,
        soPayloads: [Data] = []
    ) -> (data: Data, strategy: String)? {
        guard payload.count >= 22 else { return nil }
        let bytes = [UInt8](payload)
        let b0 = bytes[0], b1 = bytes[1], b2 = bytes[2], b3 = bytes[3]

        func ror(_ v: UInt8, _ k: Int) -> UInt8 {
            k == 0 ? v : ((v >> k) | (v << (8 - k)))
        }
        func validateTable(_ table: [UInt8]) -> Data? {
            guard table[Int(b0)] == 0x50, table[Int(b1)] == 0x4B,
                  table[Int(b2)] == 0x03, table[Int(b3)] == 0x04 else { return nil }
            var out = [UInt8](repeating: 0, count: bytes.count)
            for idx in 0..<bytes.count { out[idx] = table[Int(bytes[idx])] }
            let candidate = Data(out)
            guard (try? DexConversionPipeline.probeManifest(jarData: candidate)) != nil else {
                return nil
            }
            return candidate
        }

        // 1. 旋转-异或族
        for k in 0..<8 {
            for mask in 0...255 {
                let m = UInt8(mask)
                if ror(b0 ^ m, k) == 0x50 && ror(b1 ^ m, k) == 0x4B
                    && ror(b2 ^ m, k) == 0x03 && ror(b3 ^ m, k) == 0x04 {
                    var table = [UInt8](repeating: 0, count: 256)
                    for c in 0...255 { table[c] = ror(UInt8(c) ^ m, k) }
                    if let ok = validateTable(table) {
                        return (ok, "ror\(k)-xor-\(String(format: "0x%02X", m))")
                    }
                }
                if (ror(b0, k) ^ m) == 0x50 && (ror(b1, k) ^ m) == 0x4B
                    && (ror(b2, k) ^ m) == 0x03 && (ror(b3, k) ^ m) == 0x04 {
                    var table = [UInt8](repeating: 0, count: 256)
                    for c in 0...255 { table[c] = ror(UInt8(c), k) ^ m }
                    if let ok = validateTable(table) {
                        return (ok, "xor-\(String(format: "0x%02X", m))-ror\(k)")
                    }
                }
            }
        }

        // 2. 偏移-异或族
        for mask in 0...255 {
            let m = UInt8(mask)
            let d1 = b0 &- (0x50 ^ m)
            if ((b1 &- d1) ^ m) == 0x4B && ((b2 &- d1) ^ m) == 0x03 && ((b3 &- d1) ^ m) == 0x04 {
                var table = [UInt8](repeating: 0, count: 256)
                for c in 0...255 { table[c] = (UInt8(c) &- d1) ^ m }
                if let ok = validateTable(table) {
                    return (ok, "sub\(d1)-xor-\(String(format: "0x%02X", m))")
                }
            }
            let d2 = (b0 ^ m) &- 0x50
            if ((b1 ^ m) &- d2) == 0x4B && ((b2 ^ m) &- d2) == 0x03 && ((b3 ^ m) &- d2) == 0x04 {
                var table = [UInt8](repeating: 0, count: 256)
                for c in 0...255 { table[c] = (UInt8(c) ^ m) &- d2 }
                if let ok = validateTable(table) {
                    return (ok, "xor-\(String(format: "0x%02X", m))-sub\(d2)")
                }
            }
        }

        // 3. 壳内 .so 静态 256 字节双射表扫描（正向表与逆表）
        let i0 = Int(b0), i1 = Int(b1), i2 = Int(b2), i3 = Int(b3)
        for so in soPayloads where so.count >= 256 {
            let sb = [UInt8](so)
            let limit = sb.count - 256
            var pos = 0
            while pos <= limit {
                let forwardHit = sb[pos + i0] == 0x50 && sb[pos + i1] == 0x4B
                    && sb[pos + i2] == 0x03 && sb[pos + i3] == 0x04
                let inverseHit = sb[pos + 0x50] == b0 && sb[pos + 0x4B] == b1
                    && sb[pos + 0x03] == b2 && sb[pos + 0x04] == b3
                if forwardHit || inverseHit {
                    var seen = [Bool](repeating: false, count: 256)
                    var isBijection = true
                    for j in 0..<256 {
                        let v = Int(sb[pos + j])
                        if seen[v] { isBijection = false; break }
                        seen[v] = true
                    }
                    if isBijection {
                        if forwardHit {
                            let table = Array(sb[pos..<(pos + 256)])
                            if let ok = validateTable(table) {
                                return (ok, "so-sbox-fwd@\(pos)")
                            }
                        }
                        if inverseHit {
                            var inv = [UInt8](repeating: 0, count: 256)
                            for p in 0..<256 { inv[Int(sb[pos + p])] = UInt8(p) }
                            if let ok = validateTable(inv) {
                                return (ok, "so-sbox-inv@\(pos)")
                            }
                        }
                    }
                }
                pos += 1
            }
        }
        return nil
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
    var wasGuardUnwrapped: Bool? = nil
    /// dex2jar/ASM 工具版本标识，工具升级时据此失效缓存重转。
    var converterVersion: String
    var convertedAt: Date?
    var conversionSeconds: Double?
}
