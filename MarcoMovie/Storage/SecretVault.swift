import CryptoKit
import Foundation

/// 敏感字段加密存储（WebDAV 密码、TMDB API Key 等）。
///
/// 设计：
/// - AES-256-GCM（CryptoKit），密文格式 `enc:v1:<base64(nonce‖ciphertext‖tag)>`，
///   写进 store.json 的对应字段；明文只存在于内存中的 AppSettings。
/// - 密钥：优先 Keychain（kSecClassGenericPassword）；LiveContainer guest 的
///   Keychain 访问组不生效时回退到 Application Support/MarcoMovie/vault.key
///   文件（0600 权限）。回退路径下密钥与密文同目录，防的是 store.json 被
///   单独导出/同步（WebDAV 备份、日志、截图）时密码裸奔，不是防整机取证。
/// - 旧明文迁移：decode 时遇到非 `enc:v1:` 前缀的值按明文读入，
///   下次 save 自动加密落盘（AppStore.load 后若检测到明文会立即 save 一次）。
enum SecretVault {
    private static let prefix = "enc:v1:"
    private static let keychainService = "app.marcomovie.ios.vault"
    private static let keychainAccount = "aes256gcm"

    // MARK: - 对外接口

    static func isEncrypted(_ value: String) -> Bool {
        value.hasPrefix(prefix)
    }

    /// 加密；空串保持空串（未配置语义）。加密失败回落明文并记日志，避免丢凭据。
    static func encrypt(_ plaintext: String) -> String {
        guard !plaintext.isEmpty, !isEncrypted(plaintext) else { return plaintext }
        do {
            let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: key())
            guard let combined = sealed.combined else { return plaintext }
            return prefix + combined.base64EncodedString()
        } catch {
            AppLogger.shared.log("VAULT", "加密失败，回落明文: \(error.localizedDescription)")
            return plaintext
        }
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
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            AppLogger.shared.log("VAULT", "解密失败（密钥变更？）: \(error.localizedDescription)")
            return ""
        }
    }

    // MARK: - 密钥管理

    private static var cachedKey: SymmetricKey?

    private static func key() -> SymmetricKey {
        if let cachedKey = cachedKey { return cachedKey }
        if let data = keychainLoad(), data.count == 32 {
            let k = SymmetricKey(data: data)
            cachedKey = k
            return k
        }
        if let data = fileLoad(), data.count == 32 {
            let k = SymmetricKey(data: data)
            cachedKey = k
            // 顺手尝试迁入 Keychain（成功与否都不影响本次使用）。
            keychainStore(data)
            return k
        }
        let k = SymmetricKey(size: .bits256)
        let data = k.withUnsafeBytes { Data($0) }
        if !keychainStore(data) {
            fileStore(data)
        }
        cachedKey = k
        AppLogger.shared.log("VAULT", "已生成新加密密钥")
        return k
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
