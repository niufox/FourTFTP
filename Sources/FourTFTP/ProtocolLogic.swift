import Foundation
import Darwin

/// SMB 共享名校验失败原因（驱动三语可操作提示）
enum SMBShareIssue: String, Equatable {
    case empty
    case looksLikeIP
    case illegalChars

    /// 中文原文键，由 L10n 翻译成当前语言
    var messageKey: String {
        switch self {
        case .empty: return "SMB 共享名不能为空，请填写 NAS 上设置的共享名（例如 NIU）"
        case .looksLikeIP: return "共享名不能是 IP 地址，请填写 NAS 上的共享名（例如 NIU），地址请填在「地址」栏"
        case .illegalChars: return "共享名含非法字符（如 / \\ @ : 或 $），请只使用字母、数字、空格、._-() 或中文"
        }
    }
}

/// 服务器后端协议。rawValue 直接写入 config.json，缺省即 sftp（旧配置零迁移）。
enum ServerProtocol: String, Codable, CaseIterable, Identifiable {
    case sftp
    case smb

    var id: String { rawValue }

    /// 展示给用户的协议名（作为本地化字典的键）
    var displayKey: String {
        switch self {
        case .sftp: return "SFTP"
        case .smb: return "SMB（NAS 共享）"
        }
    }
}

/// 与界面无关的纯协议逻辑：配置片段、守护进程参数、默认端口、远端路径与配置解码。
/// 仅依赖 Foundation，可由 swiftc 直接编译测试，不依赖 SwiftUI / SwiftPM。
enum ProtocolLogic {

    static func defaultPort(for proto: ServerProtocol) -> Int {
        switch proto {
        case .sftp: return 22
        case .smb: return 445
        }
    }

    /// 生成一段 rclone.conf；只用于 SFTP，SMB 不再经过 rclone。
    /// 密码必须已经过 rclone obscure 处理，本函数绝不接触明文密码。
    static func rcloneConfSection(
        remoteName: String,
        proto: ServerProtocol,
        host: String,
        port: Int,
        username: String,
        obscuredPassword: String
    ) -> String {
        // 与改动前逐字节一致，保证旧 SFTP 流程零回归
        return """
        [\(remoteName)]
        type = sftp
        host = \(host)
        user = \(username)
        port = \(port)
        pass = \(obscuredPassword)
        shell_type = unix
        md5sum_command = md5sum
        sha1sum_command = sha1sum

        """
    }

    /// 组装 SFTP 的 rclone serve webdav 参数（SMB 不使用该函数，逐字节保持原样）。
    static func daemonArguments(
        remoteSpec: String,
        proto: ServerProtocol,
        confPath: String,
        webdavPort: Int
    ) -> [String] {
        [
            "serve", "webdav", remoteSpec,
            "--config", confPath,
            "--addr", "127.0.0.1:\(webdavPort)",
            "--vfs-cache-mode", "writes",
            "--vfs-cache-max-size", "50G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "15s",
            "--sftp-concurrency", "8",
            "--transfers", "8", "--checkers", "8",
            "--log-level", "INFO"
        ]
    }

    /// 构造 SFTP 远端路径：`<remote>:<remotePath>`（保持原有拼接方式，不改动用户已有的路径写法）。
    static func remoteSpec(
        remoteName: String,
        proto: ServerProtocol,
        share: String,
        remotePath: String
    ) -> String {
        "\(remoteName):\(remotePath)"
    }

    // MARK: - SMB 共享名校验与原生 smbfs 参数

    /// SMB 共享名允许的字符集：字母、数字、空格、中文等 Unicode 字母，以及 `._-()`。
    /// 拒绝路径分隔符、URL 分隔符、`@`、控制字符、USD 共享（`C$`）以及 IPv4/IPv6 地址。
    private static let shareAllowed = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: " ._-()"))

    /// 校验 SMB 共享名；失败原因用于三语可操作提示。
    static func validateSMBShare(_ raw: String) -> SMBShareIssue? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.isEmpty { return .empty }
        if isIPAddress(s) || isIPAddress(s.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) {
            return .looksLikeIP
        }
        if s == "." || s == ".." { return .illegalChars }
        if s.hasSuffix("$") { return .illegalChars }
        guard s.unicodeScalars.allSatisfy({ shareAllowed.contains($0) }) else {
            return .illegalChars
        }
        guard s.count <= 80 else { return .illegalChars }
        return nil
    }

    /// 判断字符串是否为 IPv4 或 IPv6 地址（含方括号写法），防止把主机 IP 当共享名。
    static func isIPAddress(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return false }
        // inet_pton 同时识别 IPv4 与 IPv6，不依赖 DNS
        for family in [AF_INET, AF_INET6] {
            var buf = [CChar](repeating: 0, count: 64)
            if inet_pton(family, t, &buf) == 1 { return true }
        }
        return false
    }

    /// SMB 共享内子目录规范化：去掉首尾空白与斜杠，拒绝路径遍历。
    /// 只用于挂载点下的软链目标，绝不拼进 mount_smbfs 的 share URL。
    static func cleanSMBAliasSubpath(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.isEmpty { return nil }
        let parts = s.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// 桌面软链指向的实际路径：挂载 share 后，子目录作为挂载点下的软链暴露。
    /// 返回 nil 表示指向 share 根目录。
    static func smbAliasTargetPath(mountPoint: String, remotePath: String) -> String? {
        guard let sub = cleanSMBAliasSubpath(remotePath) else { return nil }
        let base = mountPoint.hasPrefix("/") ? mountPoint : "/" + mountPoint
        let cleanBase = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/\(cleanBase)/\(sub)"
    }

    /// 拼接原生 smbfs 挂载 URL：`//user@host[:port]/share`，不含密码、不含子目录。
    /// mount_smbfs(8) 的 URL 只到 share 一级；非 445 端口写在服务器段 `host:port`，
    /// 已实测 macOS SMBClient 会连该端口（nsmb.conf 的 addr=host:port 不接受端口）。
    static func smbfsMountSource(
        host: String,
        port: Int,
        username: String,
        share: String,
        remotePath: String
    ) -> String {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)?
            .replacingOccurrences(of: "/", with: "%2F")
            .replacingOccurrences(of: "@", with: "%40") ?? ""
        let cleanShare = share.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let pctAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/@:$"))
        let encShare = cleanShare.addingPercentEncoding(withAllowedCharacters: pctAllowed) ?? ""
        // host 可能是 IPv6 字面量（含冒号），需要方括号后才能写 :port
        let hostPart = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        let hostPort = (port > 0 && port != 445) ? "\(hostPart):\(port)" : hostPart
        let userPart = cleanUser.isEmpty ? "" : "\(cleanUser)@"
        // remotePath 是共享内子目录，由 smbAliasTargetPath 在挂载点下以软链暴露，不进 URL
        _ = remotePath
        return "//\(userPart)\(hostPort)/\(encShare)"
    }

    /// 从挂载点绝对路径推导 app 管理的挂载名（~/Mounts 下的最后一段）。
    /// 与 AppModel.uniqueSlug / ServerMount.mountPoint 使用同一规则，供孤儿挂载清理统一命名。
    static func smbManagedSlug(fromMountPoint path: String) -> String? {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return nil }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[parts.count - 2] == "Mounts" else { return nil }
        let name = String(parts[parts.count - 1])
        return name.isEmpty ? nil : name
    }

    /// 唯一化同名挂载名：已知名称不区分大小写去重，冲突时追加 -2、-3 …。
    /// 与 AppModel.uniqueSlug 保持一致，避免真实挂载点与清理判定命名分叉。
    static func uniqueSlug(_ base: String, used: inout Set<String>) -> String {
        var candidate = base
        var n = 2
        while used.contains(candidate.lowercased()) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    /// 判断 ~/Mounts 下的挂载点是否属于本 app 管理的配置。
    /// 以真实挂载点名（而非未经唯一化的 slugBase）匹配，防止重复名称/后缀 -2 的挂载被误当孤儿卸载。
    static func isManagedSMBMount(name: String, configuredSlugs: Set<String>) -> Bool {
        let lower = name.lowercased()
        if configuredSlugs.contains(lower) { return true }
        for base in configuredSlugs {
            if lower.hasPrefix(base + "-") {
                let suffix = String(lower.dropFirst(base.count + 1))
                if !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
            }
        }
        return false
    }

    /// 构造 mount_smbfs 命令参数；不含明文密码、不含代理环境变量。
    /// `-N` 禁止密码提示，`-o nobrowse,soft` 避免 Finder 卡死，并复用系统已建立的会话。
    static func smbfsArguments(mountSource: String, mountPoint: String) -> [String] {
        ["-N", "-o", "nobrowse,soft", mountSource, mountPoint]
    }

    /// 为 smbfs 构造隔离的 nsmb.conf（供 HOME 重定向给 SMBClient 读取）。
    /// 内容只有连接参数，绝不含密码；自定义端口由 smbfsMountSource 的 URL 服务器段传递。
    static func smbfsRcfile(host: String, port: Int) -> String {
        _ = (host, port)
        return ["[default]", "minauth=ntlmv2", "soft=yes", "notify_off=yes"].joined(separator: "\n") + "\n"
    }

    /// 隔离 HOME 的 nsmb.conf 含密码行版本：密码只放在 [SERVER] 段，认证期间短暂存在。
    /// 完整原子覆写而非追加，避免半行或重复 password 行。
    static func smbfsRcfileWithPassword(host: String, port: Int, password: String) -> String {
        let base = smbfsRcfile(host: host, port: port)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let cleanPassword = password.replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        return base + "\n[\(cleanHost)]\npassword=\(cleanPassword)\n"
    }

    /// Keychain 凭据项的服务名/账号名，按服务器 UUID 稳定生成。
    static func keychainService(for remoteName: String) -> String {
        "com.niufox.fourtftp.smb.\(remoteName)"
    }

    /// Keychain 账号名（仅标识用，不写入明文密码）。
    static func keychainAccount(for remoteName: String) -> String {
        "smb-\(remoteName)"
    }

    /// 表单校验：SFTP 要求远程目录；SMB 要求合法共享名，共享内子目录可留空。
    static func isValid(
        proto: ServerProtocol,
        host: String,
        port: Int,
        username: String,
        share: String,
        remotePath: String
    ) -> Bool {
        let hostOK = !host.trimmingCharacters(in: .whitespaces).isEmpty
        let portOK = port > 0 && port < 65536
        let userOK = !username.trimmingCharacters(in: .whitespaces).isEmpty
        guard hostOK, portOK, userOK else { return false }
        switch proto {
        case .sftp:
            return !remotePath.trimmingCharacters(in: .whitespaces).isEmpty
        case .smb:
            return validateSMBShare(share) == nil
        }
    }

    /// 解码 config.json：兼容带协议字段的新格式、缺协议字段的旧格式与旧版单服务器格式。
    static func decodeConfig(from data: Data) -> AppStore? {
        AppStore.decode(from: data)
    }
}
