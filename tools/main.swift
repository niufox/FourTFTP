import Foundation

// 纯 Foundation 测试：swiftc Sources/FourTFTP/ProtocolLogic.swift Sources/FourTFTP/AppConfig.swift
//                      Sources/FourTFTP/Localization.swift tools/main.swift -o /tmp/protocol_logic_test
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
check(!sftpConf.contains("type = smb"), "SFTP 配置片段不含 smb 类型")

// MARK: - 3. SMB 不再经过 rclone.conf / WebDAV

let smbConf = ProtocolLogic.rcloneConfSection(
    remoteName: "srv_abcdef12", proto: .smb, host: "memospace",
    port: 445, username: "nasuser", obscuredPassword: "OBSCURED_TOKEN"
)
checkEqual(smbConf, expectedSftpConf.replacingOccurrences(of: "srv_12345678", with: "srv_abcdef12")
            .replacingOccurrences(of: "10.0.0.2", with: "memospace")
            .replacingOccurrences(of: "2222", with: "445")
            .replacingOccurrences(of: "alice", with: "nasuser"),
           "SMB 调用 rcloneConfSection 时仍产出纯 SFTP 片段（调用方已排除 SMB）")
check(!smbConf.contains("type = smb"), "rclone.conf 片段不再包含 smb 后端类型")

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

// MARK: - 5. SMB 原生 smbfs 参数构造（不含密码、不含 rclone）

let smbSource = ProtocolLogic.smbfsMountSource(
    host: "192.168.10.100", port: 445, username: "niufox", share: "NIU", remotePath: "photos/2026"
)
checkEqual(smbSource, "//niufox@192.168.10.100/NIU/photos/2026", "SMB 原生挂载源含 host/share/子目录")
check(!smbSource.contains(":"), "SMB 挂载源不含端口或密码分隔符")
let smbArgs = ProtocolLogic.smbfsArguments(
    mountSource: smbSource, mountPoint: "/Users/niufox/Mounts/NAS"
)
checkEqual(smbArgs, ["-N", "-o", "nobrowse,soft", smbSource, "/Users/niufox/Mounts/NAS"],
           "mount_smbfs 参数构造正确（-N、nobrowse、soft）")
check(!smbArgs.joined(separator: " ").contains("SECRET_PLAIN"), "mount_smbfs argv 不含明文密码")
check(!smbArgs.contains("serve") && !smbArgs.contains("webdav"), "SMB 挂载不经过 rclone WebDAV")
check(ProtocolLogic.smbfsArguments(mountSource: smbSource, mountPoint: "/x").contains("-N"),
      "smbfs 使用 -N 禁止交互密码提示")

// nsmb.conf 参数模板（不含密码）
let rc445 = ProtocolLogic.smbfsRcfile(host: "192.168.10.100", port: 445)
check(rc445.contains("[default]") && rc445.contains("minauth=ntlmv2"), "nsmb.conf 含 [default] 安全默认项")
check(!rc445.contains("addr=") && !rc445.contains("password="), "445 端口 nsmb.conf 无 addr 与密码行")
let rc1445 = ProtocolLogic.smbfsRcfile(host: "nas.local", port: 1445)
check(rc1445.contains("[nas.local]") && rc1445.contains("addr=nas.local:1445"),
      "非 445 端口通过 [SERVER] addr 指定自定义端口")
check(!rc1445.contains("password="), "nsmb.conf 模板绝不含明文密码")
checkEqual(ProtocolLogic.keychainService(for: "srv_78D2EDBC"), "com.niufox.fourtftp.smb.srv_78D2EDBC",
           "钥匙串服务名按 remoteName 稳定生成")
checkEqual(ProtocolLogic.keychainAccount(for: "srv_78D2EDBC"), "smb-srv_78D2EDBC",
           "钥匙串账号名不含凭据")

// MARK: - 6. remoteSpec 构造边界（SFTP 零回归；SMB 不再拼接 remoteSpec）

checkEqual(
    ProtocolLogic.remoteSpec(remoteName: "r1", proto: .sftp, share: "ignored", remotePath: "/data/ftp"),
    "r1:/data/ftp", "SFTP remoteSpec 忽略 share 字段"
)
checkEqual(
    ProtocolLogic.remoteSpec(remoteName: "r1", proto: .smb, share: "share", remotePath: ""),
    "r1:", "SMB 不再使用 rclone remoteSpec（仅保留兼容入口）"
)

// MARK: - 7. 表单校验与 SMB 共享名合法性

check(ProtocolLogic.isValid(proto: .sftp, host: "h", port: 22, username: "u", share: "", remotePath: "/data"),
      "SFTP 校验通过")
check(!ProtocolLogic.isValid(proto: .sftp, host: "h", port: 22, username: "u", share: "", remotePath: ""),
      "SFTP 缺远程目录不通过")
check(ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 445, username: "u", share: "NIU", remotePath: ""),
      "SMB 校验通过（合法共享名、子目录可空）")
check(ProtocolLogic.isValid(proto: .smb, host: "192.168.10.100", port: 445, username: "u", share: "家庭共享", remotePath: ""),
      "SMB 允许中文共享名")
checkEqual(ProtocolLogic.validateSMBShare(""), SMBShareIssue.empty, "拒绝空共享名")
checkEqual(ProtocolLogic.validateSMBShare("   "), SMBShareIssue.empty, "拒绝纯空白共享名")
checkEqual(ProtocolLogic.validateSMBShare("192.168.10.100"), SMBShareIssue.looksLikeIP, "拒绝 IPv4 当共享名")
checkEqual(ProtocolLogic.validateSMBShare("::1"), SMBShareIssue.looksLikeIP, "拒绝 IPv6 当共享名")
checkEqual(ProtocolLogic.validateSMBShare("[fe80::1]"), SMBShareIssue.looksLikeIP, "拒绝方括号 IPv6 当共享名")
checkEqual(ProtocolLogic.validateSMBShare("a/b"), SMBShareIssue.illegalChars, "拒绝斜杠")
checkEqual(ProtocolLogic.validateSMBShare("a@b"), SMBShareIssue.illegalChars, "拒绝 @")
checkEqual(ProtocolLogic.validateSMBShare("a:b"), SMBShareIssue.illegalChars, "拒绝冒号")
checkEqual(ProtocolLogic.validateSMBShare("C$"), SMBShareIssue.illegalChars, "拒绝管理共享 $")
checkEqual(ProtocolLogic.validateSMBShare(".."), SMBShareIssue.illegalChars, "拒绝路径遍历")
checkEqual(ProtocolLogic.validateSMBShare(String(repeating: "a", count: 81)), SMBShareIssue.illegalChars,
           "拒绝超长共享名")
checkEqual(ProtocolLogic.validateSMBShare("NIU"), nil, "NIU 是合法共享名")
checkEqual(ProtocolLogic.validateSMBShare("  /NIU/  "), nil, "共享名去除首尾空白与斜杠后合法")
checkEqual(ProtocolLogic.validateSMBShare("家庭共享"), nil, "中文共享名合法")
checkEqual(ProtocolLogic.validateSMBShare("my.share_2026-(1)"), nil, "含常见标点的共享名合法")
check(ProtocolLogic.isIPAddress("192.168.10.100") && !ProtocolLogic.isIPAddress("nas.local"),
      "IPv4 识别准确且不误判域名")
check(!ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 445, username: "u",
                             share: "192.168.10.100", remotePath: ""), "SMB IP 当共享名不通过校验")
check(!ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 445, username: "u",
                             share: "bad/share", remotePath: ""), "SMB 非法字符共享名不通过校验")
check(!ProtocolLogic.isValid(proto: .smb, host: "memospace", port: 0, username: "u",
                             share: "NIU", remotePath: ""), "非法端口不通过")
checkEqual(ProtocolLogic.smbfsMountSource(host: "192.168.10.100", port: 445, username: "u",
                                          share: "家庭共享", remotePath: ""),
           "//u@192.168.10.100/%E5%AE%B6%E5%BA%AD%E5%85%B1%E4%BA%AB", "中文共享名按 URL 编码")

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
  {"name":"nas","host":"memospace","port":445,"username":"n","password":"","smbShare":"NIU","remotePath":"sub","protocolType":"smb"}
]}
"""
if let store = ProtocolLogic.decodeConfig(from: json(newMixed)) {
    checkEqual(store.servers.count, 2, "混合协议配置解码 2 条")
    checkEqual(store.servers[0].protocolType, .sftp, "混合配置第一条 sftp")
    checkEqual(store.servers[1].protocolType, .smb, "混合配置第二条 smb")
    checkEqual(store.servers[1].smbShare, "NIU", "混合配置 SMB 共享名保留")
    checkEqual(store.servers[1].password, "", "SMB 配置不保存明文密码")
    check(store.servers[1].isValid, "混合配置 SMB 条目有效")
    checkEqual(
        ProtocolLogic.smbfsMountSource(host: store.servers[1].host, port: store.servers[1].port,
                                       username: store.servers[1].username, share: store.servers[1].smbShare,
                                       remotePath: store.servers[1].remotePath),
        "//n@memospace/NIU/sub", "混合配置 SMB 原生挂载源正确"
    )
    checkEqual(
        ProtocolLogic.remoteSpec(remoteName: "r1", proto: store.servers[0].protocolType,
                                 share: store.servers[0].smbShare, remotePath: store.servers[0].remotePath),
        "r1:/x", "混合配置 SFTP remoteSpec 正确"
    )
    checkEqual(
        ProtocolLogic.daemonArguments(remoteSpec: "r1:/x", proto: .sftp,
                                      confPath: "/tmp/rclone.conf", webdavPort: 18099),
        expectedSftpArgs.map { $0 == "srv_12345678:/data/ftp" ? "r1:/x" : $0 },
        "混合配置中 SFTP daemon 参数零回归"
    )
} else {
    check(false, "混合协议配置解码 2 条（解码失败）")
}

let badProto = """
{"servers":[{"host":"h","port":22,"username":"u","remotePath":"/x","protocolType":"ftp"}]}
"""
check(ProtocolLogic.decodeConfig(from: json(badProto)) == nil, "未知协议值不静默当作 sftp")

// MARK: - 9. 三语本地化完整性（解析 Localization.swift 的 en / ru 两个字典块，确保未翻漏）

let locSource = (try? String(contentsOfFile: "Sources/FourTFTP/Localization.swift", encoding: .utf8)) ?? ""
func section(_ marker: String) -> String {
    guard let start = locSource.range(of: marker) else { return "" }
    let rest = locSource[start.upperBound...]
    if let end = rest.range(of: "\n    ]") {
        return String(rest[..<end.lowerBound])
    }
    return String(rest)
}
let enSection = section("private static let en: [String: String] = [")
let ruSection = section("private static let ru: [String: String] = [")
check(!enSection.isEmpty && !ruSection.isEmpty, "找到 en / ru 本地化字典")

let uiKeys = [
    "协议", "SFTP", "SMB（NAS 共享）",
    "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（端口 445）。",
    "共享名", "在 NAS 管理 App 中查看，例如 share",
    "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。",
    "子目录",
    "共享内子目录，可留空表示共享根目录",
    "✗ 连不上 SMB：检查 445 端口、NAS 的 SMB 开关与账号密码"
]
let errorKeys = [
    SMBShareIssue.empty.messageKey,
    SMBShareIssue.looksLikeIP.messageKey,
    SMBShareIssue.illegalChars.messageKey,
    "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置",
    "SMB 挂载超时，已终止以避免 Finder 卡死",
    "SMB 认证失败：检查用户名与密码（可重新编辑保存凭据）",
    "SMB 共享名或子目录不存在：检查 NAS 共享列表",
    "SMB 连接超时：检查网络与 NAS 的 445 端口",
    "SMB 服务未就绪：检查 NAS 的 SMB 开关与 445 端口",
    "SMB 未挂载，正在等待重试",
    "SMB 已挂载",
    "SMB 已自动挂载",
    "SMB 重连完成",
    "SMB 重连失败",
    "读取 SMB 凭据失败，请重新输入密码并保存",
    "已保存 SMB 凭据到钥匙串",
    "SFTP 服务未就绪：检查网络与服务器 SSH 端口",
    "SFTP 挂载失败：检查远端目录与账号密码"
]
for key in uiKeys + errorKeys {
    let escaped = key.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    check(enSection.contains("\"\(escaped)\":"), "英文翻译存在: \(key)")
    check(ruSection.contains("\"\(escaped)\":"), "俄文翻译存在: \(key)")
}
check(enSection.contains("\"SFTP\": \"SFTP (SSH)\""), "英文 SFTP 选项有本地化说明")
check(ruSection.contains("\"SMB（NAS 共享）\": \"SMB (общий ресурс NAS)\""), "俄文 SMB 选项含 NAS 说明")
check(enSection.contains("\"✗ 连不上 SMB"), "英文 SMB 连不上提示已翻")
check(ruSection.contains("\"✗ 连不上 SMB"), "俄文 SMB 连不上提示已翻")
check(!enSection.contains("\"SMB 共享名不能为空\": \"SMB 共享名不能为空\""),
      "英文错误文案不是中文回退")
check(!ruSection.contains("\"SMB 共享名不能为空\": \"SMB 共享名不能为空\""),
      "俄文错误文案不是中文回退")

// MARK: - 10. 中文错误文案在三种语言下都非空（不由代码直接拼英文）

for issue in [SMBShareIssue.empty, .looksLikeIP, .illegalChars] {
    check(!issue.messageKey.isEmpty, "共享名校验错误文案非空: \(issue.rawValue)")
}

print("")
print("RESULT: \(passed) PASS, \(failed) FAIL")
exit(failed == 0 ? 0 : 1)
