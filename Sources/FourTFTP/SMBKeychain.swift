import Foundation
import Security

/// SMB 凭据只存 macOS 钥匙串，不进 config.json / rclone.conf / 进程 argv / 应用日志。
/// SFTP 凭据流程完全不动（仍使用 config.json + rclone obscure + rclone.conf）。
enum SMBKeychain {
    private static let servicePrefix = "com.niufox.fourtftp.smb."

    private static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func save(password: String, for remoteName: String) -> Bool {
        guard let data = password.data(using: .utf8) else { return false }
        let service = ProtocolLogic.keychainService(for: remoteName)
        let account = ProtocolLogic.keychainAccount(for: remoteName)
        let base = query(service: service, account: account)
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemAdd(base.merging(attrs) { _, new in new } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        }
        return status == errSecSuccess
    }

    static func read(for remoteName: String) -> String? {
        let service = ProtocolLogic.keychainService(for: remoteName)
        let account = ProtocolLogic.keychainAccount(for: remoteName)
        var q = query(service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(for remoteName: String) -> Bool {
        let status = SecItemDelete(
            query(service: ProtocolLogic.keychainService(for: remoteName),
                  account: ProtocolLogic.keychainAccount(for: remoteName)) as CFDictionary
        )
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
