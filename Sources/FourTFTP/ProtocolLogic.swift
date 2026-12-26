import Foundation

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

    /// 生成一段 rclone.conf；密码必须已经过 rclone obscure 处理，本函数绝不接触明文密码。
    static func rcloneConfSection(
        remoteName: String,
        proto: ServerProtocol,
        host: String,
        port: Int,
        username: String,
        obscuredPassword: String
    ) -> String {
        switch proto {
        case .sftp:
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
        case .smb:
            // SMB 后端不认 shell_type / md5sum_command / sha1sum_command
            return """
            [\(remoteName)]
            type = smb
            host = \(host)
            user = \(username)
            port = \(port)
            pass = \(obscuredPassword)

            """
        }
    }

    /// 组装 rclone serve webdav 参数；SMB 下去掉 SFTP 专有的 --sftp-concurrency。
    static func daemonArguments(
        remoteSpec: String,
        proto: ServerProtocol,
        confPath: String,
        webdavPort: Int
    ) -> [String] {
        var args: [String] = [
            "serve", "webdav", remoteSpec,
            "--config", confPath,
            "--addr", "127.0.0.1:\(webdavPort)",
            "--vfs-cache-mode", "writes",
            "--vfs-cache-max-size", "50G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "15s"
        ]
        if proto == .sftp {
            args += ["--sftp-concurrency", "8"]
        }
        args += [
            "--transfers", "8", "--checkers", "8",
            "--log-level", "INFO"
        ]
        return args
    }

    /// 构造 rclone 远端路径：SFTP 为 `<remote>:<remotePath>`，SMB 为 `<remote>:<share>[/<subpath>]`。
    static func remoteSpec(
        remoteName: String,
        proto: ServerProtocol,
        share: String,
        remotePath: String
    ) -> String {
        switch proto {
        case .sftp:
            // 保持原有拼接方式，不改动用户已有的路径写法
            return "\(remoteName):\(remotePath)"
        case .smb:
            let cleanShare = share.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let cleanSub = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if cleanSub.isEmpty {
                return "\(remoteName):\(cleanShare)"
            }
            return "\(remoteName):\(cleanShare)/\(cleanSub)"
        }
    }

    /// 表单校验：SFTP 要求远程目录；SMB 要求共享名，共享内子目录可留空。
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
            return !share.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// 解码 config.json：兼容带协议字段的新格式、缺协议字段的旧格式与旧版单服务器格式。
    static func decodeConfig(from data: Data) -> AppStore? {
        AppStore.decode(from: data)
    }
}
