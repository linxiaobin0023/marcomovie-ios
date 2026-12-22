import Foundation
import JavaScriptCore
import CryptoKit
import Compression
import CommonCrypto

// MARK: - HGhubX v1 源插件兼容运行时（clean-room 原型）
//
// 只实现格式兼容：包 = {schemaVersion:1, manifest:{...}, code:"JS"}。
// 插件代码由用户自行导入、只存本机 Documents/HGPlugins，App 不内置任何源包。
// 沙箱边界：每源独立 JSContext + 串行队列 + 调用超时（超时弃上下文）；
// 插件只能调宿主原语子集（同步 fetch / storage / auth.token / info.limits /
// crypto ecdhP256·aes256Gcm·base64），fetch 强制 manifest origin 白名单
// （含逐跳重定向校验），storage 按源隔离落盘。JavaScriptCore 无硬内存
// 上限，靠超时 + 响应体上限 + 上下文销毁兜底，如实标注。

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
        let (m, code, _) = try parse(raw)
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
            version: m["version"] as? String ?? "",
            author: m["author"] as? String ?? "",
            description: m["description"] as? String ?? "",
            origins: origins, mediaOrigins: mediaOrigins,
            capabilities: caps, channels: channels,
            codeBytes: code.utf8.count,
            hasImageDecrypt: media["imageDecrypt"] != nil,
            installedVersion: HGPluginStore.installedVersion(id: id))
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

/// 插件包与按源隔离 storage 的本机存储。
enum HGPluginStore {
    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("HGPlugins", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func packageURL(id: String) -> URL {
        directory.appendingPathComponent("\(id).pkg.json")
    }
    static func storageURL(id: String) -> URL {
        directory.appendingPathComponent("\(id).storage.json")
    }

    static func installedVersion(id: String) -> String? {
        guard let data = try? Data(contentsOf: packageURL(id: id)),
              let parsed = try? HGPluginPackage.parse(data) else { return nil }
        return parsed.manifest["version"] as? String
    }

    /// 确认安装（预览之后才调用）：落盘包文件，返回对应 SourceConfig。
    /// api 存 manifest id（包本体在本机文件，不存导入 URL/ticket）。
    static func install(_ raw: Data) throws -> SourceConfig {
        let (manifest, _, decoded) = try HGPluginPackage.parse(raw)
        let id = manifest["id"] as? String ?? ""
        try decoded.write(to: packageURL(id: id), options: [.atomic, .completeFileProtection])
        return SourceConfig(name: manifest["name"] as? String ?? id,
                            kind: .hgPlugin, api: id,
                            siteKey: "hg:\(id)")
    }

    static func load(id: String) throws -> (manifest: [String: Any], code: String) {
        guard let data = try? Data(contentsOf: packageURL(id: id)) else {
            throw EngineError.invalidConfig("插件包文件不存在，请重新导入")
        }
        let parsed = try HGPluginPackage.parse(data)
        return (parsed.manifest, parsed.code)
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

    init(id: String) {
        url = HGPluginStore.storageURL(id: id)
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            map = obj
        } else { map = [:] }
    }

    func get(_ key: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return map[key] ?? ""
    }

    func set(_ key: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        if let value { map[key] = value } else { map.removeValue(forKey: key) }
        if let data = try? JSONSerialization.data(withJSONObject: map) {
            try? data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
}

// MARK: - 宿主原语

/// 同步 fetch：origin 白名单（含重定向逐跳校验）+ 响应体上限。
final class HGHostFetch: NSObject, URLSessionTaskDelegate {
    private let allowedOrigins: Set<String>
    private lazy var session = URLSession(configuration: .ephemeral,
                                          delegate: self, delegateQueue: nil)

    init(manifest: [String: Any]) {
        let network = manifest["network"] as? [String: Any] ?? [:]
        var origins = Set<String>()
        for key in ["origins", "mediaOrigins"] {
            for raw in (network[key] as? [String]) ?? [] {
                if let u = URL(string: raw), let host = u.host {
                    origins.insert("\(u.scheme?.lowercased() ?? "https")://\(host.lowercased())"
                        + (u.port.map { ":\($0)" } ?? ""))
                }
            }
        }
        allowedOrigins = origins
        super.init()
    }

    func isAllowed(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        let origin = "\(url.scheme?.lowercased() ?? "")://\(host.lowercased())"
            + (url.port.map { ":\($0)" } ?? "")
        return allowedOrigins.contains(origin)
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

    init(id: String) throws {
        pluginId = id
        let loaded = try HGPluginStore.load(id: id)
        manifest = loaded.manifest
        code = loaded.code
        storage = HGPluginStorage(id: id)
        fetcher = HGHostFetch(manifest: loaded.manifest)
        queue = DispatchQueue(label: "app.marcomovie.hgplugin.\(id)")
    }

    var manifestName: String { manifest["name"] as? String ?? pluginId }
    var manifestDict: [String: Any] { manifest }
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
            AppLogger.shared.log("HGPLUGIN", "JS 异常：\(exception?.toString() ?? "?")")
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
    private let lock = NSLock()

    func runtime(for config: SourceConfig) throws -> HGPluginRuntime {
        lock.lock(); defer { lock.unlock() }
        if let cached = runtimes[config.api] { return cached }
        let created = try HGPluginRuntime(id: config.api)
        runtimes[config.api] = created
        return created
    }

    func home(config: SourceConfig) async throws -> (categories: [MediaCategory], items: [MediaItem]) {
        let rt = try runtime(for: config)
        let json = try await Self.offMain { try rt.call(method: "home", input: ["page": 1, "size": 24], timeout: 90) }
        let categories = rt.channels.map { MediaCategory(id: $0.id, name: $0.label) }
        return (categories, Self.mapItems(json, pluginId: config.api))
    }

    func category(config: SourceConfig, categoryId: String, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(for: config)
        let json = try await Self.offMain {
            try rt.call(method: "category",
                        input: ["cate": categoryId, "page": page, "size": 24])
        }
        return Self.mapItems(json, pluginId: config.api)
    }

    func search(config: SourceConfig, keyword: String, page: Int) async throws -> [MediaItem] {
        let rt = try runtime(for: config)
        let json = try await Self.offMain {
            try rt.call(method: "search",
                        input: ["q": keyword, "page": page, "size": 24])
        }
        return Self.mapItems(json, pluginId: config.api)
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
                                          lineName: rt.manifestName) else {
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
        guard let result = Self.mapPlayback(json) else {
            throw EngineError.emptyResult("插件未返回可用播放地址")
        }
        return result
    }

    private static func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    // MARK: 纯映射（单测覆盖）

    /// 封面 URL 打解密标记 fragment，海报管线据此查 manifest 解密声明。
    static func markedCover(_ cover: String, pluginId: String) -> String? {
        let text = cover.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let normalized = text.hasPrefix("//") ? "https:" + text : text
        return normalized + "#hgdecrypt=" + pluginId
    }

    static func mapItems(_ json: String, pluginId: String) -> [MediaItem] {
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
                posterURL: markedCover(card["cover"] as? String ?? "", pluginId: pluginId),
                remarks: remarks,
                typeName: ((card["tags"] as? [String]) ?? []).joined(separator: " / "),
                description: card["description"] as? String)
                .withScoreRemark(score)
        }
    }

    static func mapDetail(_ json: String, pluginId: String, lineName: String) -> MediaDetail? {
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
            posterURL: markedCover(obj["cover"] as? String ?? "", pluginId: pluginId),
            remarks: (obj["is_finished"] as? Bool) == true ? "已完结" : nil,
            typeName: ((obj["tags"] as? [String]) ?? []).joined(separator: " / "),
            description: obj["description"] as? String)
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

    static func mapPlayback(_ json: String) -> PlayResult? {
        guard let obj = try? JSONSerialization.jsonObject(
                with: Data(json.utf8)) as? [String: Any] else { return nil }
        let streams = obj["streams"] as? [String: Any] ?? [:]
        let main = (obj["video_url"] as? String)
            ?? (streams["main"] as? String)
            ?? (obj["video_url_hevc"] as? String)
            ?? (streams["hevc"] as? String)
            ?? (streams["preview"] as? String)
        guard let main, main.hasPrefix("http") else { return nil }
        let headers = (obj["headers"] as? [String: String]) ?? [:]
        let format = main.contains(".m3u8") ? "m3u8" : (main.contains(".mp4") ? "mp4" : nil)
        return PlayResult(url: main, headers: headers, format: format)
    }
}

private extension MediaItem {
    func withScoreRemark(_ score: Double) -> MediaItem {
        guard score > 0 else { return self }
        var copy = self
        let scoreText = String(format: "%.1f分", score)
        copy.remarks = remarks.map { "\($0) · \(scoreText)" } ?? scoreText
        return copy
    }
}
