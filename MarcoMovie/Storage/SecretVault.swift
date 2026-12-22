import CryptoKit
import Foundation

/// 敏感字段加密存储（WebDAV 密码、TMDB API Key 等）。
///
/// 优化：线程安全锁保护 Keychain 密钥与会话内密文缓存（未修改的敏感字段重复保存 store.json
/// 时直接复用上次已生成的合法 AES-256-GCM 密文，避免播放每 5 秒重复跑 7 次加密）。
enum SecretVault {
    private static let prefix = "enc:v1:"
    private static let keychainService = "app.marcomovie.ios.vault"
    private static let keychainAccount = "aes256gcm"
    private static let lock = NSLock()
    private static var cipherCache: [String: String] = [:]
    private static var plainCache: [String: String] = [:]
    private static var _decryptCallCount: Int = 0

    /// 单测观测实际触发 AES-GCM/Keychain 解密的次数（缓存命中与延迟未访问不计入）。
    static var decryptInvocationCountForTests: Int {
        lock.lock()
        defer { lock.unlock() }
        return _decryptCallCount
    }

    static func clearCachesForTests() {
        lock.lock()
        cipherCache.removeAll()
        plainCache.removeAll()
        lock.unlock()
    }

    // MARK: - 对外接口

    static func isEncrypted(_ value: String) -> Bool {
        value.hasPrefix(prefix)
    }

    enum VaultError: LocalizedError {
        case encryptionFailed(String)
        case keyUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .encryptionFailed(let detail):
                return "凭据加密失败（\(detail)），已中止，未导出任何明文凭据。"
            case .keyUnavailable(let detail):
                return "凭据密钥暂不可用（\(detail)），已中止，未覆盖现有密钥。"
            }
        }
    }

    /// 加密（抛错版）；空串保持空串。导出等离开本机的路径必须用这个：
    /// 加密失败直接中止，绝不回落明文。
    static func encryptOrThrow(_ plaintext: String) throws -> String {
        guard !plaintext.isEmpty, !isEncrypted(plaintext) else { return plaintext }
        do {
            let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: try key())
            guard let combined = sealed.combined else {
                throw VaultError.encryptionFailed("密文组装失败")
            }
            let encoded = prefix + combined.base64EncodedString()
            lock.lock()
            if cipherCache.count > 128 { cipherCache.removeAll(keepingCapacity: true) }
            if plainCache.count > 128 { plainCache.removeAll(keepingCapacity: true) }
            cipherCache[plaintext] = encoded
            plainCache[encoded] = plaintext
            lock.unlock()
            return encoded
        } catch let error as VaultError {
            throw error
        } catch {
            throw VaultError.encryptionFailed(error.localizedDescription)
        }
    }

    /// 加密；空串保持空串（未配置语义）。每次调用生成随机 nonce。
    /// 仅供本机落盘：失败回落明文以免丢凭据（下次保存重试加密）；
    /// 导出/WebDAV 等外发路径禁止用这个，见 encryptOrThrow。
    static func encrypt(_ plaintext: String) -> String {
        do {
            return try encryptOrThrow(plaintext)
        } catch {
            AppLogger.shared.log("VAULT", "加密失败，回落明文（仅本机落盘）: \(error.localizedDescription)")
            return plaintext
        }
    }

    /// 落盘专用缓存加密：同明文在当前进程内复用已生成的有效 `enc:v1:` 密文，
    /// 避免高频持久化（播放进度/下载更新）反复重加密未变更凭据。
    static func encryptCached(_ plaintext: String) -> String {
        guard !plaintext.isEmpty, !isEncrypted(plaintext) else { return plaintext }
        lock.lock()
        let hit = cipherCache[plaintext]
        lock.unlock()
        if let hit { return hit }
        return encrypt(plaintext)
    }

    /// 进程内带缓存解密：同密文只解一次，配合模型层延迟解密避免计算属性重复触发 AES-GCM / Keychain。
    static func decryptCached(_ stored: String) -> String {
        guard isEncrypted(stored) else { return stored }
        lock.lock()
        let hit = plainCache[stored]
        lock.unlock()
        if let hit { return hit }
        return decrypt(stored)
    }

    /// 解密；非密文格式原样返回（旧明文兼容）。解密失败返回空串并记日志。
    static func decrypt(_ stored: String) -> String {
        guard isEncrypted(stored) else { return stored }
        lock.lock()
        _decryptCallCount += 1
        lock.unlock()
        let b64 = String(stored.dropFirst(prefix.count))
        guard let combined = Data(base64Encoded: b64) else {
            AppLogger.shared.log("VAULT", "密文 base64 无效，保留原密文不覆盖")
            return stored
        }
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            // 双钥并存时两把都试：Keychain 与 vault.key 可能各有一把
            // （单测宿主/签名环境差异会生成 Keychain 钥，影子覆盖文件钥，
            // 2026-12-22 实测夸克 Cookie 因此解密失败被判未配置）。
            // 任一解开即成功；绝不覆盖任一存储，避免另一把钥的密文永久丢失。
            var data: Data?
            var lastError: Error?
            for candidate in try keyCandidates() {
                do {
                    data = try AES.GCM.open(box, using: candidate)
                    break
                } catch {
                    lastError = error
                }
            }
            guard let data else { throw lastError ?? VaultError.keyUnavailable("无可用密钥") }
            // UTF-8 解码失败回落原密文（不覆盖凭据）；成功则双向填缓存。
            guard let plain = String(data: data, encoding: .utf8) else { return stored }
            if !plain.isEmpty {
                lock.lock()
                if cipherCache.count > 128 { cipherCache.removeAll(keepingCapacity: true) }
                if plainCache.count > 128 { plainCache.removeAll(keepingCapacity: true) }
                cipherCache[plain] = stored
                plainCache[stored] = plain
                lock.unlock()
            }
            return plain
        } catch {
            // 解密失败保留原密文：返回空串会在下次 save 时永久抹掉凭据；
            // 保留密文则 encrypt() 见 enc: 前缀原样写回，密钥恢复后可再解。
            AppLogger.shared.log("VAULT", "解密失败（密钥变更？），保留原密文: \(error.localizedDescription)")
            return stored
        }
    }

    // MARK: - 密钥管理

    private static var cachedKey: SymmetricKey?
    /// 密钥解析专用锁：全程串行 load/generate/store。此前只锁
    /// cachedKey 读写，两线程可同时生成两把不同密钥并互相覆盖
    /// Keychain，重启后密文解不开；Keychain 瞬时错误（锁屏
    /// errSecInteractionNotAllowed 等）被当作无密钥生成新钥覆盖
    /// 旧钥，同样永久丢凭据。现：瞬时错误抛错，绝不生成/覆盖。
    private static let keyLock = NSLock()

    /// 解密候选钥：文件钥优先（历史密文多由它加密），Keychain 钥其次，
    /// 两把不同则都返回。无任何钥时走生成路径。
    private static func keyCandidates() throws -> [SymmetricKey] {
        keyLock.lock()
        defer { keyLock.unlock() }
        var out: [SymmetricKey] = []
        var seen = Set<Data>()
        if let data = fileLoad(), data.count == 32, seen.insert(data).inserted {
            out.append(SymmetricKey(data: data))
        }
        let (keychainData, _) = keychainLoad()
        if let keychainData, keychainData.count == 32, seen.insert(keychainData).inserted {
            out.append(SymmetricKey(data: keychainData))
        }
        if out.count > 1 {
            AppLogger.shared.log("VAULT", "检测到 Keychain 与 vault.key 双钥并存，解密双钥都试")
        }
        if !out.isEmpty { return out }
        return [try generateKeyLocked()]
    }

    private static func key() throws -> SymmetricKey {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cachedKey { return cachedKey }

        // 加密主钥以文件钥为准（与历史密文一致），无文件钥才用 Keychain。
        if let data = fileLoad(), data.count == 32 {
            let resolved = SymmetricKey(data: data)
            cachedKey = resolved
            return resolved
        }
        let (keychainData, status) = keychainLoad()
        if let keychainData, keychainData.count == 32 {
            let resolved = SymmetricKey(data: keychainData)
            cachedKey = resolved
            return resolved
        }
        let generated = try generateKeyLocked(status: status)
        cachedKey = generated
        return generated
    }

    /// 调用方须持 keyLock。仅在明确无条目/无权限时生成，瞬时错误抛错不覆盖。
    private static func generateKeyLocked(status: OSStatus? = nil) throws -> SymmetricKey {
        let status = status ?? keychainLoad().1
        // 仅在明确无条目（errSecItemNotFound）或当前环境无 Keychain 权限（无签名测试/LiveContainer
        // 常见 errSecMissingEntitlement / errSecUnimplemented）时允许新生成密钥并落盘 vault.key (0600)；
        // 锁屏等瞬时错误（errSecInteractionNotAllowed 等）依然严格抛错，绝不覆盖旧密钥。
        guard Self.canGenerateNewKey(forKeychainStatus: status) else {
            throw VaultError.keyUnavailable("Keychain 状态 \(status)")
        }
        let k = SymmetricKey(size: .bits256)
        let data = k.withUnsafeBytes { Data($0) }
        if !keychainStore(data) {
            fileStore(data)
        }
        AppLogger.shared.log("VAULT", "已生成新加密密钥")
        cachedKey = k
        return k
    }

    static func canGenerateNewKey(forKeychainStatus status: OSStatus) -> Bool {
        status == errSecItemNotFound
            || status == errSecMissingEntitlement
            || status == errSecUnimplemented
    }

    private static func keychainLoad() -> (Data?, OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (nil, status) }
        return (item as? Data, status)
    }

    @discardableResult
    private static func keychainStore(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        // 先 update 后 add，绝不先删旧密钥（Add 失败会丢密钥）。
        let update: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess {
            return true
        }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    private static var keyFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("vault.key")
    }

    private static func fileLoad() -> Data? {
        try? Data(contentsOf: keyFileURL)
    }

    private static func fileStore(_ data: Data) {
        do {
            try data.write(to: keyFileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: keyFileURL.path)
            AppLogger.shared.log("VAULT", "Keychain 不可用，密钥存 vault.key (0600)")
        } catch {
            AppLogger.shared.log("VAULT", "密钥文件写入失败: \(error.localizedDescription)")
        }
    }
}
