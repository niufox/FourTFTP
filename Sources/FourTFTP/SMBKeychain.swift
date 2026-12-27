import Foundation
import AppKit

/// 纯 Foundation / AppKit 的 SMB 凭据与隔离 HOME 文件工具，供逻辑测试直接编译。
/// 只写隔离 HOME 下 0600 的 nsmb.conf，绝不触碰用户真实 ~/Library/Preferences/nsmb.conf。
enum SMBHomeFiles {
    /// 原子写入完整 nsmb.conf：强制 chmod 0600 并校验，写前不检查旧权限（直接原子替换）。
    /// 成功返回 true；旧文件权限异常或写入失败时返回 false，绝不追加密码。
    @discardableResult
    static func writeAtomic(_ content: String, to url: URL, mode: Int = 0o600) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        guard ensurePrivateDirectory(dir) else { return false }
        // 隔离 HOME 根目录（Preferences 的上两级）也强制 0700
        let smbHome = dir.deletingLastPathComponent().deletingLastPathComponent()
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: smbHome.path)
        // 若已有同名文件且权限不符合要求，先移除再原子重建，绝不向非 0600 文件写密码
        if fm.fileExists(atPath: url.path) && !isPrivateFile(url, mode: mode) {
            try? fm.removeItem(at: url)
        }
        let tmp = dir.appendingPathComponent(".nsmb.conf.\(UUID().uuidString).tmp")
        do {
            try content.write(to: tmp, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp.path)
            guard isPrivateFile(tmp, mode: mode) else {
                try? fm.removeItem(at: tmp)
                return false
            }
            // 原子替换：避免半行或重复 password 行
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
            try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return isPrivateFile(url, mode: mode)
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
    }

    /// 确保隔离 HOME 与 Library/Preferences 均为 0700
    static func ensurePrivateDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let parent = dir.deletingLastPathComponent()
            if parent.path != dir.path && fm.fileExists(atPath: parent.path) {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            guard isPrivateFile(dir, mode: 0o700) else { return false }
        } catch {
            return false
        }
        return true
    }

    /// 校验文件权限恰好为期望值（或更严格，不含 group/other 位）
    static func isPrivateFile(_ url: URL, mode: Int = 0o600) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let perm = attrs[.posixPermissions] as? NSNumber else { return false }
        let p = perm.intValue
        return p == mode || ((p & ~mode) == 0 && (p & mode) == mode)
    }

    /// 清理 smb-home 目录里的 nsmb.conf 密码行（原子覆写为无密码模板），保留连接参数。
    /// 若目录或文件权限异常则无法安全读取，直接删除整个目录。
    @discardableResult
    static func scrubPassword(in smbHomeURL: URL, template: String) -> Bool {
        let fm = FileManager.default
        let rc = smbHomeURL.appendingPathComponent("Library/Preferences/nsmb.conf")
        guard fm.fileExists(atPath: rc.path) else { return true }
        guard isPrivateFile(smbHomeURL, mode: 0o700),
              isPrivateFile(rc.deletingLastPathComponent(), mode: 0o700),
              isPrivateFile(rc, mode: 0o600) else {
            try? fm.removeItem(at: smbHomeURL)
            return false
        }
        return writeAtomic(template, to: rc)
    }

    /// 删除整个隔离 HOME 目录
    static func removeSMBHome(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 启动时清理 smb-home-* 残留：含密码行直接整目录删除，其余清除密码行，
    /// 并修正目录权限到 0700 以防后续误用。
    static func cleanStaleSMBHomes(in supportDir: URL, template: String) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: supportDir.path) else { return 0 }
        var cleaned = 0
        for name in entries where name.hasPrefix("smb-home-") {
            let home = supportDir.appendingPathComponent(name, isDirectory: true)
            let rc = home.appendingPathComponent("Library/Preferences/nsmb.conf")
            var dirInfo: ObjCBool = false
            guard fm.fileExists(atPath: home.path, isDirectory: &dirInfo), dirInfo.boolValue else { continue }
            if let content = try? String(contentsOf: rc, encoding: .utf8),
               content.contains("password=") {
                removeSMBHome(home)
                cleaned += 1
                continue
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
            if fm.fileExists(atPath: rc.path) {
                _ = scrubPassword(in: home, template: template)
            }
            cleaned += 1
        }
        return cleaned
    }
}

/// 钥匙串读取结果：区分“未设置凭据”与“钥匙串读取失败”，避免后者被静默当作无密码。
enum SMBKeychainReadResult: Equatable {
    case found(String)
    case notFound
    case failed(OSStatus)
}

/// SMB 凭据只存 macOS 钥匙串，不进 config.json / rclone.conf / 进程 argv / 应用日志。
/// SFTP 凭据流程完全不动（仍使用 config.json + rclone obscure + rclone.conf）。
enum SMBKeychain {
    /// 供自动化测试注入写入失败钩子；生产环境为 nil。
    static var saveOverride: ((String, String) -> Bool)?
    /// 供自动化测试注入读取结果钩子；生产环境为 nil。
    static var readOverride: ((String) -> SMBKeychainReadResult)?
    /// 供自动化测试拦截删除钩子；生产环境为 nil，避免测试触碰真实钥匙串。
    static var deleteOverride: ((String) -> Bool)?
    private static let servicePrefix = "com.niufox.fourtftp.smb."

    private static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func save(password: String, for remoteName: String) -> Bool {
        if let saveOverride = saveOverride { return saveOverride(password, remoteName) }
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
        guard status == errSecSuccess else { return false }
        // 由 App 自身重新写入 kSecAttrAccessible，使钥匙串 ACL 绑定到当前 App 签名；
        // 避免由外部辅助进程写入的凭据在 ad-hoc 重签名后无法被当前 App 读取。
        _ = SecItemUpdate(base as CFDictionary,
                          [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as CFDictionary)
        return true
    }

    /// 读取钥匙串且保留失败原因：errSecItemNotFound 才是“未设置凭据”，其余错误都是读取失败。
    static func readResult(for remoteName: String) -> SMBKeychainReadResult {
        if let readOverride = readOverride { return readOverride(remoteName) }
        let service = ProtocolLogic.keychainService(for: remoteName)
        let account = ProtocolLogic.keychainAccount(for: remoteName)
        var q = query(service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                return .failed(status)
            }
            return .found(value)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
    }

    static func read(for remoteName: String) -> String? {
        if case .found(let value) = readResult(for: remoteName) { return value }
        return nil
    }

    @discardableResult
    static func delete(for remoteName: String) -> Bool {
        if let deleteOverride = deleteOverride { return deleteOverride(remoteName) }
        let status = SecItemDelete(
            query(service: ProtocolLogic.keychainService(for: remoteName),
                  account: ProtocolLogic.keychainAccount(for: remoteName)) as CFDictionary
        )
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
