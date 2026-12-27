import Foundation

/// 一台服务器 = 一块磁盘
struct ServerProfile: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// 用户给这块盘起的名字，同时作为挂载卷名与桌面快捷方式名称
    var name: String = ""
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    /// SFTP 密码（SMB 不使用此字段：SMB 凭据只存 macOS 钥匙串，绝不写入 config.json）
    var password: String = ""
    /// 后端协议；缺省 sftp，保证旧 config.json 零迁移兼容
    var protocolType: ServerProtocol = .sftp
    /// SMB 共享名（不含前导斜杠）；SFTP 下忽略
    var smbShare: String = ""
    /// 远程目录：SFTP 为绝对路径；SMB 为共享内子目录（可留空表示共享根目录）
    var remotePath: String = ""
    /// 本地 WebDAV 端口（每台一个，自动分配）
    var webdavPort: Int = 18099
    /// 是否启用自动挂载
    var enabled: Bool = true
    /// SMB 凭据待保存：用户提供了密码但钥匙串写入失败。在成功保存密码前禁止 guest 静默挂载，
    /// 且下次启动 startAll/tick 也不会把该条目降级为匿名 guest。
    var smbCredentialPending: Bool = false

    init() {}

    /// 兼容旧配置：缺 protocolType 时默认 sftp，其余字段照常解码
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        protocolType = try c.decodeIfPresent(ServerProtocol.self, forKey: .protocolType) ?? .sftp
        smbShare = try c.decodeIfPresent(String.self, forKey: .smbShare) ?? ""
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? ""
        webdavPort = try c.decodeIfPresent(Int.self, forKey: .webdavPort) ?? 18099
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        smbCredentialPending = try c.decodeIfPresent(Bool.self, forKey: .smbCredentialPending) ?? false
    }

    var isValid: Bool {
        ProtocolLogic.isValid(
            proto: protocolType,
            host: host,
            port: port,
            username: username,
            share: smbShare,
            remotePath: remotePath
        )
    }

    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { return n }
        if !host.isEmpty { return host }
        return "未命名"
    }

    /// 用作本地挂载目录名：去掉非法字符，中文保留
    var slugBase: String {
        var s = displayName
        if s.lowercased().hasSuffix(".local") { s = String(s.dropLast(6)) }
        let bad = CharacterSet(charactersIn: " /\\:*?\"<>|@#%^&()[]{}+=,;'`~\t\n\r")
        s = s.components(separatedBy: bad).filter { !$0.isEmpty }.joined(separator: "-")
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-. "))
        if s.isEmpty { s = "server" }
        if s.count > 32 { s = String(s.prefix(32)) }
        return s
    }
}

/// 磁盘上的配置集合。旧版单服务器配置会自动迁移成一条记录。
struct AppStore: Codable {
    var servers: [ServerProfile] = []

    /// 测试专用：注入临时 Application Support 目录，生产环境保持 nil，绝不读写用户真实配置。
    static var supportDirOverrideForTesting: URL?

    static var supportDir: URL {
        if let override = supportDirOverrideForTesting {
            try? FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            return override
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("4T FTP", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var fileURL: URL { supportDir.appendingPathComponent("config.json") }
    static var rcloneConfURL: URL { supportDir.appendingPathComponent("rclone.conf") }

    /// 兼容旧版的单服务器格式
    private struct LegacyConfig: Codable {
        var host: String?
        var port: Int?
        var username: String?
        var password: String?
        var remotePath: String?
    }

    /// 纯解码入口，供配置迁移测试直接调用（不触碰磁盘）
    static func decode(from data: Data) -> AppStore? {
        if let store = try? JSONDecoder().decode(AppStore.self, from: data) {
            return store
        }
        if let legacy = try? JSONDecoder().decode(LegacyConfig.self, from: data),
           let h = legacy.host, !h.isEmpty {
            var p = ServerProfile()
            p.name = h
            p.host = h
            p.port = legacy.port ?? 22
            p.username = legacy.username ?? ""
            p.password = legacy.password ?? ""
            p.remotePath = legacy.remotePath ?? ""
            var store = AppStore()
            store.servers = [p]
            return store
        }
        return nil
    }

    static func load() -> AppStore {
        guard let data = try? Data(contentsOf: fileURL) else { return AppStore() }
        let isNewFormat = (try? JSONDecoder().decode(AppStore.self, from: data)) != nil
        guard let store = decode(from: data) else { return AppStore() }
        // 仅当确实发生旧格式迁移时才回写文件
        if !isNewFormat { try? store.save() }
        return store
    }

    func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        try data.write(to: AppStore.fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: AppStore.fileURL.path)
    }
}
