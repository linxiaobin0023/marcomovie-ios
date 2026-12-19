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
    /// 仅供单测/诊断观测：统计实际发生的 AES 解密次数（验证冷启动解码零解密/零 Keychain IPC）。
    private(set) static var decryptOperationCount: Int = 0

    // MARK: - 对外接口

    static func isEncrypted(_ value: String) -> Bool {
        value.hasPrefix(prefix)
    }

    /// 加密；空串保持空串（未配置语义）。每次调用生成随机 nonce，加密失败回落明文。
    static func encrypt(_ plaintext: String) -> String {
        guard !plaintext.isEmpty, !isEncrypted(plaintext) else { return plaintext }
        do {
            let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: key())
            guard let combined = sealed.combined else { return plaintext }
            let encoded = prefix + combined.base64EncodedString()
            lock.lock()
            if cipherCache.count > 128 { cipherCache.removeAll(keepingCapacity: true) }
            if plainCache.count > 128 { plainCache.removeAll(keepingCapacity: true) }
            cipherCache[plaintext] = encoded
            plainCache[encoded] = plaintext
            lock.unlock()
            return encoded
        } catch {
            AppLogger.shared.log("VAULT", "加密失败，回落明文: \(error.localizedDescription)")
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

    /// 懒解密专用缓存读取：未加密原样返回；同一密文在进程内只解密一次（零重复 Keychain/AES）。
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
        let b64 = String(stored.dropFirst(prefix.count))
        guard let combined = Data(base64Encoded: b64) else {
            AppLogger.shared.log("VAULT", "密文 base64 无效")
            return ""
        }
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            let data = try AES.GCM.open(box, using: key())
            let plain = String(data: data, encoding: .utf8) ?? ""
            lock.lock()
            decryptOperationCount += 1
            if !plain.isEmpty {
                if cipherCache.count > 128 { cipherCache.removeAll(keepingCapacity: true) }
                if plainCache.count > 128 { plainCache.removeAll(keepingCapacity: true) }
                cipherCache[plain] = stored
                plainCache[stored] = plain
            }
            lock.unlock()
            return plain
        } catch {
            AppLogger.shared.log("VAULT", "解密失败（密钥变更？）: \(error.localizedDescription)")
            return ""
        }
    }

    // MARK: - 密钥管理

    private static var cachedKey: SymmetricKey?

    private static func key() -> SymmetricKey {
        lock.lock()
        if let cachedKey = cachedKey {
            lock.unlock()
            return cachedKey
        }
        lock.unlock()

        let resolved: SymmetricKey
        if let data = keychainLoad(), data.count == 32 {
            resolved = SymmetricKey(data: data)
        } else if let data = fileLoad(), data.count == 32 {
            resolved = SymmetricKey(data: data)
            keychainStore(data)
        } else {
            let k = SymmetricKey(size: .bits256)
            let data = k.withUnsafeBytes { Data($0) }
            if !keychainStore(data) {
                fileStore(data)
            }
            AppLogger.shared.log("VAULT", "已生成新加密密钥")
            resolved = k
        }

        lock.lock()
        if cachedKey == nil {
            cachedKey = resolved
        }
        let finalKey = cachedKey!
        lock.unlock()
        return finalKey
    }

    private static func keychainLoad() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    private static func keychainStore(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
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
