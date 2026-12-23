import Foundation
import Security

/// Keychain 通用密码存取（服务名固定）。
enum KeychainStore {
    static let service = "com.joexuyi.pokeexpedition"

    static func get(account: String) -> (data: Data?, status: OSStatus) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        query.removeAll()
        if status == errSecSuccess, let data = item as? Data {
            return (data, status)
        }
        return (nil, status)
    }

    @discardableResult
    static func set(account: String, data: Data) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 存档封签设备密钥管理 —— 逐字对应安卓 m/J.java case 4 + A/a.java（契约 §2.2 第 6 条）：
/// 首选 Keychain（对应 AndroidKeyStore，别名 pokeexpedition-save-seal），
/// 兜底文件 Application Support/PokeExpedition/seal/seal.key（32 字节随机数原文）；
/// keyType 记在 UserDefaults "save_store" 里（对应 SharedPreferences save_store）。
final class DeviceKeyProvider {
    static let keychainAccount = "pokeexpedition-save-seal"

    private let defaults = UserDefaults.standard
    private let prefsKey = "save_store.keyType"

    private(set) var key: Data?
    private(set) var newlyGenerated = false
    private var loaded = false

    private var sealDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PokeExpedition/seal", isDirectory: true)
    }
    private var sealFile: URL { sealDir.appendingPathComponent("seal.key") }

    /// 对应安卓的密钥提供逻辑；返回 nil 表示本次运行无密钥（seal 带 nokey）。
    @discardableResult
    func loadKey() -> Data? {
        if loaded { return key }
        loaded = true
        let keyType = defaults.string(forKey: prefsKey)

        if keyType == "file" {
            key = try? Data(contentsOf: sealFile)
            return key
        }

        let (existing, status) = KeychainStore.get(account: DeviceKeyProvider.keychainAccount)
        if status == errSecSuccess, let existing = existing, existing.count == 32 {
            key = existing
            defaults.set("keystore", forKey: prefsKey)
            return key
        }
        if status != errSecItemNotFound, keyType == "keystore" {
            // keyType 曾是 keystore 但这次读失败 -> 本次运行无密钥（与安卓一致）
            key = nil
            return nil
        }

        // 生成新密钥
        var bytes = [UInt8](repeating: 0, count: 32)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard rc == errSecSuccess else { key = nil; return nil }
        let fresh = Data(bytes)
        if KeychainStore.set(account: DeviceKeyProvider.keychainAccount, data: fresh) == errSecSuccess {
            key = fresh
            newlyGenerated = true
            defaults.set("keystore", forKey: prefsKey)
            return key
        }
        // Keychain 写失败 -> 文件兜底（原子写：tmp + 改名）
        do {
            try FileManager.default.createDirectory(at: sealDir, withIntermediateDirectories: true)
            let tmp = sealDir.appendingPathComponent("seal.key.tmp")
            try fresh.write(to: tmp)
            if FileManager.default.fileExists(atPath: sealFile.path) {
                try FileManager.default.removeItem(at: sealFile)
            }
            try FileManager.default.moveItem(at: tmp, to: sealFile)
            key = fresh
            newlyGenerated = true
            defaults.set("file", forKey: prefsKey)
        } catch {
            key = nil
        }
        return key
    }
}

/// 账号令牌存储（对应安卓 SharedPreferences account_session 的 token；iOS 存 Keychain）。
final class TokenStore {
    static let shared = TokenStore()
    private let account = "account_session.token"

    var token: String? {
        get {
            let (data, status) = KeychainStore.get(account: account)
            guard status == errSecSuccess, let data = data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            if let value = newValue, let data = value.data(using: .utf8) {
                KeychainStore.set(account: account, data: data)
            } else {
                KeychainStore.delete(account: account)
            }
        }
    }

    var hasToken: Bool { token != nil }
}
