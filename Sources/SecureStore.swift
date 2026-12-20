import Foundation
import Security

/// 凭据存储（Keychain）：网盘 Cookie、环境变量、TMDB Key、Emby 服务器（含 token）
/// 不再明文进 UserDefaults。读时发现旧明文自动搬进 Keychain 并删旧键。
enum SecureStore {
    private static let service = "com.feng.player.secrets"

    static func get(_ key: String) -> String? {
        if let value = keychainGet(key) { return value }
        // 旧明文迁移
        if let legacy = UserDefaults.standard.string(forKey: key) {
            set(legacy, forKey: key)
            return legacy
        }
        return nil
    }

    static func set(_ value: String, forKey key: String) {
        if value.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            keychainDelete(key)
            return
        }
        // 自签侧载无 keychain entitlement 时 SecItemAdd 静默失败（-34018），
        // 环境变量输了不保存即此因：钥匙串写不进就落 UserDefaults 保命，
        // 写得进则清掉明文副本。
        if keychainSet(Data(value.utf8), forKey: key) {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    static func remove(_ key: String) {
        UserDefaults.standard.removeObject(forKey: key)
        keychainDelete(key)
    }

    static func getData(_ key: String) -> Data? {
        if let data = keychainGetData(key) { return data }
        if let legacy = UserDefaults.standard.data(forKey: key) {
            setData(legacy, forKey: key)
            return legacy
        }
        return nil
    }

    static func setData(_ data: Data, forKey key: String) {
        if keychainSet(data, forKey: key) {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 备份导出枚举：已知凭据键（网盘/env 自定义键/TMDB/Emby）
    static func exportableKeys() -> [String] {
        var keys = NetdiskProvider.all.map { $0.key }
        keys.append(SettingsKey.tmdbKey)
        keys.append("emby.servers.v1")
        for custom in UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? [] {
            keys.append("env.custom.\(custom)")
        }
        // 模块声明的 env 键也可能已填值：扫旧明文键名（值已搬走的靠 customKeys 覆盖，
        // 声明键在 EnvValueRow 写入时同步登记 customKeys，见 Views2）
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("env.custom.") && key != "env.customKeys" {
            if !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// drpy ENV 任意键注入：全部已登记 env.custom.*（Keychain + 旧明文）
    static func allCustomEnv() -> [String: String] {
        var out: [String: String] = [:]
        for key in exportableKeys() where key.hasPrefix("env.custom.") {
            if let v = get(key) {
                out[String(key.dropFirst("env.custom.".count))] = v
            }
        }
        return out
    }

    static func isSensitiveKey(_ key: String) -> Bool {
        key.hasPrefix("cookie.") || key.hasPrefix("env.custom.")
            || key == SettingsKey.tmdbKey || key == "emby.servers.v1"
    }

    private static func baseQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    private static func keychainGet(_ key: String) -> String? {
        keychainGetData(key).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func keychainGetData(_ key: String) -> Data? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    @discardableResult
    private static func keychainSet(_ data: Data, forKey key: String) -> Bool {
        let query = baseQuery(key)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var add = query
            for (k, v) in attrs { add[k] = v }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func keychainDelete(_ key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
    }
}
