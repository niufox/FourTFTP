import Foundation

/// 服务器配置：保存在 ~/Library/Application Support/4T FTP/config.json（权限 600）
/// 源码里不包含任何真实地址与凭据。
struct AppConfig: Codable, Equatable {
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var password: String = ""
    var remotePath: String = ""

    var isValid: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && port > 0 && port < 65536
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !remotePath.trimmingCharacters(in: .whitespaces).isEmpty
    }

    static var supportDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("4T FTP", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var fileURL: URL { supportDir.appendingPathComponent("config.json") }
    static var rcloneConfURL: URL { supportDir.appendingPathComponent("rclone.conf") }

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: fileURL),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return cfg
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: AppConfig.fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: AppConfig.fileURL.path)
    }
}
