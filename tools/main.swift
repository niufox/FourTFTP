import Foundation

// 纯 Foundation 测试：swiftc Sources/FourTFTP/ProtocolLogic.swift Sources/FourTFTP/AppConfig.swift
//                      Sources/FourTFTP/Localization.swift tools/protocol_logic_test.swift -o /tmp/protocol_logic_test
// 不依赖 SwiftUI / SwiftPM / XCTest。

private var passed = 0
private var failed = 0

func check(_ cond: Bool, _ name: String) {
    if cond {
        passed += 1
        print("PASS  \(name)")
    } else {
        failed += 1
        print("FAIL  \(name)")
    }
}

func checkEqual<T: Equatable>(_ a: T, _ b: T, _ name: String) {
    check(a == b, "\(name)  (got: \(a), want: \(b))")
}

// MARK: - 1. 默认端口

checkEqual(ProtocolLogic.defaultPort(for: .sftp), 22, "SFTP 默认端口 22")
checkEqual(ProtocolLogic.defaultPort(for: .smb), 445, "SMB 默认端口 445")
checkEqual(ServerProfile().port, 22, "ServerProfile 默认端口 22")
checkEqual(ServerProfile().protocolType, .sftp, "ServerProfile 默认协议 sftp")

// MARK: - 2. rclone.conf 片段（旧 SFTP 行为零回归）

let sftpConf = ProtocolLogic.rcloneConfSection(
    remoteName: "srv_12345678", proto: .sftp, host: "10.0.0.2",
    port: 2222, username: "alice", obscuredPassword: "OBSCURED_TOKEN"
)
let expectedSftpConf = """
[srv_12345678]
type = sftp
host = 10.0.0.2
user = alice
port = 2222
pass = OBSCURED_TOKEN
shell_type = unix
md5sum_command = md5sum
sha1sum_command = sha1sum

"""
checkEqual(sftpConf, expectedSftpConf, "SFTP 配置片段与改动前逐字节一致")
check(sftpConf.contains("shell_type = unix"), "SFTP 含 shell_type")
check(sftpConf.contains("md5sum_command = md5sum"), "SFTP 含 md5sum_command")
check(sftpConf.contains("sha1sum_command = sha1sum"), "SFTP 含 sha1sum_command")

// MARK: - 3. rclone.conf 片段（SMB）

let smbConf = ProtocolLogic.rcloneConfSection(
    remoteName: "srv_abcdef12", proto: .smb, host: "memospace",
    port: 445, username: "nasuser", obscuredPassword: "OBSCURED_TOKEN"
)
let expectedSmbConf = """
[srv_abcdef12]
type = smb
host = memospace
user = nasuser
port = 445
pass = OBSCURED_TOKEN

"""
checkEqual(smbConf, expectedSmbConf, "SMB 配置片段字段与格式正确")
check(smbConf.contains("type = smb"), "SMB 含 type = smb")
check(smbConf.contains("port = 445"), "SMB 含 port = 445")
check(!smbConf.contains("shell_type"), "SMB 不含 shell_type")
check(!smbConf.contains("md5sum"), "SMB 不含 md5sum")
check(!smbConf.contains("sha1sum"), "SMB 不含 sha1sum")
check(!smbConf.contains("SECRET_PLAIN"), "配置片段不接受明文密码标记")

// MARK: - 4. daemon 参数（SFTP 零回归）

let sftpArgs = ProtocolLogic.daemonArguments(
    remoteSpec: "srv_12345678:/data/ftp", proto: .sftp,
    confPath: "/tmp/rclone.conf", webdavPort: 18099
)
let expectedSftpArgs = [
    "serve", "webdav", "srv_12345678:/data/ftp",
    "--config", "/tmp/rclone.conf",
    "--addr", "127.0.0.1:18099",
    "--vfs-cache-mode", "writes",
    "--vfs-cache-max-size", "50G",
    "--vfs-cache-max-age", "24h",
    "--dir-cache-time", "15s",
    "--sftp-concurrency", "8",
    "--transfers", "8", "--checkers", "8",
    "--log-level", "INFO"
]
checkEqual(sftpArgs, expectedSftpArgs, "SFTP daemon 参数与改动前逐项一致")

// MARK: - 5. daemon 参数（SMB）

let smbSpec = ProtocolLogic.remoteSpec(
    remoteName: "srv_abcdef12", proto: .smb, share: "myshare", remotePath: "photos/2026"
)
let smbArgs = ProtocolLogic.daemonArguments(
    remoteSpec: smbSpec, proto: .smb,
    confPath: "/tmp/rclone.conf", webdavPort: 18100
)
checkEqual(smbSpec, "srv_abcdef12:myshare/photos/2026", "SMB remoteSpec 含 share 与子目录")
check(!smbArgs.contains("--sftp-concurrency"), "SMB 不含 --sftp-concurrency")
check(smbArgs.contains("srv_abcdef12:myshare/photos/2026"), "SMB daemon 参数使用含 share 的 remoteSpec")
check(smbArgs.contains("--vfs-cache-mode"), "SMB 保留 vfs-cache-mode")
check(smbArgs.contains("--transfers"), "SMB 保留 transfers")
check(smbArgs.contains("--checkers"), "SMB 保留 checkers")
check(smbArgs.contains("--dir-cache-time"), "SMB 保留 dir-cache-time")
check(smbArgs.contains("--addr") && smbArgs.contains("127.0.0.1:18100"), "SMB 保留回环 addr")

// MARK: - 6. remoteSpec 构造边界

checkEqual(
    ProtocolLogic.remoteSpec(remoteName: "r1", proto: .sftp, share: "ignored", remotePath: "/data/ftp"),
    "r1:/data/ftp", "SFTP remoteSpec 忽略 share 字段"
)
checkEqual(
    ProtocolLogic.remoteSpec(remoteName: "r1", proto: .smb, share: "  /share/  ", remotePath: ""),
    "r1:share", "SMB 空子目录指向共享根目录并清理斜杠"
)
checkEqual(
    ProtocolLogic.remoteSpec(remoteName: "r1", proto: .smb, share: "share", remotePath: "/a/b/"),
    "r1:share/a/b", "SMB 子目录前后斜杠被规范化"
)

// MARK: - 7. 表单校验

check(ProtocolLogic.isValid(proto: .sftp, host: "h", port: 22, username: "u", share: "", remotePath: "/data"),
      "SFTP 校验通过")
check(!ProtocolLogic.isValid(proto: .sftp, host: "h", port: 22, username: "u", share: "", remotePath: ""),
      "SFTP 缺远程目录不通过")
check(ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 445, username: "u", share: "s", remotePath: ""),
      "SMB 校验通过（子目录可空）")
check(!ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 445, username: "u", share: "", remotePath: "/x"),
      "SMB 缺共享名不通过")
check(!ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 0, username: "u", share: "s", remotePath: ""),
      "非法端口不通过")

// MARK: - 8. 旧配置解码 / 迁移

func json(_ s: String) -> Data { s.data(using: .utf8)! }

let legacySingle = """
{"host":"10.0.0.2","port":2222,"username":"alice","password":"pw","remotePath":"/data/ftp"}
"""
if let store = ProtocolLogic.decodeConfig(from: json(legacySingle)) {
    checkEqual(store.servers.count, 1, "旧版单服务器配置迁移为 1 条")
    let p = store.servers[0]
    checkEqual(p.host, "10.0.0.2", "旧版单服务器 host 保留")
    checkEqual(p.port, 2222, "旧版单服务器 port 保留")
    checkEqual(p.username, "alice", "旧版单服务器 username 保留")
    checkEqual(p.password, "pw", "旧版单服务器 password 保留")
    checkEqual(p.remotePath, "/data/ftp", "旧版单服务器 remotePath 保留")
    checkEqual(p.protocolType, .sftp, "旧版单服务器默认 sftp")
} else {
    check(false, "旧版单服务器配置迁移为 1 条（解码失败）")
}

let legacyMulti = """
{"servers":[{"id":"00000000-0000-0000-0000-000000000001","name":"4T 盘","host":"10.0.0.2","port":2222,"username":"alice","password":"pw","remotePath":"/data/ftp","webdavPort":18105,"enabled":false}]}
"""
if let store = ProtocolLogic.decodeConfig(from: json(legacyMulti)) {
    checkEqual(store.servers.count, 1, "旧版 servers 数组配置解码")
    let p = store.servers[0]
    checkEqual(p.id, UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, "旧配置 id 保留")
    checkEqual(p.name, "4T 盘", "旧配置 name 保留")
    checkEqual(p.host, "10.0.0.2", "旧配置 host 保留")
    checkEqual(p.port, 2222, "旧配置 port 保留")
    checkEqual(p.username, "alice", "旧配置 username 保留")
    checkEqual(p.password, "pw", "旧配置 password 保留")
    checkEqual(p.remotePath, "/data/ftp", "旧配置 remotePath 保留")
    checkEqual(p.webdavPort, 18105, "旧配置 webdavPort 保留")
    checkEqual(p.enabled, false, "旧配置 enabled 保留")
    checkEqual(p.protocolType, .sftp, "旧配置缺 protocolType 默认 sftp")
    checkEqual(p.smbShare, "", "旧配置缺 smbShare 默认空")
    check(p.isValid, "旧配置 isValid 为 true")
    // 重新编码后应包含 protocolType = sftp，且其它字段一个不少
    let reencoded = try! JSONEncoder().encode(store)
    let obj = try! JSONSerialization.jsonObject(with: reencoded) as! [String: Any]
    let arr = obj["servers"] as! [[String: Any]]
    checkEqual(arr[0]["protocolType"] as? String, "sftp", "回写配置带 protocolType = sftp")
    checkEqual(arr[0]["remotePath"] as? String, "/data/ftp", "回写配置保留 remotePath")
    checkEqual(arr[0]["webdavPort"] as? Int, 18105, "回写配置保留 webdavPort")
} else {
    check(false, "旧版 servers 数组配置解码（解码失败）")
}

let newMixed = """
{"servers":[
  {"name":"ssh","host":"10.0.0.2","port":22,"username":"u","password":"p","remotePath":"/x","protocolType":"sftp"},
  {"name":"nas","host":"memospace","port":445,"username":"n","password":"p","smbShare":"share","remotePath":"sub","protocolType":"smb"}
]}
"""
if let store = ProtocolLogic.decodeConfig(from: json(newMixed)) {
    checkEqual(store.servers.count, 2, "混合协议配置解码 2 条")
    checkEqual(store.servers[0].protocolType, .sftp, "混合配置第一条 sftp")
    checkEqual(store.servers[1].protocolType, .smb, "混合配置第二条 smb")
    checkEqual(store.servers[1].smbShare, "share", "混合配置 SMB 共享名保留")
    checkEqual(
        ProtocolLogic.remoteSpec(remoteName: "r2", proto: store.servers[1].protocolType,
                                 share: store.servers[1].smbShare, remotePath: store.servers[1].remotePath),
        "r2:share/sub", "混合配置 SMB remoteSpec 正确"
    )
} else {
    check(false, "混合协议配置解码 2 条（解码失败）")
}

let badProto = """
{"servers":[{"host":"h","port":22,"username":"u","remotePath":"/x","protocolType":"ftp"}]}
"""
check(ProtocolLogic.decodeConfig(from: json(badProto)) == nil, "未知协议值不静默当作 sftp")

// MARK: - 9. 三语本地化完整性（解析 Localization.swift 的 en / ru 两个字典块，确保未翻漏）

let newKeys = [
    "协议", "SFTP", "SMB（NAS 共享）",
    "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（端口 445）。",
    "共享名", "在 NAS 管理 App 中查看，例如 share",
    "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。",
    "子目录",
    "共享内子目录，可留空表示共享根目录",
    "✗ 连不上 SMB：检查 445 端口、NAS 的 SMB 开关与账号密码"
]

let locSource = (try? String(contentsOfFile: "Sources/FourTFTP/Localization.swift", encoding: .utf8)) ?? ""
func section(_ marker: String) -> String {
    guard let start = locSource.range(of: marker) else { return "" }
    let rest = locSource[start.upperBound...]
    // 字典块以 "\n    ]" 结束
    if let end = rest.range(of: "\n    ]") {
        return String(rest[..<end.lowerBound])
    }
    return String(rest)
}
let enSection = section("private static let en: [String: String] = [")
let ruSection = section("private static let ru: [String: String] = [")
check(!enSection.isEmpty && !ruSection.isEmpty, "找到 en / ru 本地化字典")

for key in newKeys {
    let escaped = key.replacingOccurrences(of: "\"", with: "\\\"")
    // 键以 `"<中文>":` 形式出现（允许跨行值）
    check(enSection.contains("\"\(escaped)\":"), "英文翻译存在: \(key)")
    check(ruSection.contains("\"\(escaped)\":"), "俄文翻译存在: \(key)")
}
check(enSection.contains("\"SFTP\": \"SFTP (SSH)\""), "英文 SFTP 选项有本地化说明")
check(ruSection.contains("\"SMB（NAS 共享）\": \"SMB (общий ресурс NAS)\""), "俄文 SMB 选项含 NAS 说明")
check(enSection.contains("\"✗ 连不上 SMB"), "英文 SMB 连不上提示已翻")
check(ruSection.contains("\"✗ 连不上 SMB"), "俄文 SMB 连不上提示已翻")

print("")
print("RESULT: \(passed) PASS, \(failed) FAIL")
exit(failed == 0 ? 0 : 1)
