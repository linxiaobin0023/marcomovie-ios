import Foundation
import Darwin
import JavaScriptCore
import CryptoKit
import Compression
import CommonCrypto

// MARK: - 源插件兼容运行时（clean-room 原型）
//
// 只实现格式兼容：包 = {schemaVersion:1, manifest:{...}, code:"JS"}。
// 插件代码由用户自行导入、只存本机 Documents/HGPlugins，App 不内置任何源包。
// 沙箱边界：每源独立 JSContext + 串行队列 + 调用超时（超时弃上下文）；
// 插件只能调宿主原语子集（同步 fetch / storage / auth.token / info.limits /
// crypto ecdhP256·aes256Gcm·base64），fetch 强制 manifest origin 白名单
// （含逐跳重定向校验），storage 按源隔离落盘。JavaScriptCore 无硬内存
// 上限，靠超时 + 响应体上限 + 上下文销毁兜底，如实标注。

/// manifest 声明的更新地址状态。只暴露 host，完整地址（含可能的
/// ticket 查询参数）只留在本机包文件里，不进 UI、日志或报告。
enum HGPluginUpdateAddressState: Equatable {
    case none
    case secure(host: String)
    case insecure
    case invalid

    var displayText: String {
        switch self {
        case .none: return "无自动更新（插件包未声明更新地址）"
        case .secure(let host): return "自动更新地址：\(host)"
        case .insecure: return "更新地址不是 HTTPS，已禁用自动更新"
        case .invalid: return "更新地址不合法，已禁用自动更新"
        }
    }
}

/// 静态导入预览（不执行插件代码）。
struct HGPluginPreview: Identifiable {
    var id: String { manifestId }
    let manifestId: String
    let name: String
    let version: String
    let author: String
    let description: String
    let origins: [String]
    let mediaOrigins: [String]
    let capabilities: [String]
    let channels: [(id: String, label: String)]
    let codeBytes: Int
    let hasImageDecrypt: Bool
    let updateAddressState: HGPluginUpdateAddressState
    /// 已安装同 ID 的旧版本号（升级/同版/降级提示），未装为 nil。
    let installedVersion: String?
}

enum HGPluginPackage {
    /// 解析包数据（明文 JSON 或 gzip），只做静态校验，绝不执行 code。
    static func parse(_ raw: Data) throws -> (manifest: [String: Any], code: String, decoded: Data) {
        let data = try gunzipIfNeeded(raw)
        guard data.count <= 4 * 1024 * 1024 else {
            throw EngineError.invalidConfig("插件包过大（>4MB）")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineError.parse("插件包不是合法 JSON")
        }
        guard (obj["schemaVersion"] as? NSNumber)?.intValue == 1 else {
            throw EngineError.invalidConfig("不支持的插件包 schemaVersion（仅 v1）")
        }
        guard let manifest = obj["manifest"] as? [String: Any],
              let code = obj["code"] as? String, !code.isEmpty else {
            throw EngineError.parse("插件包缺 manifest 或 code")
        }
        guard code.utf8.count <= 2 * 1024 * 1024 else {
            throw EngineError.invalidConfig("插件代码过大（>2MB）")
        }
        let id = manifest["id"] as? String ?? ""
        guard id.range(of: #"^[A-Za-z0-9._-]{3,80}$"#, options: .regularExpression) != nil else {
            throw EngineError.invalidConfig("manifest.id 不合法")
        }
        guard let name = manifest["name"] as? String, !name.isEmpty else {
            throw EngineError.invalidConfig("manifest.name 为空")
        }
        return (manifest, code, data)
    }

    static func preview(_ raw: Data) throws -> HGPluginPreview {
        let (manifest, code, _) = try parse(raw)
        let id = manifest["id"] as? String ?? ""
        return makePreview(manifest: manifest, code: code,
                           installedVersion: HGPluginStore.installedVersion(id: id))
    }

    static func makePreview(manifest m: [String: Any], code: String,
                            installedVersion: String?) -> HGPluginPreview {
        let network = m["network"] as? [String: Any] ?? [:]
        let origins = (network["origins"] as? [String]) ?? []
        let mediaOrigins = (network["mediaOrigins"] as? [String]) ?? []
        var caps: [String] = []
        if let c = m["capabilities"] as? [String: Any] {
            for (k, v) in c.sorted(by: { $0.key < $1.key }) {
                if (v as? Bool) == true { caps.append(k) }
                else if let sub = v as? [String: Any],
                        sub.values.contains(where: { ($0 as? Bool) == true }) { caps.append(k) }
            }
        }
        let catalog = m["catalog"] as? [String: Any] ?? [:]
        let channels = ((catalog["channels"] as? [[String: Any]]) ?? []).compactMap {
            ch -> (id: String, label: String)? in
            guard let id = ch["id"] as? String, let label = ch["label"] as? String else { return nil }
            return (id, label)
        }
        let media = m["media"] as? [String: Any] ?? [:]
        let id = m["id"] as? String ?? ""
        return HGPluginPreview(
            manifestId: id,
            name: m["name"] as? String ?? id,
            version: manifestVersion(m),
            author: m["author"] as? String ?? "",
            description: m["description"] as? String ?? "",
            origins: origins, mediaOrigins: mediaOrigins,
            capabilities: caps, channels: channels,
            codeBytes: code.utf8.count,
            hasImageDecrypt: media["imageDecrypt"] != nil,
            updateAddressState: updateAddressState(manifest: m),
            installedVersion: installedVersion)
    }

    static func manifestVersion(_ manifest: [String: Any]) -> String {
        if let text = manifest["version"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let number = manifest["version"] as? NSNumber {
            return number.stringValue
        }
        return ""
    }

    /// 更新地址声明兼容形态：
    /// `manifest.update.url`（首选）/ `updateUrl` / `updateURL` / `update_url`。
    /// 自动检查只接受 HTTPS 且无 userinfo；若声明
    /// `network.releaseOrigins`，更新地址 origin 必须在白名单内。
    static func declaredUpdateURLString(manifest: [String: Any]) -> String? {
        if let update = manifest["update"] as? [String: Any] {
            for key in ["url", "packageUrl", "downloadUrl"] {
                if let text = update[key] as? String,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        for key in ["updateUrl", "updateURL", "update_url"] {
            if let text = manifest[key] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    static func releaseOrigins(manifest: [String: Any]) -> Set<String> {
        let network = manifest["network"] as? [String: Any] ?? [:]
        return Set(((network["releaseOrigins"] as? [String]) ?? [])
            .compactMap(normalizedOrigin))
    }

    static func updateAddressState(manifest: [String: Any]) -> HGPluginUpdateAddressState {
        guard let raw = declaredUpdateURLString(manifest: manifest) else { return .none }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return .invalid }
        guard scheme == "https" else { return .insecure }
        let allowed = releaseOrigins(manifest: manifest)
        if !allowed.isEmpty, let origin = normalizedOrigin(raw),
           !allowed.contains(origin) {
            return .invalid
        }
        return .secure(host: host.lowercased())
    }

    static func declaredUpdateURL(manifest: [String: Any]) -> URL? {
        guard case .secure = updateAddressState(manifest: manifest),
              let raw = declaredUpdateURLString(manifest: manifest) else { return nil }
        return URL(string: raw)
    }

    /// origin 归一化为 scheme://host[:port]，丢弃 path/query，避免把
    /// 可能带凭证的完整地址带进预览 diff 或日志。
    static func normalizedOrigin(_ raw: String) -> String? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              let host = url.host, !host.isEmpty else { return nil }
        return "\(scheme)://\(host.lowercased())" + (url.port.map { ":\($0)" } ?? "")
    }

    static func gunzipIfNeeded(_ data: Data) throws -> Data {
        guard data.count > 18, data[0] == 0x1f, data[1] == 0x8b else { return data }
        // gzip 头 10 字节起（可能含 FEXTRA/FNAME/FCOMMENT），尾 8 字节 CRC+ISIZE。
        var offset = 10
        let flg = data[3]
        if flg & 0x04 != 0 {
            guard data.count > offset + 2 else { throw EngineError.parse("gzip 包损坏") }
            let xlen = Int(data[offset]) | (Int(data[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if flg & 0x08 != 0 { while offset < data.count, data[offset] != 0 { offset += 1 }; offset += 1 }
        if flg & 0x10 != 0 { while offset < data.count, data[offset] != 0 { offset += 1 }; offset += 1 }
        if flg & 0x02 != 0 { offset += 2 }
        guard offset < data.count - 8 else { throw EngineError.parse("gzip 包损坏") }
        let deflate = data.subdata(in: offset..<(data.count - 8))
        // Apple Compression 的 COMPRESSION_ZLIB 即 raw DEFLATE。
        let capacity = max(deflate.count * 8, 1 << 20)
        var dst = Data(count: capacity)
        let written = dst.withUnsafeMutableBytes { dstPtr -> Int in
            deflate.withUnsafeBytes { srcPtr -> Int in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, deflate.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw EngineError.parse("gzip 解压失败") }
        dst.count = written
        return dst
    }
}

/// 插件版本比较。
///
/// 规则：
/// - 去空白与可选 `v` 前缀；空版本最低，候选为空永不算升级。
/// - 数字段（`1.10.0`）逐段数值比较，缺段补 0，`1.2 == 1.2.0`。
/// - SemVer 预发布（`1.0.0-alpha.2 < 1.0.0-alpha.10 < 1.0.0`）；
///   `+build` 元数据不参与先后。
/// - 非纯数字版本走自然排序兜底（数字块按数值、文字块不区分大小写）。
enum HGPluginVersion {
    static func isNewer(candidate: String, than current: String) -> Bool {
        compare(candidate, current) == .orderedDescending
    }

    /// 映射到严格全序的规范键，保证自反性、反对称性与严格弱序传递性
    /// （消除旧实现混用 SemVer 与自然排序导致的 `1 < 1.0.0- < 1.0.0-alpha < 1` 环路）。
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = canonicalKey(lhs)
        let b = canonicalKey(rhs)
        if a < b { return .orderedAscending }
        if a > b { return .orderedDescending }
        return .orderedSame
    }

    private struct BigDigit: Comparable {
        let stripped: String // 已剥前导零，空串代表 0

        init(_ raw: Substring) {
            self.stripped = String(raw.drop(while: { $0 == "0" }))
        }

        init(_ raw: String) {
            self.stripped = String(raw.drop(while: { $0 == "0" }))
        }

        var isZero: Bool { stripped.isEmpty }

        static func < (lhs: BigDigit, rhs: BigDigit) -> Bool {
            if lhs.stripped.count != rhs.stripped.count {
                return lhs.stripped.count < rhs.stripped.count
            }
            return lhs.stripped < rhs.stripped
        }
    }

    private enum Token: Comparable {
        case number(BigDigit)
        case text(String) // 小写非数字串

        static func < (lhs: Token, rhs: Token) -> Bool {
            switch (lhs, rhs) {
            case let (.number(a), .number(b)):
                return a < b
            case (.number, .text):
                return true
            case (.text, .number):
                return false
            case let (.text(a), .text(b)):
                return a < b
            }
        }
    }

    /// 统一规范全序键：
    /// 1) `.empty` < `.textOnly`（无前导数字核心）< `.numeric(core, stage, tail)`
    /// 2) `core` 剥除尾随 0（`1.0 == 1.0.0`），使用 `BigDigit` 永不溢出 `Int.max`；
    /// 3) `stage`: 0 = SemVer 预发布（`-alpha.2`），1 = 正式版（空或 `+build`），
    ///    2 = 非 SemVer 后缀（如 `2.0a`、`1.2b`、`1.0.0-`）；
    ///    同核心下 `1.0.0-alpha < 1.0.0 < 1.0.0a`，跨核心下 `2.0a > 1.0.0`。
    private enum VersionKey: Comparable {
        case empty
        case textOnly([Token])
        case numeric(core: [BigDigit], stage: Int, tail: [Token])

        static func < (lhs: VersionKey, rhs: VersionKey) -> Bool {
            switch (lhs, rhs) {
            case (.empty, .empty):
                return false
            case (.empty, _):
                return true
            case (_, .empty):
                return false
            case let (.textOnly(a), .textOnly(b)):
                return compareTokenArrays(a, b)
            case (.textOnly, .numeric):
                return true
            case (.numeric, .textOnly):
                return false
            case let (.numeric(ac, asg, at), .numeric(bc, bsg, bt)):
                if ac != bc { return ac.lexicographicallyPrecedes(bc) }
                if asg != bsg { return asg < bsg }
                return compareTokenArrays(at, bt)
            }
        }

        private static func compareTokenArrays(_ a: [Token], _ b: [Token]) -> Bool {
            for index in 0..<min(a.count, b.count) {
                if a[index] != b[index] { return a[index] < b[index] }
            }
            return a.count < b.count
        }
    }

    private static func canonicalKey(_ raw: String) -> VersionKey {
        let text = normalize(raw)
        guard !text.isEmpty else { return .empty }

        // 扫描前导点分数字核心：digits ('.' digits)*
        var core: [BigDigit] = []
        var idx = text.startIndex
        let end = text.endIndex
        while idx < end {
            let numStart = idx
            while idx < end, text[idx].isASCII, text[idx].isNumber {
                idx = text.index(after: idx)
            }
            guard idx > numStart else { break }
            core.append(BigDigit(text[numStart..<idx]))
            // 仅当 `.` 后面紧跟 ASCII 数字时继续归入数字核心，否则把 `.` 留给后缀
            if idx < end, text[idx] == "." {
                let afterDot = text.index(after: idx)
                if afterDot < end, text[afterDot].isASCII, text[afterDot].isNumber {
                    idx = afterDot
                    continue
                }
            }
            break
        }
        guard !core.isEmpty else {
            return .textOnly(naturalTokens(text))
        }
        while core.count > 1, core.last?.isZero == true {
            core.removeLast()
        }

        let remainder = text[idx..<end]
        if remainder.isEmpty || remainder.first == "+" {
            // 正式版（+build 元数据不参与先后）
            return .numeric(core: core, stage: 1, tail: [])
        }
        if remainder.first == "-" {
            let afterDash = remainder.dropFirst()
            let withoutBuild = afterDash.split(separator: "+", maxSplits: 1,
                                               omittingEmptySubsequences: false).first ?? afterDash
            let parts = withoutBuild.split(separator: ".", omittingEmptySubsequences: false)
            if !parts.isEmpty, !parts.contains(where: \.isEmpty) {
                let preTokens: [Token] = parts.map { part in
                    if part.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        return .number(BigDigit(part))
                    }
                    return .text(part.lowercased())
                }
                return .numeric(core: core, stage: 0, tail: preTokens)
            }
        }
        return .numeric(core: core, stage: 2, tail: naturalTokens(String(remainder)))
    }

    private static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (text.hasPrefix("v") || text.hasPrefix("V")),
           text.dropFirst().first?.isNumber == true {
            text.removeFirst()
        }
        return text
    }

    private static func naturalTokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var current = ""
        var currentIsNumber: Bool?
        for character in text {
            let isNumber = character.isASCII && character.isNumber
            if let existing = currentIsNumber, existing != isNumber {
                result.append(existing ? .number(BigDigit(current)) : .text(current.lowercased()))
                current = ""
            }
            current.append(character)
            currentIsNumber = isNumber
        }
        if let currentIsNumber, !current.isEmpty {
            result.append(currentIsNumber ? .number(BigDigit(current)) : .text(current.lowercased()))
        }
        return result
    }
}

/// 更新确认预览 diff：只含版本、能力与归一化 origin，不含完整更新地址。
struct HGPluginUpdateDiff: Equatable {
    let pluginId: String
    let currentVersion: String
    let candidateVersion: String
    let addedCapabilities: [String]
    let removedCapabilities: [String]
    let addedOrigins: [String]
    let removedOrigins: [String]
    let addedMediaOrigins: [String]
    let removedMediaOrigins: [String]
    let addedChannels: [String]
    let removedChannels: [String]
    let currentUpdateHost: String?
    let candidateUpdateHost: String?
    let codeBytesDelta: Int

    var hasPermissionChanges: Bool {
        !addedCapabilities.isEmpty || !removedCapabilities.isEmpty
            || !addedOrigins.isEmpty || !removedOrigins.isEmpty
            || !addedMediaOrigins.isEmpty || !removedMediaOrigins.isEmpty
            || currentUpdateHost != candidateUpdateHost
    }

    static func make(current: HGPluginPreview,
                     candidate: HGPluginPreview) -> HGPluginUpdateDiff {
        func added(_ new: [String], _ old: [String]) -> [String] {
            Array(Set(new).subtracting(Set(old))).sorted()
        }
        func removed(_ new: [String], _ old: [String]) -> [String] {
            Array(Set(old).subtracting(Set(new))).sorted()
        }
        func origins(_ values: [String]) -> [String] {
            Array(Set(values.compactMap(HGPluginPackage.normalizedOrigin))).sorted()
        }
        func host(_ state: HGPluginUpdateAddressState) -> String? {
            if case .secure(let host) = state { return host }
            return nil
        }
        let currentOrigins = origins(current.origins)
        let candidateOrigins = origins(candidate.origins)
        let currentMedia = origins(current.mediaOrigins)
        let candidateMedia = origins(candidate.mediaOrigins)
        let currentChannels = current.channels.map(\.label)
        let candidateChannels = candidate.channels.map(\.label)
        return HGPluginUpdateDiff(
            pluginId: candidate.manifestId,
            currentVersion: current.version,
            candidateVersion: candidate.version,
            addedCapabilities: added(candidate.capabilities, current.capabilities),
            removedCapabilities: removed(candidate.capabilities, current.capabilities),
            addedOrigins: added(candidateOrigins, currentOrigins),
            removedOrigins: removed(candidateOrigins, currentOrigins),
            addedMediaOrigins: added(candidateMedia, currentMedia),
            removedMediaOrigins: removed(candidateMedia, currentMedia),
            addedChannels: added(candidateChannels, currentChannels),
            removedChannels: removed(candidateChannels, currentChannels),
            currentUpdateHost: host(current.updateAddressState),
            candidateUpdateHost: host(candidate.updateAddressState),
            codeBytesDelta: candidate.codeBytes - current.codeBytes)
    }
}

/// 插件更新本机状态（与包同目录、completeFileProtection）。
/// 不保存更新地址本身；地址只在已安装包 manifest 内。
struct HGPluginUpdateState: Codable, Equatable {
    var autoCheckEnabled: Bool = true
    var lastCheckedAt: Date?
    var lastOutcome: String?
    var pendingVersion: String?
    /// 用户暂不更新或刚回滚离开的版本：自动检查不再提示该版，
    /// 出现更高版本或用户手动检查时才重新进入确认流程。
    var ignoredVersion: String?
    /// 包替换代次：运行时缓存据此失效，避免升级/回滚后继续跑旧代码。
    var generation: Int = 0
    var lastError: String?
}

/// 插件包与按源隔离 storage 的本机存储。
///
/// 每插件三槽位（同目录、completeFileProtection）：
/// - `<id>.pkg.json` 当前版；`<id>.previous.pkg.json` 上一版/可恢复版；
/// - `<id>.pending.pkg.json` 已静态校验、等用户确认的新版（绝不自动执行）；
/// - `<id>.update.json` 自动检查开关/上次检查/忽略版本/运行时代次。
/// storage 文件独立存在，升级与回滚都不触碰；收藏/历史绑定
/// SourceConfig.id，更新流程保留原 id，因此一并保留。
enum HGPluginStore {
    private static let lock = NSLock()

    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("HGPlugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func packageURL(id: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(id).pkg.json")
    }
    private static func previousPackageURL(id: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(id).previous.pkg.json")
    }
    private static func pendingPackageURL(id: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(id).pending.pkg.json")
    }
    private static func updateStateURL(id: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(id).update.json")
    }
    static func storageURL(id: String) -> URL {
        directory.appendingPathComponent("\(id).storage.json")
    }
    static func storageURL(id: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(id).storage.json")
    }

    static func installedVersion(id: String, directory: URL? = nil) -> String? {
        version(at: packageURL(id: id, directory: directory ?? self.directory))
    }

    static func previousVersion(id: String, directory: URL? = nil) -> String? {
        version(at: previousPackageURL(id: id, directory: directory ?? self.directory))
    }

    private static func version(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let parsed = try? HGPluginPackage.parse(data) else { return nil }
        let version = HGPluginPackage.manifestVersion(parsed.manifest)
        return version.isEmpty ? nil : version
    }

    static func updateState(id: String, directory: URL? = nil) -> HGPluginUpdateState {
        lock.lock(); defer { lock.unlock() }
        return updateStateLocked(id: id, directory: directory ?? self.directory)
    }

    private static func updateStateLocked(id: String, directory: URL) -> HGPluginUpdateState {
        let url = updateStateURL(id: id, directory: directory)
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(HGPluginUpdateState.self, from: data)
        else { return HGPluginUpdateState() }
        return state
    }

    static func saveUpdateState(_ state: HGPluginUpdateState, id: String,
                                directory: URL? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        try saveUpdateStateLocked(state, id: id, directory: directory ?? self.directory)
    }

    private static func saveUpdateStateLocked(_ state: HGPluginUpdateState,
                                              id: String, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: updateStateURL(id: id, directory: directory),
                       options: [.atomic, .completeFileProtection])
    }

    static func generation(id: String, directory: URL? = nil) -> Int {
        updateState(id: id, directory: directory).generation
    }

    /// 确认安装（预览之后才调用）：事务替换当前版，旧当前版进上一版槽位。
    /// api 存 manifest id（包本体在本机文件，不存导入 URL/ticket）。
    static func install(_ raw: Data, directory: URL? = nil) throws -> SourceConfig {
        lock.lock(); defer { lock.unlock() }
        return try installLocked(raw, directory: directory ?? self.directory,
                                 expectedId: nil, requireNewerThanCurrent: false)
    }

    /// 自动更新确认安装：强制同 ID 且版本严格更高；任一步失败保留旧版。
    static func installUpdateCandidate(_ raw: Data, expectedId: String,
                                       directory: URL? = nil) throws -> SourceConfig {
        lock.lock(); defer { lock.unlock() }
        return try installLocked(raw, directory: directory ?? self.directory,
                                 expectedId: expectedId,
                                 requireNewerThanCurrent: true)
    }

    private static func installLocked(_ raw: Data, directory: URL,
                                      expectedId: String?,
                                      requireNewerThanCurrent: Bool) throws -> SourceConfig {
        // 先完整静态校验候选包；失败时当前版与上一版槽位都未动。
        let (manifest, _, decoded) = try HGPluginPackage.parse(raw)
        let id = manifest["id"] as? String ?? ""
        if let expectedId, expectedId != id {
            throw EngineError.invalidConfig("更新包与当前插件不一致，已保留旧版")
        }
        let currentURL = packageURL(id: id, directory: directory)
        let previousURL = previousPackageURL(id: id, directory: directory)
        let currentData = try? Data(contentsOf: currentURL)
        let currentParsed = currentData.flatMap { try? HGPluginPackage.parse($0) }
        let currentVersion = currentParsed.map {
            HGPluginPackage.manifestVersion($0.manifest)
        } ?? ""
        let candidateVersion = HGPluginPackage.manifestVersion(manifest)
        if requireNewerThanCurrent {
            guard currentParsed != nil else {
                throw EngineError.invalidConfig("当前插件包不可用，已保留旧版")
            }
            guard HGPluginVersion.isNewer(candidate: candidateVersion,
                                          than: currentVersion) else {
                throw EngineError.invalidConfig("更新包版本不高于当前版本，已保留旧版")
            }
        }
        if currentData == decoded {
            var state = updateStateLocked(id: id, directory: directory)
            state.pendingVersion = nil
            state.lastError = nil
            try? saveUpdateStateLocked(state, id: id, directory: directory)
            try? FileManager.default.removeItem(
                at: pendingPackageURL(id: id, directory: directory))
            return sourceConfig(manifest: manifest, id: id)
        }

        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        // 当前版损坏时不把坏包放进可恢复槽位；候选包作为修复安装。
        let previousData = currentParsed == nil ? nil : currentData
        try replacePackagesLocked(
            id: id, directory: directory,
            newCurrent: decoded, newPrevious: previousData,
            keepExistingPrevious: previousData == nil)
        var state = updateStateLocked(id: id, directory: directory)
        state.generation += 1
        state.pendingVersion = nil
        state.lastError = nil
        if currentParsed != nil,
           HGPluginVersion.compare(candidateVersion, currentVersion) == .orderedAscending {
            // 手动降级后不让自动检查立刻把刚离开的版本再推回来。
            state.ignoredVersion = currentVersion.isEmpty ? nil : currentVersion
        } else if let ignored = state.ignoredVersion,
                  HGPluginVersion.compare(candidateVersion, ignored) != .orderedAscending {
            state.ignoredVersion = nil
        }
        try saveUpdateStateLocked(state, id: id, directory: directory)
        try? FileManager.default.removeItem(
            at: pendingPackageURL(id: id, directory: directory))
        return sourceConfig(manifest: manifest, id: id)
    }

    /// 一键回滚/恢复：当前版与上一版槽位交换，数据文件不触碰。
    /// 回滚到旧版后，被离开的新版留在槽位且记为 ignored，自动检查
    /// 不会立刻再提示；再次点恢复即手动确认升回。
    static func rollback(id: String, directory: URL? = nil) throws -> SourceConfig {
        lock.lock(); defer { lock.unlock() }
        let dir = directory ?? self.directory
        let currentURL = packageURL(id: id, directory: dir)
        let previousURL = previousPackageURL(id: id, directory: dir)
        guard let currentData = try? Data(contentsOf: currentURL),
              let previousData = try? Data(contentsOf: previousURL) else {
            throw EngineError.invalidConfig("没有可回滚的上一版")
        }
        let currentParsed = try HGPluginPackage.parse(currentData)
        let previousParsed = try HGPluginPackage.parse(previousData)
        guard (currentParsed.manifest["id"] as? String) == id,
              (previousParsed.manifest["id"] as? String) == id else {
            throw EngineError.invalidConfig("上一版包与当前插件不一致，已保留当前版本")
        }
        try replacePackagesLocked(id: id, directory: dir,
                                  newCurrent: previousData,
                                  newPrevious: currentData,
                                  keepExistingPrevious: false)
        let restoredVersion = HGPluginPackage.manifestVersion(previousParsed.manifest)
        let leftVersion = HGPluginPackage.manifestVersion(currentParsed.manifest)
        var state = updateStateLocked(id: id, directory: dir)
        state.generation += 1
        state.pendingVersion = nil
        state.lastError = nil
        state.lastOutcome = "rolledBack"
        if HGPluginVersion.compare(restoredVersion, leftVersion) == .orderedAscending {
            state.ignoredVersion = leftVersion.isEmpty ? nil : leftVersion
        } else if let ignored = state.ignoredVersion,
                  HGPluginVersion.compare(restoredVersion, ignored) != .orderedAscending {
            state.ignoredVersion = nil
        }
        try saveUpdateStateLocked(state, id: id, directory: dir)
        try? FileManager.default.removeItem(at: pendingPackageURL(id: id, directory: dir))
        return sourceConfig(manifest: previousParsed.manifest, id: id)
    }

    /// 保存已校验的待确认候选包；只落 pending 槽位，不替换当前版。
    @discardableResult
    static func savePendingCandidate(_ raw: Data, expectedId: String,
                                     directory: URL? = nil) throws -> HGPluginUpdateDiff {
        lock.lock(); defer { lock.unlock() }
        let dir = directory ?? self.directory
        let diff = try validatedUpdateDiffLocked(raw, expectedId: expectedId, directory: dir)
        let (_, _, decoded) = try HGPluginPackage.parse(raw)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try decoded.write(to: pendingPackageURL(id: expectedId, directory: dir),
                          options: [.atomic, .completeFileProtection])
        var state = updateStateLocked(id: expectedId, directory: dir)
        state.pendingVersion = diff.candidateVersion
        state.lastOutcome = "updateAvailable"
        state.lastError = nil
        try saveUpdateStateLocked(state, id: expectedId, directory: dir)
        return diff
    }

    static func pendingCandidateData(id: String, directory: URL? = nil) -> Data? {
        try? Data(contentsOf: pendingPackageURL(
            id: id, directory: directory ?? self.directory))
    }

    static func pendingUpdateDiff(id: String,
                                  directory: URL? = nil) throws -> HGPluginUpdateDiff? {
        lock.lock(); defer { lock.unlock() }
        let dir = directory ?? self.directory
        guard let data = try? Data(contentsOf: pendingPackageURL(id: id, directory: dir))
        else { return nil }
        do {
            return try validatedUpdateDiffLocked(data, expectedId: id, directory: dir)
        } catch {
            // 当前版已变化或候选包损坏：清掉过期 pending，当前版不受影响。
            try? FileManager.default.removeItem(at: pendingPackageURL(id: id, directory: dir))
            var state = updateStateLocked(id: id, directory: dir)
            state.pendingVersion = nil
            try? saveUpdateStateLocked(state, id: id, directory: dir)
            return nil
        }
    }

    static func clearPendingCandidate(id: String, ignoredVersion: String? = nil,
                                      directory: URL? = nil) {
        lock.lock(); defer { lock.unlock() }
        let dir = directory ?? self.directory
        try? FileManager.default.removeItem(at: pendingPackageURL(id: id, directory: dir))
        var state = updateStateLocked(id: id, directory: dir)
        state.pendingVersion = nil
        if let ignoredVersion { state.ignoredVersion = ignoredVersion }
        try? saveUpdateStateLocked(state, id: id, directory: dir)
    }

    private static func validatedUpdateDiffLocked(
        _ raw: Data, expectedId: String, directory: URL) throws -> HGPluginUpdateDiff {
        let currentData = try Data(contentsOf: packageURL(id: expectedId, directory: directory))
        let currentParsed = try HGPluginPackage.parse(currentData)
        let candidateParsed = try HGPluginPackage.parse(raw)
        let candidateId = candidateParsed.manifest["id"] as? String ?? ""
        guard candidateId == expectedId else {
            throw EngineError.invalidConfig("更新包与当前插件不一致，已保留旧版")
        }
        let currentVersion = HGPluginPackage.manifestVersion(currentParsed.manifest)
        let candidateVersion = HGPluginPackage.manifestVersion(candidateParsed.manifest)
        guard HGPluginVersion.isNewer(candidate: candidateVersion, than: currentVersion)
        else {
            throw EngineError.invalidConfig("更新包版本不高于当前版本，已保留旧版")
        }
        let current = HGPluginPackage.makePreview(
            manifest: currentParsed.manifest, code: currentParsed.code,
            installedVersion: currentVersion)
        let candidate = HGPluginPackage.makePreview(
            manifest: candidateParsed.manifest, code: candidateParsed.code,
            installedVersion: currentVersion)
        return HGPluginUpdateDiff.make(current: current, candidate: candidate)
    }

    private static func sourceConfig(manifest: [String: Any], id: String) -> SourceConfig {
        SourceConfig(name: manifest["name"] as? String ?? id,
                     kind: .hgPlugin, api: id,
                     siteKey: "hg:\(id)")
    }

    /// 两槽位事务替换：先写 staging 并复验，再替换；失败恢复原两槽位。
    private static func replacePackagesLocked(
        id: String, directory: URL, newCurrent: Data, newPrevious: Data?,
        keepExistingPrevious: Bool) throws {
        let fm = FileManager.default
        let currentURL = packageURL(id: id, directory: directory)
        let previousURL = previousPackageURL(id: id, directory: directory)
        let token = UUID().uuidString
        let currentStaging = directory.appendingPathComponent(".\(id).\(token).current.tmp")
        let previousStaging = directory.appendingPathComponent(".\(id).\(token).previous.tmp")
        let currentBackup = directory.appendingPathComponent(".\(id).\(token).current.bak")
        let previousBackup = directory.appendingPathComponent(".\(id).\(token).previous.bak")
        defer {
            for url in [currentStaging, previousStaging, currentBackup, previousBackup] {
                try? fm.removeItem(at: url)
            }
        }
        _ = try HGPluginPackage.parse(newCurrent)
        if let newPrevious { _ = try HGPluginPackage.parse(newPrevious) }
        try newCurrent.write(to: currentStaging,
                             options: [.atomic, .completeFileProtection])
        if let newPrevious {
            try newPrevious.write(to: previousStaging,
                                  options: [.atomic, .completeFileProtection])
        }
        let hadCurrent = fm.fileExists(atPath: currentURL.path)
        let hadPrevious = fm.fileExists(atPath: previousURL.path)
        if hadCurrent { try fm.copyItem(at: currentURL, to: currentBackup) }
        if hadPrevious { try fm.copyItem(at: previousURL, to: previousBackup) }
        do {
            if let _ = newPrevious {
                try replaceFileLocked(staging: previousStaging, destination: previousURL)
            } else if !keepExistingPrevious, hadPrevious {
                try fm.removeItem(at: previousURL)
            }
            try replaceFileLocked(staging: currentStaging, destination: currentURL)
            _ = try HGPluginPackage.parse(Data(contentsOf: currentURL))
            if fm.fileExists(atPath: previousURL.path) {
                _ = try HGPluginPackage.parse(Data(contentsOf: previousURL))
            }
        } catch {
            restoreFileLocked(backup: hadCurrent ? currentBackup : nil,
                              destination: currentURL)
            restoreFileLocked(backup: hadPrevious ? previousBackup : nil,
                              destination: previousURL)
            throw error
        }
    }

    private static func replaceFileLocked(staging: URL, destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging,
                                     backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
    }

    private static func restoreFileLocked(backup: URL?, destination: URL) {
        let fm = FileManager.default
        if let backup, fm.fileExists(atPath: backup.path) {
            let staging = destination.appendingPathExtension("restore-\(UUID().uuidString)")
            if (try? fm.copyItem(at: backup, to: staging)) != nil {
                try? replaceFileLocked(staging: staging, destination: destination)
            }
            try? fm.removeItem(at: staging)
        } else {
            try? fm.removeItem(at: destination)
        }
    }

    static func load(id: String, directory: URL? = nil) throws -> (manifest: [String: Any], code: String) {
        guard let data = try? Data(contentsOf: packageURL(
            id: id, directory: directory ?? self.directory)) else {
            throw EngineError.invalidConfig("插件包文件不存在，请重新导入")
        }
        let parsed = try HGPluginPackage.parse(data)
        return (parsed.manifest, parsed.code)
    }

    /// 媒体域名策略（供海报管线校验存量封面 URL，防旧数据绕白名单）。
    static func mediaPolicy(id: String) -> HGPluginMediaPolicy? {
        guard let (manifest, _) = try? load(id: id) else { return nil }
        return HGPluginMediaPolicy(manifest: manifest)
    }

    /// 封面解密声明（供海报管线按插件 id 查询）。
    static func imageDecrypt(id: String)
        -> (key: Data, iv: Data, headers: [String: String])? {
        guard let (manifest, _) = try? load(id: id),
              let media = manifest["media"] as? [String: Any],
              let dec = media["imageDecrypt"] as? [String: Any],
              (dec["algorithm"] as? String) == "aes-128-cbc",
              let keyText = dec["key"] as? String,
              let ivText = dec["iv"] as? String else { return nil }
        let key = (dec["keyEncoding"] as? String) == "base64"
            ? Data(base64Encoded: keyText) : Data(keyText.utf8)
        let iv = (dec["ivEncoding"] as? String) == "base64"
            ? Data(base64Encoded: ivText) : Data(ivText.utf8)
        guard let key, key.count == 16, let iv, iv.count == 16 else { return nil }
        let headers = (media["imageHeaders"] as? [String: String]) ?? [:]
        return (key, iv, headers)
    }

    /// AES-128-CBC + PKCS7 解密（封面）。失败返回 nil，调用方回落原图。
    static func aes128CBCDecrypt(_ data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                dataPtr.baseAddress, data.count,
                                outPtr.baseAddress, data.count + kCCBlockSizeAES128, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out
    }
}

/// 按源隔离的键值存储：每次 set 同步落盘（会话序号防重放要求可靠持久化）。
final class HGPluginStorage {
    /// 宿主保存的登录 token 键（登录/注册返回后写入，注入 host.auth.token；
    /// 与插件自存 token 并存，重启后仍有效，退出登录时清除）。
    static let hostTokenKey = "__hg_host_token"
    static let hostUserKey = "__hg_host_user"
    private let url: URL
    private var map: [String: String]
    private let lock = NSLock()

    init(id: String, directory: URL? = nil) {
        url = directory.map { HGPluginStore.storageURL(id: id, directory: $0) }
            ?? HGPluginStore.storageURL(id: id)
        map = [:]
        reloadLocked()
    }

    private func reloadLocked() {
        // 升级/回滚会新建运行时；旧运行时也可能仍在收尾。每次读写先以
        // 磁盘为准，避免任一实例用内存旧快照覆盖账号态或插件 storage。
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            map = obj
        }
    }

    func get(_ key: String) -> String {
        lock.lock(); defer { lock.unlock() }
        reloadLocked()
        return map[key] ?? ""
    }

    func set(_ key: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        reloadLocked()
        if let value { map[key] = value } else { map.removeValue(forKey: key) }
        if let data = try? JSONSerialization.data(withJSONObject: map) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
}

// MARK: - 媒体域名策略

/// 插件返回的封面/播放 URL 与 host.fetch 共用的域名策略：
/// host.fetch 只允许 manifest `network.origins` + `network.mediaOrigins`
/// 精确声明的 origin（scheme+host+非默认端口）。封面/播放另有一条
/// CDN 轮换通道：上游媒体 CDN 会换注册域（声明 pic.a.com、实际
/// pic.b.cn），精确白名单必然误杀且插件无更新地址时无从刷新；故
/// mediaOrigins 独有（不在 origins 里）的首标签（pic / yd-*-hls 等）
/// 允许出现在任意 https 公网注册域下。任意未声明域、私网/局域网/
/// 保留地址（含混淆形态）、userinfo 即使被声明也一律拒绝，防插件
/// 借封面零点击或播放地址打本机代理与内网服务。
/// 注意：公网域名 DNS 解析到私网（rebinding）不在同步校验能力内；
/// 首标签通道的残留风险是攻击者注册同首标签域名承接封面请求，
/// 封面走无 cookie 的 ephemeral session 且不带账号头。
struct HGPluginMediaPolicy: Equatable {
    let allowedOrigins: Set<String>
    /// mediaOrigins 独有 host 的首标签集合（CDN 轮换通道）。
    let mediaOnlyLabels: Set<String>

    init(manifest: [String: Any]) {
        let network = manifest["network"] as? [String: Any] ?? [:]
        let origins = (network["origins"] as? [String]) ?? []
        let mediaOrigins = (network["mediaOrigins"] as? [String]) ?? []
        self.init(declaredOrigins: origins + mediaOrigins,
                  fetchOrigins: origins, mediaOrigins: mediaOrigins)
    }

    init(declaredOrigins: [String]) {
        self.init(declaredOrigins: declaredOrigins,
                  fetchOrigins: declaredOrigins, mediaOrigins: [])
    }

    private init(declaredOrigins: [String], fetchOrigins: [String],
                 mediaOrigins: [String]) {
        allowedOrigins = Set(declaredOrigins.compactMap(Self.declaredOriginKey))
        let fetchHosts = Set(fetchOrigins.compactMap(Self.declaredHost))
        var labels: Set<String> = []
        for raw in mediaOrigins {
            guard let host = Self.declaredHost(raw),
                  !fetchHosts.contains(host) else { continue }
            let parts = host.split(separator: ".")
            // 只认三段以上 host 的首标签（pic.x.cn），裸注册域不进通道。
            if parts.count >= 3 { labels.insert(String(parts[0])) }
        }
        mediaOnlyLabels = labels
    }

    private static func declaredHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") { text = "https:" + text }
        else if !text.contains("://") { text = "https://" + text }
        guard let host = URL(string: text)?.host, !host.isEmpty else { return nil }
        return normalizeHost(host)
    }

    /// 声明形态容错：裸 host / 协议相对按 https 理解，其余须带 scheme。
    private static func declaredOriginKey(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") { text = "https:" + text }
        else if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text) else { return nil }
        return originKey(of: url)
    }

    private static func originKey(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        let normalizedHost = normalizeHost(host)
        var key = "\(scheme)://\(normalizedHost)"
        if let port = url.port,
           !(scheme == "https" && port == 443),
           !(scheme == "http" && port == 80) {
            key += ":\(port)"
        }
        return key
    }

    private static func normalizeHost(_ host: String) -> String {
        var h = host.lowercased()
        if h.hasPrefix("[") && h.hasSuffix("]") {
            h = String(h.dropFirst().dropLast())
        }
        while h.hasSuffix(".") { h = String(h.dropLast()) }
        return h
    }

    func isAllowed(_ url: URL) -> Bool {
        rejectionReason(url) == nil
    }

    private func rejectionReason(_ url: URL) -> String? {
        let host = url.host ?? ""
        let reason: String?
        if url.user != nil || url.password != nil {
            reason = "userinfo"
        } else if host.isEmpty {
            reason = "no-host"
        } else if Self.isPrivateOrLocalHost(host) {
            reason = "private-or-local"
        } else if let key = Self.originKey(of: url) {
            reason = allowedOrigins.contains(key) ? nil : "not-declared"
        } else {
            reason = "bad-scheme"
        }
        if let reason {
            Self.logRejection(scheme: url.scheme ?? "?", host: host,
                              port: url.port, reason: reason)
        }
        return reason
    }

    /// 拒绝日志只记 scheme/host/port/原因，绝不记完整 URL 与参数；
    /// 同一 host+原因每进程只记一次，防列表渲染刷屏。
    private static let rejectionLock = NSLock()
    private static var loggedRejections: Set<String> = []

    private static func logRejection(scheme: String, host: String,
                                     port: Int?, reason: String) {
        let key = "\(scheme)://\(host.lowercased()):\(port ?? 0)|\(reason)"
        rejectionLock.lock()
        let first = loggedRejections.insert(key).inserted
        rejectionLock.unlock()
        guard first else { return }
        AppLogger.shared.log(
            "PLUGIN",
            "媒体域名拒绝 scheme=\(scheme) host=\(host.lowercased())"
                + (port.map { " port=\($0)" } ?? "") + " reason=\(reason)")
    }

    /// 封面/播放校验：精确声明，或 CDN 轮换通道（https + 公网 +
    /// 首标签属于 mediaOrigins 独有标签 + 三段以上 host + 默认端口）。
    func isAllowedMedia(_ url: URL) -> Bool {
        // 精确声明命中不记日志；未命中再走轮换通道，仍不合规才记拒绝。
        if let key = Self.originKey(of: url),
           allowedOrigins.contains(key),
           url.user == nil, url.password == nil,
           !Self.isPrivateOrLocalHost(url.host ?? "") {
            return true
        }
        let host = Self.normalizeHost(url.host ?? "")
        let parts = host.split(separator: ".")
        if url.scheme?.lowercased() == "https",
           url.user == nil, url.password == nil,
           url.port == nil || url.port == 443,
           parts.count >= 3,
           mediaOnlyLabels.contains(String(parts[0])),
           !Self.isPrivateOrLocalHost(host) {
            Self.logRejection(scheme: "https", host: host, port: url.port,
                              reason: "cdn-rotation-allowed")
            return true
        }
        _ = rejectionReason(url)
        return false
    }

    /// 校验插件返回的封面/播放 URL 字符串；协议相对升级 https。
    /// 不合规返回 nil（封面降级占位、播放换候选/报错），绝不原样外发。
    func validatedURLString(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              !text.contains("\\"),
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return nil }
        let normalized = text.hasPrefix("//") ? "https:" + text : text
        guard let url = URL(string: normalized), isAllowedMedia(url) else { return nil }
        return normalized
    }

    /// 本机/局域网/保留地址判定（含 inet_aton 整数/八进制/十六进制
    /// 混淆形态与 IPv6 环回/ULA/链路本地/映射地址）。
    static func isPrivateOrLocalHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        if host.isEmpty { return true }
        if host == "localhost" || host.hasSuffix(".localhost")
            || host.hasSuffix(".local") || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa") {
            return true
        }
        if host.contains(":") { return isPrivateIPv6(host) }
        if let ipv4 = parseIPv4(host) { return isPrivateIPv4(ipv4) }
        // 无点单标签主机名只可能靠内网 DNS/mDNS 解析，按本机处理。
        return !host.contains(".")
    }

    private static func isPrivateIPv4(_ value: UInt32) -> Bool {
        let a = value >> 24
        let b = (value >> 16) & 0xff
        let c = (value >> 8) & 0xff
        switch a {
        case 0, 10, 127: return true                                    // 本网/私网/环回
        case 100: return b >= 64 && b <= 127                            // CGNAT（含 Tailscale）
        case 169: return b == 254                                       // 链路本地/云元数据
        case 172: return b >= 16 && b <= 31                             // 私网
        case 192:
            return b == 168                                             // 私网 192.168.0.0/16
                || (b == 0 && (c == 0 || c == 2))                       // IETF 192.0.0.0/24 + TEST-NET-1 192.0.2.0/24
                || (b == 88 && c == 99)                                 // 6to4 任播 192.88.99.0/24 (RFC 7526)
        case 198:
            return b == 18 || b == 19                                   // 基准测试 198.18.0.0/15
                || (b == 51 && c == 100)                                // TEST-NET-2 198.51.100.0/24
        case 203: return b == 0 && c == 113                             // TEST-NET-3 203.0.113.0/24
        case 224...255: return true                                     // 组播/保留/广播
        default: return false
        }
    }

    /// inet_aton 语义解析：1–4 段，段可十进制/0x 十六进制/0 前缀八进制，
    /// 末段编码剩余字节（如 127.1、2130706433、0x7f000001）。
    private static func parseIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        for part in parts {
            guard !part.isEmpty else { return nil }
            let value: UInt64?
            if part.hasPrefix("0x") || part.hasPrefix("0X") {
                value = UInt64(part.dropFirst(2), radix: 16)
            } else if part.count > 1, part.hasPrefix("0") {
                value = UInt64(part, radix: 8)
            } else if part.allSatisfy({ $0.isNumber }) {
                value = UInt64(part, radix: 10)
            } else {
                value = nil
            }
            guard let value else { return nil }
            values.append(value)
        }
        for value in values.dropLast() where value > 0xff { return nil }
        let lastBits = 8 * (5 - values.count)
        guard values[values.count - 1] < (UInt64(1) << lastBits) else { return nil }
        var result: UInt32 = 0
        for (index, value) in values.dropLast().enumerated() {
            result |= UInt32(value) << (24 - 8 * index)
        }
        result |= UInt32(values[values.count - 1])
        return result
    }

    /// 规范 16 字节 IPv6 非公网判定（RFC 6890）：经 POSIX inet_pton 归一
    /// 所有语法变体（展开环回 0:0:0:0:0:0:0:1、前导零 0000::1、IPv4 映射
    /// 0:0:0:0:0:ffff:7f00:1、zone ID fe80::1%en0 等），解析失败保守拒绝。
    private static func isPrivateIPv6(_ host: String) -> Bool {
        let clean = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        let ok = clean.withCString { cstr in
            inet_pton(AF_INET6, cstr, &addr)
        }
        guard ok == 1 else {
            return true // 含冒号但非合法 IPv6 字面量：保守拒绝
        }
        let b: [UInt8] = withUnsafeBytes(of: &addr) { Array($0) }
        guard b.count == 16 else { return true }

        func ipv4At(_ offset: Int) -> UInt32 {
            (UInt32(b[offset]) << 24)
                | (UInt32(b[offset + 1]) << 16)
                | (UInt32(b[offset + 2]) << 8)
                | UInt32(b[offset + 3])
        }
        func allZero(_ range: Range<Int>) -> Bool {
            for i in range where b[i] != 0 { return false }
            return true
        }

        // :: (未指定) 与 ::1 (环回)
        if allZero(0..<15) && (b[15] == 0 || b[15] == 1) { return true }
        // ::ffff:0:0/96 (IPv4 映射)
        if allZero(0..<10) && b[10] == 0xff && b[11] == 0xff {
            return isPrivateIPv4(ipv4At(12))
        }
        // ::ffff:0:0:0/96 (RFC 2765 IPv4 转换)
        if allZero(0..<8) && b[8] == 0xff && b[9] == 0xff && b[10] == 0 && b[11] == 0 {
            return isPrivateIPv4(ipv4At(12))
        }
        // ::/96 (废弃 IPv4 兼容)
        if allZero(0..<12) {
            return isPrivateIPv4(ipv4At(12))
        }
        // 64:ff9b::/96 (NAT64 知名) 与 64:ff9b:1::/48 (NAT64 本地使用)
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b {
            if allZero(4..<12) || (b[4] == 0x00 && b[5] == 0x01) { return true }
        }
        // 100::/64 (RFC 6666 丢弃前缀)
        if b[0] == 0x01 && b[1] == 0x00 && allZero(2..<8) { return true }
        // 2001:db8::/32 (文档)、2001::/32 (Teredo)、2001:2::/48 (基准测试)
        if b[0] == 0x20 && b[1] == 0x01 {
            if (b[2] == 0x0d && b[3] == 0xb8)
                || (b[2] == 0x00 && b[3] == 0x00)
                || (b[2] == 0x00 && b[3] == 0x02 && b[4] == 0x00 && b[5] == 0x00) {
                return true
            }
        }
        // 2002::/16 (6to4 内嵌私网 IPv4)
        if b[0] == 0x20 && b[1] == 0x02 {
            if isPrivateIPv4(ipv4At(2)) { return true }
        }
        // fc00::/7 (ULA 唯一本地地址)
        if (b[0] & 0xfe) == 0xfc { return true }
        // fe80::/10 (链路本地) 与 fec0::/10 (废弃站点本地)
        if b[0] == 0xfe && ((b[1] & 0xc0) == 0x80 || (b[1] & 0xc0) == 0xc0) { return true }
        // ff00::/8 (组播)
        if b[0] == 0xff { return true }
        return false
    }
}

/// 插件封面专用重定向守卫：逐跳校验目标仍合规（精确声明或
/// CDN 轮换通道），防声明域名 302 跳本机/内网（零点击外发）。
final class HGPluginCoverRedirectGuard: NSObject, URLSessionTaskDelegate {
    private let policy: HGPluginMediaPolicy
    init(policy: HGPluginMediaPolicy) { self.policy = policy }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, policy.isAllowedMedia(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

// MARK: - 宿主原语

/// 同步 fetch：origin 白名单（含重定向逐跳校验）+ 响应体上限。
final class HGHostFetch: NSObject, URLSessionTaskDelegate {
    let policy: HGPluginMediaPolicy
    private lazy var session = URLSession(configuration: .ephemeral,
                                          delegate: self, delegateQueue: nil)

    init(manifest: [String: Any]) {
        policy = HGPluginMediaPolicy(manifest: manifest)
        super.init()
    }

    func isAllowed(_ url: URL) -> Bool {
        policy.isAllowed(url)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 重定向目标不在白名单则拒绝跟随（防借插件跳私网/任意域）。
        if let url = request.url, isAllowed(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    /// 入参/出参均为 JSON 字符串（JS 桥）。失败抛错由 JS 侧转异常。
    func fetchJSON(_ reqJSON: String) throws -> String {
        guard let req = try? JSONSerialization.jsonObject(
                with: Data(reqJSON.utf8)) as? [String: Any],
              let urlText = req["url"] as? String,
              let url = URL(string: urlText) else {
            throw EngineError.invalidConfig("host.fetch url 不合法")
        }
        guard isAllowed(url) else {
            throw EngineError.invalidConfig("host.fetch origin 不在 manifest 白名单：\(url.host ?? "?")")
        }
        var request = URLRequest(url: url)
        request.httpMethod = (req["method"] as? String) ?? "GET"
        let timeoutMs = min(max((req["timeoutMs"] as? NSNumber)?.doubleValue ?? 10000, 500), 10000)
        request.timeoutInterval = timeoutMs / 1000
        if let headers = req["headers"] as? [String: String] {
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        }
        if let body = req["body"] as? String { request.httpBody = Data(body.utf8) }

        let semaphore = DispatchSemaphore(value: 0)
        var resultData: Data?
        var resultResponse: URLResponse?
        var resultError: Error?
        let task = session.dataTask(with: request) { data, response, error in
            resultData = data; resultResponse = response; resultError = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeoutMs / 1000 + 5) == .timedOut {
            task.cancel()
            throw EngineError.network("host.fetch 超时")
        }
        if let resultError {
            // 网络层失败按 {ok:false,status:0} 回给插件（其重试/选线逻辑依赖此形状）。
            let obj: [String: Any] = ["ok": false, "status": 0, "text": "",
                                      "error": resultError.localizedDescription]
            return Self.jsonString(obj)
        }
        let status = (resultResponse as? HTTPURLResponse)?.statusCode ?? 0
        let data = resultData ?? Data()
        guard data.count <= 8 * 1024 * 1024 else {
            throw EngineError.network("host.fetch 响应体过大")
        }
        var headers: [String: String] = [:]
        if let http = resultResponse as? HTTPURLResponse {
            for (k, v) in http.allHeaderFields {
                headers[String(describing: k)] = String(describing: v)
            }
        }
        return Self.jsonString([
            "ok": (200...299).contains(status), "status": status,
            "text": String(data: data, encoding: .utf8) ?? "",
            "headers": headers,
        ])
    }

    static func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// crypto 原语：ECDH P-256 + HKDF-SHA256 派生、AES-256-GCM、Base64。
/// 语义按插件用法 clean-room 实现：create 返回 {handle, publicKeyB64Url}
/// （未压缩点 65 字节）；derive(handle, serverPubB64Url, saltB64Url, infos)
/// 返回每个 info 一把 32 字节密钥的 Base64 数组；GCM 密文为 cipher||tag。
final class HGHostCrypto {
    private var keys: [String: P256.KeyAgreement.PrivateKey] = [:]
    private var counter = 0
    private let lock = NSLock()

    static func b64urlDecode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
    static func b64urlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func callJSON(op: String, argsJSON: String) throws -> String {
        let args = (try? JSONSerialization.jsonObject(
            with: Data(argsJSON.utf8)) as? [String: Any]) ?? [:]
        switch op {
        case "ecdhP256Create":
            let key = P256.KeyAgreement.PrivateKey()
            lock.lock(); counter += 1; let handle = "k\(counter)"
            keys[handle] = key; lock.unlock()
            return HGHostFetch.jsonString([
                "handle": handle,
                "publicKeyB64Url": Self.b64urlEncode(Data([0x04]) + key.publicKey.rawRepresentation),
            ])
        case "ecdhP256Derive":
            guard let handle = args["handle"] as? String,
                  let serverPub = args["serverPub"] as? String,
                  let pubData = Self.b64urlDecode(serverPub),
                  let salt = Self.b64urlDecode(args["salt"] as? String ?? ""),
                  let infos = args["infos"] as? [String] else {
                throw EngineError.invalidConfig("ecdhP256Derive 参数不合法")
            }
            lock.lock(); let key = keys[handle]; lock.unlock()
            guard let key else { throw EngineError.invalidConfig("ecdh handle 已失效") }
            let peerRaw = pubData.count == 65 && pubData.first == 0x04
                ? pubData.dropFirst() : pubData[...]
            let peer = try P256.KeyAgreement.PublicKey(rawRepresentation: Data(peerRaw))
            let secret = try key.sharedSecretFromKeyAgreement(with: peer)
            let derived = infos.map { info in
                secret.hkdfDerivedSymmetricKey(
                    using: SHA256.self, salt: salt,
                    sharedInfo: Data(info.utf8), outputByteCount: 32)
                    .withUnsafeBytes { Data($0).base64EncodedString() }
            }
            return HGHostFetch.jsonString(derived)
        case "aes256GcmEncrypt":
            guard let keyData = Self.b64urlDecode(args["keyB64"] as? String ?? ""),
                  let nonceData = Self.b64urlDecode(args["nonceB64"] as? String ?? ""),
                  let plaintext = args["plaintextUtf8"] as? String else {
                throw EngineError.invalidConfig("aes256GcmEncrypt 参数不合法")
            }
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let aad = (args["aadUtf8"] as? String).map { Data($0.utf8) }
            let sealed = try AES.GCM.seal(Data(plaintext.utf8),
                                          using: SymmetricKey(data: keyData),
                                          nonce: nonce, authenticating: aad ?? Data())
            return HGHostFetch.jsonString([
                "ciphertextB64Url": Self.b64urlEncode(sealed.ciphertext + sealed.tag),
            ])
        case "aes256GcmDecrypt":
            guard let keyData = Self.b64urlDecode(args["keyB64"] as? String ?? ""),
                  let nonceData = Self.b64urlDecode(args["nonceB64"] as? String ?? ""),
                  let raw = Self.b64urlDecode(args["ciphertextB64Url"] as? String ?? ""),
                  raw.count > 16 else {
                throw EngineError.invalidConfig("aes256GcmDecrypt 参数不合法")
            }
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(
                nonce: nonce, ciphertext: raw.dropLast(16), tag: raw.suffix(16))
            let aad = (args["aadUtf8"] as? String).map { Data($0.utf8) }
            let plain = try AES.GCM.open(box, using: SymmetricKey(data: keyData),
                                         authenticating: aad ?? Data())
            return HGHostFetch.jsonString([
                "plaintextUtf8": String(data: plain, encoding: .utf8) ?? "",
            ])
        case "base64Encode":
            let text = args["text"] as? String ?? ""
            return HGHostFetch.jsonString(["b64": Data(text.utf8).base64EncodedString()])
        case "base64Decode":
            let data = Self.b64urlDecode(args["b64"] as? String ?? "") ?? Data()
            return HGHostFetch.jsonString([
                "text": String(data: data, encoding: .utf8) ?? "",
            ])
        default:
            throw EngineError.invalidConfig("未知 crypto 原语 \(op)")
        }
    }
}

// MARK: - 隔离运行时

/// 单个插件的隔离运行时：独立 JSContext、串行队列、调用超时弃上下文。
final class HGPluginRuntime {
    let pluginId: String
    private let manifest: [String: Any]
    private let code: String
    private let storage: HGPluginStorage
    private let fetcher: HGHostFetch
    private let crypto = HGHostCrypto()
    private let queue: DispatchQueue
    private var context: JSContext?
    private var initialized = false

    init(id: String, directory: URL? = nil) throws {
        pluginId = id
        let loaded = try HGPluginStore.load(id: id, directory: directory)
        manifest = loaded.manifest
        code = loaded.code
        storage = HGPluginStorage(id: id, directory: directory)
        fetcher = HGHostFetch(manifest: loaded.manifest)
        queue = DispatchQueue(label: "app.marcomovie.hgplugin.\(id)")
    }

    var manifestName: String { manifest["name"] as? String ?? pluginId }
    var manifestDict: [String: Any] { manifest }
    var mediaPolicy: HGPluginMediaPolicy { fetcher.policy }
    var pluginStorage: HGPluginStorage { storage }
    var channels: [(id: String, label: String)] {
        let catalog = manifest["catalog"] as? [String: Any] ?? [:]
        return ((catalog["channels"] as? [[String: Any]]) ?? []).compactMap {
            guard let id = $0["id"] as? String, let label = $0["label"] as? String
            else { return nil }
            return (id, label)
        }
    }

    /// 同步调用插件方法（在串行队列执行，超时弃上下文并抛错）。
    /// 返回 JSON 字符串。init 首次选线探测耗时长，给足预算。
    func call(method: String, input: [String: Any], timeout: TimeInterval = 45) throws -> String {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<String, Error> = .failure(EngineError.network("插件调用未完成"))
        queue.async { [self] in
            outcome = Result { try callLocked(method: method, input: input) }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            // 上下文可能仍在跑（fetch 有自身超时上限，终会退出）；弃之重建，
            // 避免死循环插件拖死后续调用。storage 落盘不受影响。
            queue.async { [self] in context = nil; initialized = false }
            throw EngineError.network("插件 \(method) 调用超时（\(Int(timeout))s），已隔离重建")
        }
        return try outcome.get()
    }

    private func callLocked(method: String, input: [String: Any]) throws -> String {
        let ctx = try ensureContext()
        if method != "init", !initialized,
           ctx.evaluateScript("typeof __hgPlugin.init")?.toString() == "function" {
            // 首次选线探测（init 内部逐线 probe 并缓存路由到 storage）。
            _ = try invoke(ctx, method: "init", input: [:])
            initialized = true
        }
        return try invoke(ctx, method: method, input: input)
    }

    private func invoke(_ ctx: JSContext, method: String, input: [String: Any]) throws -> String {
        let inputJSON = HGHostFetch.jsonString(input)
        ctx.setObject(inputJSON, forKeyedSubscript: "__hgInputJSON" as NSString)
        let script = """
        (function(){ try {
          var fn = __hgPlugin[\(Self.jsStringLiteral(method))];
          if (typeof fn !== 'function') return JSON.stringify({__hgError:'插件未实现方法 \(method)'});
          var r = fn(JSON.parse(__hgInputJSON));
          return JSON.stringify(r === undefined ? null : r);
        } catch (e) {
          return JSON.stringify({__hgError: String((e && e.message) || e)});
        } })()
        """
        guard let value = ctx.evaluateScript(script), let text = value.toString() else {
            throw EngineError.parse("插件 \(method) 无返回")
        }
        if let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           let message = obj["__hgError"] as? String {
            throw EngineError.network(message)
        }
        return text
    }

    private static func jsStringLiteral(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data()
        let array = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }

    private func ensureContext() throws -> JSContext {
        if let context { return context }
        guard let ctx = JSContext() else {
            throw EngineError.network("JSContext 创建失败")
        }
        ctx.exceptionHandler = { _, exception in
            AppLogger.shared.log("PLUGIN", "JS 异常：\(exception?.toString() ?? "?")")
        }
        // 原生桥：JSON 字符串进出，避免 JSValue 字典桥接的隐式转换坑。
        let fetchBlock: @convention(block) (String) -> String = { [fetcher] reqJSON in
            do { return try fetcher.fetchJSON(reqJSON) }
            catch {
                return HGHostFetch.jsonString(
                    ["__hgThrow": (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription])
            }
        }
        let storageGetBlock: @convention(block) (String) -> String = { [storage] key in
            storage.get(key)
        }
        let storageSetBlock: @convention(block) (String, String?) -> Void = { [storage] key, value in
            storage.set(key, value)
        }
        let cryptoBlock: @convention(block) (String, String) -> String = { [crypto] op, argsJSON in
            do { return try crypto.callJSON(op: op, argsJSON: argsJSON) }
            catch {
                return HGHostFetch.jsonString(
                    ["__hgThrow": (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription])
            }
        }
        ctx.setObject(fetchBlock, forKeyedSubscript: "__hgFetch" as NSString)
        ctx.setObject(storageGetBlock, forKeyedSubscript: "__hgStorageGet" as NSString)
        ctx.setObject(storageSetBlock, forKeyedSubscript: "__hgStorageSet" as NSString)
        ctx.setObject(cryptoBlock, forKeyedSubscript: "__hgCrypto" as NSString)
        // 宿主原语垫片（clean-room 语义实现）。
        ctx.evaluateScript("""
        var host = {
          info: { limits: { timeoutMs: 10000 } },
          auth: { token: \(Self.jsStringLiteral(storage.get(HGPluginStorage.hostTokenKey))) },
          storage: {
            get: function(k) { return __hgStorageGet(String(k)); },
            set: function(k, v) { __hgStorageSet(String(k), v == null ? null : String(v)); }
          },
          fetch: function(req) {
            var r = JSON.parse(__hgFetch(JSON.stringify(req || {})));
            if (r && r.__hgThrow) throw new Error(r.__hgThrow);
            return r;
          },
          crypto: {
            ecdhP256Create: function() { return __hgCryptoCall('ecdhP256Create', {}); },
            ecdhP256Derive: function(handle, serverPub, salt, infos) {
              return __hgCryptoCall('ecdhP256Derive',
                {handle: handle, serverPub: serverPub, salt: salt, infos: infos});
            },
            aes256GcmEncrypt: function(a) { return __hgCryptoCall('aes256GcmEncrypt', a || {}); },
            aes256GcmDecrypt: function(a) { return __hgCryptoCall('aes256GcmDecrypt', a || {}); },
            base64Encode: function(text) { return __hgCryptoCall('base64Encode', {text: String(text)}); },
            base64Decode: function(b64) { return __hgCryptoCall('base64Decode', {b64: String(b64)}).text; }
          }
        };
        function __hgCryptoCall(op, args) {
          var r = JSON.parse(__hgCrypto(op, JSON.stringify(args || {})));
          if (r && r.__hgThrow) throw new Error(r.__hgThrow);
          return r;
        }
        var __hgModule = { exports: {} };
        """)
        // module.exports 垫片：插件代码在函数作用域执行，只能见 host/module/exports。
        ctx.setObject(code, forKeyedSubscript: "__hgCode" as NSString)
        let loaded = ctx.evaluateScript("""
        (function() {
          var fn = new Function('module', 'exports', 'host', __hgCode);
          fn(__hgModule, __hgModule.exports, host);
          return typeof __hgModule.exports;
        })()
        """)
        guard loaded?.toString() == "object" else {
            throw EngineError.parse("插件代码未导出对象（module.exports）")
        }
        ctx.evaluateScript("var __hgPlugin = __hgModule.exports;")
        context = ctx
        initialized = false
        return ctx
    }
}

// MARK: - SourceEngine 映射

final class HGPluginEngine: SourceEngine {
    var kind: SourceKind { .hgPlugin }

    private var runtimes: [String: HGPluginRuntime] = [:]
    private var runtimeGenerations: [String: Int] = [:]
    private let lock = NSLock()

    func runtime(for config: SourceConfig) throws -> HGPluginRuntime {
        let generation = HGPluginStore.generation(id: config.api)
        lock.lock()
        if let cached = runtimes[config.api],
           runtimeGenerations[config.api] == generation {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let created = try HGPluginRuntime(id: config.api)
        lock.lock()
        runtimes[config.api] = created
        runtimeGenerations[config.api] = generation
        lock.unlock()
        // 插件实际被使用时顺带做到期检查（24h 节流、只下载到 pending
        // 静态校验，绝不静默安装）；确认入口在插件源中心。
        HGPluginUpdateManager.shared.scheduleCheckIfDue(config: config)
        return created
    }

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let rt = try runtime(for: config)
        let json = try await Self.offMain { try rt.call(method: "home", input: ["page": 1, "size": 24], timeout: 90) }
        let categories = rt.channels.map { MediaCategory(id: $0.id, name: $0.label) }
        return (categories, Self.mapItems(json, pluginId: config.api, policy: rt.mediaPolicy))
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(for: config)
        let json = try await Self.offMain {
            try rt.call(method: "category",
                        input: ["cate": categoryId, "page": page, "size": 24])
        }
        return Self.mapItems(json, pluginId: config.api, policy: rt.mediaPolicy)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(for: config)
        let json = try await Self.offMain {
            try rt.call(method: "search",
                        input: ["q": keyword, "page": page, "size": 24])
        }
        return Self.mapItems(json, pluginId: config.api, policy: rt.mediaPolicy)
    }

    func detail(config: SourceConfig, itemId: String) async throws -> MediaDetail {
        let rt = try runtime(for: config)
        guard let numericId = Int(itemId) else {
            throw EngineError.invalidConfig("插件条目 id 不是数字：\(itemId)")
        }
        let json = try await Self.offMain {
            try rt.call(method: "detail", input: ["id": numericId])
        }
        guard let detail = Self.mapDetail(json, pluginId: config.api,
                                          lineName: rt.manifestName,
                                          policy: rt.mediaPolicy) else {
            throw EngineError.emptyResult("插件详情为空")
        }
        return detail
    }

    func play(config: SourceConfig, episode: PlayEpisode) async throws -> PlayResult {
        let rt = try runtime(for: config)
        let parts = episode.urlHint.split(separator: ":")
        guard parts.count == 2, let id = Int(parts[0]), let ep = Int(parts[1]) else {
            throw EngineError.invalidConfig("插件播放线索不合法")
        }
        let json = try await Self.offMain {
            try rt.call(method: "playback", input: ["id": id, "ep": ep])
        }
        guard let result = Self.mapPlayback(json, policy: rt.mediaPolicy) else {
            throw EngineError.emptyResult("插件未返回可用播放地址")
        }
        return result
    }

    private static func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    // MARK: 纯映射（单测覆盖）

    /// 封面 URL 先过媒体域名策略再打解密标记 fragment，海报管线据此
    /// 查 manifest 解密声明。不在白名单/指向私网的封面降级 nil 占位，
    /// 列表渲染零点击不外发。
    static func markedCover(_ cover: String, pluginId: String,
                            policy: HGPluginMediaPolicy) -> String? {
        guard let validated = policy.validatedURLString(cover) else { return nil }
        var comps = URLComponents(string: validated)
        comps?.fragment = nil
        guard let base = comps?.url?.absoluteString else { return nil }
        return base + "#hgdecrypt=" + pluginId
    }

    /// 卡片文本字段（year/area）：字符串或数字都认，空串归 nil。
    /// 年份/地区走独立字段进筛选维度，不再拼进 tags 污染类型行。
    static func cardText(_ value: Any?) -> String? {
        let text: String?
        if let string = value as? String {
            text = string
        } else if let number = value as? NSNumber {
            text = number.stringValue
        } else {
            text = nil
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    static func mapItems(_ json: String, pluginId: String,
                         policy: HGPluginMediaPolicy) -> [MediaItem] {
        guard let obj = try? JSONSerialization.jsonObject(
                with: Data(json.utf8)) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { card in
            guard let id = (card["id"] as? NSNumber)?.intValue, id > 0 else { return nil }
            let episodes = (card["total_episodes"] as? NSNumber)?.intValue
                ?? (card["episode_count"] as? NSNumber)?.intValue ?? 0
            let score = (card["score"] as? NSNumber)?.doubleValue ?? 0
            var remarks: String?
            if episodes > 0 {
                remarks = (card["is_finished"] as? Bool) == true
                    ? "全\(episodes)集" : "更新至\(episodes)集"
            }
            return MediaItem(
                id: String(id),
                title: card["title"] as? String ?? "作品 \(id)",
                posterURL: markedCover(card["cover"] as? String ?? "",
                                       pluginId: pluginId, policy: policy),
                remarks: remarks,
                year: cardText(card["year"]),
                area: cardText(card["area"]),
                typeName: ((card["tags"] as? [String]) ?? []).joined(separator: " / "),
                description: card["description"] as? String,
                rating: MediaItem.validRating(score))
        }
    }

    static func mapDetail(_ json: String, pluginId: String, lineName: String,
                          policy: HGPluginMediaPolicy) -> MediaDetail? {
        guard let obj = try? JSONSerialization.jsonObject(
                with: Data(json.utf8)) as? [String: Any],
              let id = (obj["id"] as? NSNumber)?.intValue, id > 0 else { return nil }
        let episodes = ((obj["episodes"] as? [[String: Any]]) ?? []).compactMap {
            ep -> PlayEpisode? in
            guard let num = (ep["ep_num"] as? NSNumber)?.intValue, num > 0 else { return nil }
            return PlayEpisode(id: "\(id):\(num)",
                               title: ep["title"] as? String ?? "第\(num)集",
                               urlHint: "\(id):\(num)", flag: lineName)
        }
        let item = MediaItem(
            id: String(id),
            title: obj["title"] as? String ?? "作品 \(id)",
            posterURL: markedCover(obj["cover"] as? String ?? "",
                                   pluginId: pluginId, policy: policy),
            remarks: (obj["is_finished"] as? Bool) == true ? "已完结" : nil,
            year: cardText(obj["year"]),
            area: cardText(obj["area"]),
            typeName: ((obj["tags"] as? [String]) ?? []).joined(separator: " / "),
            description: obj["description"] as? String,
            rating: MediaItem.validRating(
                (obj["score"] as? NSNumber)?.doubleValue))
        let author = obj["author"] as? [String: Any] ?? [:]
        let authorId = (author["id"] as? NSNumber)?.intValue
            ?? (author["user_id"] as? NSNumber)?.intValue
        let authorName = (author["nickname"] as? String)
            ?? (author["name"] as? String) ?? (author["username"] as? String)
        return MediaDetail(item: item,
                           lines: [PlayLine(id: "hg-main", name: lineName,
                                            episodes: episodes)],
                           authorId: (authorId ?? 0) > 0 ? authorId : nil,
                           authorName: (authorName?.isEmpty == false) ? authorName : nil)
    }

    /// 播放地址按优先级逐个过媒体域名策略：首选不在白名单/指向私网时
    /// 换下一候选，全部不合规返回 nil（上层报错），不把任意地址交给播放器。
    static func mapPlayback(_ json: String,
                            policy: HGPluginMediaPolicy) -> PlayResult? {
        guard let obj = try? JSONSerialization.jsonObject(
                with: Data(json.utf8)) as? [String: Any] else { return nil }
        let streams = obj["streams"] as? [String: Any] ?? [:]
        let candidates = [
            obj["video_url"] as? String,
            streams["main"] as? String,
            obj["video_url_hevc"] as? String,
            streams["hevc"] as? String,
            streams["preview"] as? String,
        ]
        guard let main = candidates.compactMap({ $0 })
            .lazy.compactMap({ policy.validatedURLString($0) }).first
        else { return nil }
        let headers = (obj["headers"] as? [String: String]) ?? [:]
        let format = main.contains(".m3u8") ? "m3u8" : (main.contains(".mp4") ? "mp4" : nil)
        return PlayResult(url: main, headers: headers, format: format)
    }
}

