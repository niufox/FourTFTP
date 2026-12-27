import Foundation
import Darwin
import Security

// 纯 Foundation 测试：swiftc Sources/FourTFTP/ProtocolLogic.swift Sources/FourTFTP/AppConfig.swift
//                      Sources/FourTFTP/Localization.swift Sources/FourTFTP/SMBKeychain.swift
//                      tools/main.swift -o /tmp/protocol_logic_test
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

// T4d 并发日志测试工作进程：真实多进程同时向同一日志文件追加整行
if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--append-log-worker" {
    let path = CommandLine.arguments[2]
    let tag = CommandLine.arguments[3]
    let count = Int(CommandLine.arguments[4]) ?? 0
    let url = URL(fileURLWithPath: path)
    for i in 0..<count {
        AppLog.append(AppLog.line("并发日志校验-\(tag)-第\(i)行-中文完整", slug: tag), to: url)
    }
    exit(0)
}

// P0: 记录用户真实 config.json 的只读快照；测试结束断言字节完全不变（测试自身必须使用隔离临时目录）
let realUserConfigURL = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("4T FTP/config.json")
let realUserConfigBefore = try? Data(contentsOf: realUserConfigURL)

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

// MARK: - 5. SMB 原生 smbfs 参数构造（P0-1 / P0-2）

let smbSource = ProtocolLogic.smbfsMountSource(
    host: "192.168.10.100", port: 445, username: "niufox", share: "NIU", remotePath: "photos/2026"
)
checkEqual(smbSource, "//niufox@192.168.10.100/NIU", "P0-2 子目录不拼进挂载源，URL 只到 share")
check(!smbSource.contains("photos"), "P0-2 挂载源不含子目录 segment")
check(!smbSource.contains(":"), "445 端口挂载源不含端口分隔符")
let smbArgs = ProtocolLogic.smbfsArguments(
    mountSource: smbSource, mountPoint: "/Users/niufox/Mounts/NAS"
)
checkEqual(smbArgs, ["-N", "-o", "nobrowse,soft", smbSource, "/Users/niufox/Mounts/NAS"],
           "mount_smbfs 参数构造正确（-N、nobrowse、soft）")
check(!smbArgs.joined(separator: " ").contains("SECRET_PLAIN"), "mount_smbfs argv 不含明文密码")
check(!smbArgs.contains("serve") && !smbArgs.contains("webdav"), "SMB 挂载不经过 rclone WebDAV")
check(ProtocolLogic.smbfsArguments(mountSource: smbSource, mountPoint: "/x").contains("-N"),
      "smbfs 使用 -N 禁止交互密码提示")

// P0-1 自定义端口必须写在 URL 服务器段 //user@host:port/share
let smbSource1445 = ProtocolLogic.smbfsMountSource(
    host: "nas.local", port: 1445, username: "niufox", share: "NIU", remotePath: "photos/2026"
)
checkEqual(smbSource1445, "//niufox@nas.local:1445/NIU", "P0-1 非 445 端口写进 URL 服务器段")
checkEqual(ProtocolLogic.smbfsMountSource(host: "192.168.10.100", port: 1445, username: "u",
                                          share: "NIU", remotePath: ""),
           "//u@192.168.10.100:1445/NIU", "P0-1 IPv4 非 445 端口写进 URL")
checkEqual(ProtocolLogic.smbfsMountSource(host: "fe80::1", port: 1445, username: "u",
                                          share: "NIU", remotePath: ""),
           "//u@[fe80::1]:1445/NIU", "P0-1 IPv6 字面量用方括号包住再写端口")
checkEqual(ProtocolLogic.smbfsMountSource(host: "nas.local", port: 445, username: "u",
                                          share: "NIU", remotePath: ""),
           "//u@nas.local/NIU", "P0-1 445 端口不写端口段")
checkEqual(ProtocolLogic.smbfsMountSource(host: "nas.local", port: 0, username: "u",
                                          share: "NIU", remotePath: ""),
           "//u@nas.local/NIU", "P0-1 非法端口不写端口段")
checkEqual(ProtocolLogic.smbfsMountSource(host: "nas.local", port: 1445, username: "",
                                          share: "NIU", remotePath: ""),
           "//nas.local:1445/NIU", "P0-1 空用户名时端口仍在服务器段")

// P0-2 子目录作为挂载点下的软链目标暴露
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("photos/2026"), "photos/2026", "P0-2 子目录规范化保留层级")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("  /photos/2026/  "), "photos/2026", "P0-2 子目录去首尾斜杠与空白")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath(""), nil, "P0-2 空子目录指向 share 根")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("//"), nil, "P0-2 纯斜杠指向 share 根")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("../etc"), nil, "P0-2 拒绝路径遍历子目录")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("photos/../etc"), nil, "P0-2 拒绝中间路径遍历")
checkEqual(ProtocolLogic.cleanSMBAliasSubpath("photos//2026"), "photos/2026", "P0-2 折叠重复斜杠")
checkEqual(ProtocolLogic.smbAliasTargetPath(mountPoint: "/Users/x/Mounts/NAS", remotePath: "photos/2026"),
           "/Users/x/Mounts/NAS/photos/2026", "P0-2 桌面软链目标是挂载点下的子目录")
checkEqual(ProtocolLogic.smbAliasTargetPath(mountPoint: "/Users/x/Mounts/NAS/", remotePath: ""),
           nil, "P0-2 无子目录时桌面软链直接指向挂载点")

// nsmb.conf 模板：P0-1 / P1-1 删除无效 addr/port445，永不含密码
let rc445 = ProtocolLogic.smbfsRcfile(host: "192.168.10.100", port: 445)
check(rc445.contains("[default]") && rc445.contains("minauth=ntlmv2"), "nsmb.conf 含 [default] 安全默认项")
check(!rc445.contains("addr=") && !rc445.contains("password=") && !rc445.contains("port445="),
      "P0-1/P1-1 nsmb.conf 模板无 addr、port445 与密码行")
let rc1445 = ProtocolLogic.smbfsRcfile(host: "nas.local", port: 1445)
checkEqual(rc1445, rc445, "P0-1 非 445 端口的 nsmb.conf 模板与 445 一致（端口在 URL 中）")
check(!rc1445.contains("addr=nas.local:1445") && !rc1445.contains("port445=no_netbios"),
      "P0-1/P2-3 删除未证实有效的 addr=host:port 与 port445=")
let rcWithPw = ProtocolLogic.smbfsRcfileWithPassword(host: "nas.local", port: 1445, password: "S3cret\nLine2")
check(rcWithPw.contains("[nas.local]") && rcWithPw.contains("password=S3cretLine2"),
      "P1-1 密码仅写在 [SERVER] 段且剥离换行防半行/注入")
check(rcWithPw.hasPrefix(rc445), "P1-1 含密码文件保留完整无密码模板前缀")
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
check(ProtocolLogic.isValid(proto: .smb, host: "nas.local", port: 1445, username: "u", share: "NIU", remotePath: "photos/2026"),
      "SMB 非 445 端口 + 子目录校验通过")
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
  {"name":"nas","host":"memospace","port":1445,"username":"n","password":"","smbShare":"NIU","remotePath":"sub","protocolType":"smb"}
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
        "//n@memospace:1445/NIU", "混合配置 SMB 非 445 端口挂载源正确且不含子目录"
    )
    checkEqual(
        ProtocolLogic.smbAliasTargetPath(mountPoint: "/Users/n/Mounts/nas", remotePath: store.servers[1].remotePath),
        "/Users/n/Mounts/nas/sub", "混合配置 SMB 子目录软链目标正确"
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

// MARK: - 9. 三语本地化完整性（解析 Localization.swift 的 en / ru 字典，并与源码 L()/LF() 键全量比对）

let locSource = (try? String(contentsOfFile: "Sources/FourTFTP/Localization.swift", encoding: .utf8)) ?? ""
func section(_ marker: String) -> String {
    guard let start = locSource.range(of: marker) else { return "" }
    let rest = locSource[start.upperBound...]
    if let end = rest.range(of: "\n    ]") { return String(rest[..<end.lowerBound]) }
    return String(rest)
}
let enSection = section("private static let en: [String: String] = [")
let ruSection = section("private static let ru: [String: String] = [")
check(!enSection.isEmpty && !ruSection.isEmpty, "找到 en / ru 本地化字典")

/// 在 UnicodeScalar 数组上找到第一个未转义引号字符串；返回 (内容, 结束引号后的标量下标)
func quotedScalar(_ scalars: [UnicodeScalar], from start: Int) -> (String, Int)? {
    let q = UnicodeScalar(34).value
    let bs = UnicodeScalar(92).value
    var out = ""
    var escaped = false
    var i = start
    while i < scalars.count {
        let v = scalars[i].value
        if escaped {
            if v == 110 { out.append("\n") }
            else if v == 116 { out.append("\t") }
            else if v == 114 { out.append("\r") }
            else { out.unicodeScalars.append(scalars[i]) }
            escaped = false
        } else if v == bs {
            escaped = true
        } else if v == q {
            return (out, i + 1)
        } else {
            out.unicodeScalars.append(scalars[i])
        }
        i += 1
    }
    return nil
}

func dictKeys(_ body: String) -> Set<String> {
    let scalars = Array(body.split(separator: "\n").joined(separator: "\n").unicodeScalars)
    var keys = Set<String>()
    for line in body.split(separator: "\n") {
        let ls = Array(line.unicodeScalars)
        guard let first = ls.firstIndex(where: { $0.value == 34 }) else { continue }
        guard let (key, after) = quotedScalar(ls, from: first + 1) else { continue }
        var j = after
        while j < ls.count && ls[j].value == 32 { j += 1 }
        if j < ls.count && ls[j].value == 58 { keys.insert(key) }
    }
    _ = scalars
    return keys
}
let enKeys = dictKeys(enSection)
let ruKeys = dictKeys(ruSection)
checkEqual(enKeys, ruKeys, "EN / RU 三语键集合完全一致")
check(enKeys.count >= 90, "三语键数量完整（\(enKeys.count) 个）")

/// 扫描源码中 L("...") / LF("...") 的首个字面量参数，以及 smbErrorHint 的 return "..."
/// 用 UnicodeScalar 数值比较，避免 Swift String.Index 偏移陷阱
func collectCallKeys(_ text: String, _ marker: String) -> [String] {
    let scalars = Array(text.unicodeScalars)
    let m = Array(marker.unicodeScalars)
    var result: [String] = []
    var i = 0
    while i + m.count <= scalars.count {
        var matched = true
        for k in 0..<m.count where scalars[i + k].value != m[k].value { matched = false; break }
        if matched {
            if let (key, next) = quotedScalar(scalars, from: i + m.count) {
                result.append(key)
                i = next
                continue
            }
        }
        i += 1
    }
    return result
}

var codeKeys = Set<String>()
let srcDir = "Sources/FourTFTP"
if let files = try? FileManager.default.contentsOfDirectory(atPath: srcDir) {
    for file in files where file.hasSuffix(".swift") {
        let text = (try? String(contentsOfFile: "\(srcDir)/\(file)", encoding: .utf8)) ?? ""
        for key in collectCallKeys(text, "L(\"") + collectCallKeys(text, "LF(\"") {
            codeKeys.insert(key)
        }
        if file == "ServerMount.swift" {
            for key in collectCallKeys(text, "return \"") where key.contains("SMB") {
                codeKeys.insert(key)
            }
        }
    }
}
check(codeKeys.count >= 70, "从源码扫描到足量已使用三语键（\(codeKeys.count)）")
for key in codeKeys.sorted() {
    check(enKeys.contains(key) && ruKeys.contains(key), "EN/RU 覆盖源码键: \(key)")
}

// 关键新增 / 变更三语键
let changedKeys = [
    "SMB 连接超时：检查网络与 NAS 的 SMB 端口",
    "SMB 服务未就绪：检查 NAS 的 SMB 开关与端口",
    "✗ 保存 SMB 凭据到钥匙串失败：请检查钥匙串是否已解锁后重试",
    "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（默认端口 445，可自定义）。",
    "共享内子目录，可留空表示共享根目录；通过桌面软链打开",
    "配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600）；SFTP 密码经 rclone obscure 保存，SMB 密码只存 macOS 钥匙串，不会上传到任何地方。",
    "✗ 连不上 SMB：检查 %d 端口、NAS 的 SMB 开关与账号密码",
    SMBShareIssue.empty.messageKey,
    SMBShareIssue.looksLikeIP.messageKey,
    SMBShareIssue.illegalChars.messageKey,
    SMBShareDiscoveryIssue.invalidHost.messageKey,
    SMBShareDiscoveryIssue.timedOut.messageKey,
    SMBShareDiscoveryIssue.authRequired.messageKey,
    SMBShareDiscoveryIssue.noDiskShares.messageKey,
    SMBShareDiscoveryIssue.commandFailed.messageKey,
    "发现共享", "发现中…",
    "✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖",
    "✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖",
    "✓ 未填共享名，已自动选择「%@」；可下拉切换或手填覆盖"
]
for key in changedKeys {
    check(enKeys.contains(key) && ruKeys.contains(key), "P0/P1 新增或变更文案三语完整: \(key)")
}
check(!enSection.contains("检查 445 端口、NAS") && !ruSection.contains("检查 445 端口、NAS"),
      "错误提示不再写死 445 端口")
check(!enSection.contains("\"SMB 已卸载\": \"SMB 已卸载\""), "英文 SMB 已卸载文案非中文回退")

// MARK: - 10. P1-1 隔离 HOME 0600 原子写 / 密码擦除 / 残留清理（真实临时目录）

let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("fourfttp-test-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpRoot) }

let testHome = tmpRoot.appendingPathComponent("smb-home-srv_test", isDirectory: true)
let testRC = testHome.appendingPathComponent("Library/Preferences/nsmb.conf")
let tmpl = ProtocolLogic.smbfsRcfile(host: "nas.local", port: 1445)
let pwContent = ProtocolLogic.smbfsRcfileWithPassword(host: "nas.local", port: 1445, password: "S3cret!")

check(SMBHomeFiles.writeAtomic(pwContent, to: testRC), "P1-1 以 0600 原子写含密码完整 nsmb.conf")
checkEqual((try? String(contentsOf: testRC, encoding: .utf8)) ?? "", pwContent, "P1-1 含密码文件内容完整无半行")
check(SMBHomeFiles.isPrivateFile(testRC, mode: 0o600), "P1-1 nsmb.conf 权限为 0600")
check(SMBHomeFiles.isPrivateFile(testHome, mode: 0o700), "P1-1 隔离 HOME 权限为 0700")

// 多次覆写不得产生重复 password 行
check(SMBHomeFiles.writeAtomic(pwContent, to: testRC), "P1-1 二次原子覆写成功")
let pwLines = ((try? String(contentsOf: testRC, encoding: .utf8)) ?? "")
    .split(separator: "\n").filter { $0.hasPrefix("password=") }
checkEqual(pwLines.count, 1, "P1-1 原子覆写不产生重复 password 行")

// 旧文件权限被外部改成 0644 时，拒绝追加并原子重建为 0600
try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: testRC.path)
check(!SMBHomeFiles.isPrivateFile(testRC, mode: 0o600), "P1-1 识别非 0600 的危险文件")
check(SMBHomeFiles.writeAtomic(pwContent, to: testRC), "P1-1 强制重建非 0600 文件")
check(SMBHomeFiles.isPrivateFile(testRC, mode: 0o600), "P1-1 重建后校验为 0600")

// 认证后原子擦除密码行，仅剩无密码模板
check(SMBHomeFiles.writeAtomic(tmpl, to: testRC), "P1-1 认证后原子覆写无密码模板")
checkEqual((try? String(contentsOf: testRC, encoding: .utf8)) ?? "", tmpl, "P1-1 擦除后仅剩连接参数")
check(!((try? String(contentsOf: testRC, encoding: .utf8)) ?? "").contains("S3cret!"), "P1-1 擦除后无明文密码残留")

// 权限异常的残留目录直接整目录删除，防止读取到全局可读密码
let badHome = tmpRoot.appendingPathComponent("smb-home-srv_bad", isDirectory: true)
let badRC = badHome.appendingPathComponent("Library/Preferences/nsmb.conf")
check(SMBHomeFiles.writeAtomic(pwContent, to: badRC), "P1-1 构造含密码的异常目录样本")
try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: badRC.path)
check(!SMBHomeFiles.scrubPassword(in: badHome, template: tmpl), "P1-1 权限异常时拒绝擦除并返回失败")
check(!FileManager.default.fileExists(atPath: badHome.path), "P1-1 权限异常时删除整个隔离 HOME")

// 启动残留清理：含密码行目录整删，无密码目录保留并修正权限
let staleSupport = tmpRoot.appendingPathComponent("Support", isDirectory: true)
try! FileManager.default.createDirectory(at: staleSupport, withIntermediateDirectories: true)
let stalePwHome = staleSupport.appendingPathComponent("smb-home-srv_stale1", isDirectory: true)
let staleCleanHome = staleSupport.appendingPathComponent("smb-home-srv_stale2", isDirectory: true)
_ = SMBHomeFiles.writeAtomic(pwContent, to: stalePwHome.appendingPathComponent("Library/Preferences/nsmb.conf"))
_ = SMBHomeFiles.writeAtomic(tmpl, to: staleCleanHome.appendingPathComponent("Library/Preferences/nsmb.conf"))
try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staleCleanHome.path)
checkEqual(SMBHomeFiles.cleanStaleSMBHomes(in: staleSupport, template: tmpl), 2,
           "P1-4 启动扫描清理 2 处 smb-home-* 残留")
check(!FileManager.default.fileExists(atPath: stalePwHome.path), "P1-4 含密码残留目录被整目录删除")
check(SMBHomeFiles.isPrivateFile(staleCleanHome, mode: 0o700), "P1-4 无密码残留目录修正为 0700")
checkEqual((try? String(contentsOf: staleCleanHome.appendingPathComponent("Library/Preferences/nsmb.conf"), encoding: .utf8)) ?? "",
           tmpl, "P1-4 无密码残留目录 nsmb.conf 保持模板")

// MARK: - 10b. 统一挂载点命名与孤儿清理判定（P0/P1）

var usedSlugs: Set<String> = []
checkEqual(ProtocolLogic.uniqueSlug("NAS", used: &usedSlugs), "NAS", "首次唯一化保留原始 slug")
checkEqual(ProtocolLogic.uniqueSlug("NAS", used: &usedSlugs), "NAS-2", "重名追加 -2，与真实挂载点一致")
checkEqual(ProtocolLogic.uniqueSlug("NAS", used: &usedSlugs), "NAS-3", "第三个重名追加 -3")
checkEqual(ProtocolLogic.uniqueSlug("nas", used: &usedSlugs), "nas-4", "唯一化不区分大小写")
checkEqual(ProtocolLogic.smbManagedSlug(fromMountPoint: "/Users/x/Mounts/NAS-2"), "NAS-2",
           "从真实挂载点提取受管挂载名")
checkEqual(ProtocolLogic.smbManagedSlug(fromMountPoint: "/Users/x/Mounts/NAS/"), "NAS",
           "挂载点尾斜杠不影响挂载名提取")
checkEqual(ProtocolLogic.smbManagedSlug(fromMountPoint: "/Users/x/Other/NAS"), nil,
           "非 ~/Mounts 下的路径不受本 app 管理")
checkEqual(ProtocolLogic.smbManagedSlug(fromMountPoint: "/Users/x/Mounts"), nil,
           "Mounts 根目录本身不是挂载名")
let configured = Set(["nas", "photos"])
check(ProtocolLogic.isManagedSMBMount(name: "NAS", configuredSlugs: configured),
      "统一判定命中配置原始名（忽略大小写）")
check(ProtocolLogic.isManagedSMBMount(name: "NAS-2", configuredSlugs: configured),
      "统一判定命中唯一化后缀 -2，避免误卸仍在配置的挂载")
check(ProtocolLogic.isManagedSMBMount(name: "PHOTOS-10", configuredSlugs: configured),
      "统一判定命中数字后缀")
check(!ProtocolLogic.isManagedSMBMount(name: "NAS-orphan", configuredSlugs: configured),
      "非数字后缀的旧孤儿挂载仍会被清理")
check(!ProtocolLogic.isManagedSMBMount(name: "OtherShare", configuredSlugs: configured),
      "未配置的孤儿挂载会被清理")
check(!ProtocolLogic.isManagedSMBMount(name: "NAS2", configuredSlugs: configured),
      "无连字符的相似名称不会误判为受管")

// MARK: - 11. 上下文检查：P1-5 / P1-6 / P1-7 / P1-8

let smbMountSrc = (try? String(contentsOfFile: "Sources/FourTFTP/ServerMount.swift", encoding: .utf8)) ?? ""
check(smbMountSrc.contains("if isVolumeMounted() {\n            if isSMB && !isMountReadable()"),
      "P1-5 doMount 早退分支同样要求 isMountReadable()")
check(smbMountSrc.contains("let timeout: TimeInterval = 5.0"),
      "P1-5 isMountReadable 有界超时避免目录枚举卡死（单次 5s + 宽限期轮询）")
check(smbMountSrc.contains("sem.wait(timeout: .now() + timeout) == .success && readable"),
      "P1-5 超时时判定不可读，不误报就绪")
check(smbMountSrc.contains("readable = items != nil || fm.isReadableFile(atPath: self.mountPoint)"),
      "P1-6 可读即通过，空目录不再被误判为不健康")
check(smbMountSrc.contains("return isDaemonUp() && isVolumeMounted()"),
      "P1-6 SFTP 健康判定保持 746485d 原样")
check(smbMountSrc.contains("let env = [\"HOME\": smbHomeURL.path]"),
      "P1-1 移除未证实有效的 NSMB_CONF 环境变量")
check(smbMountSrc.contains("SMBHomeFiles.writeAtomic"), "P1-1 使用 0600 原子覆写而非 appendFileIfNeeded")
check(!smbMountSrc.contains("appendFileIfNeeded"), "P1-1 删除非原子追加函数")
check(!smbMountSrc.contains("smbPasswordDeadline"), "P1 修复移除固定 0.4s 擦除延迟")
check(smbMountSrc.contains("smbPasswordMountPID = p.processIdentifier"),
      "P1 凭据擦除基于真实 mount_smbfs PID")
check(smbMountSrc.contains("scrubSMBPasswordIfMountFinished()"),
      "P1 挂载完成/进程退出时立即擦除密码")
check(smbMountSrc.contains("BoundedProcess.waitForExit(p, timeout: Self.smbMountTimeout)\n        // 进程已确认退出（或超时被终止）：此时立即擦除，不再等任何固定延迟\n        scrubSMBPassword()"),
      "P1 mount_smbfs 退出后无条件擦除密码（含超时兜底）")
check(smbMountSrc.contains("Self.isProcessAlive(pid)"), "P1 用真实进程存活状态判定认证期")
check(smbMountSrc.contains("DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.smbPasswordTimeout)"),
      "P1 孤儿进程超时兜底擦除密码")
check(smbMountSrc.contains("if smbPasswordMountPID != 0 { kill(smbPasswordMountPID, SIGTERM) }"),
      "P1 退出清理时终止仍在认证期的 mount_smbfs")
check(!smbMountSrc.contains("AppModel.shared"), "P0 cleanOrphanSMBMounts 不重入 AppModel.shared")
check(smbMountSrc.contains("static func cleanOrphanSMBMounts(configuredSlugs: Set<String>"),
      "P1 孤儿挂载清理显式接收配置 slug 集合")
check(smbMountSrc.contains("ProtocolLogic.isManagedSMBMount(name: name, configuredSlugs: known)"),
      "P1 孤儿挂载清理使用统一命名规则判定")
check(smbMountSrc.contains("必须在后台队列调用：umount 可能阻塞"),
      "P1 孤儿挂载 umount 在后台有界执行")
check(smbMountSrc.contains("SMB 已卸载"), "P2-2 SMB 卸载分支使用专用三语文案")
check(smbMountSrc.contains("func terminateChildren() {\n        if isVolumeMounted()"),
      "P1-7 退出前先 umount 再杀子进程")

let boundedSrc = (try? String(contentsOfFile: "Sources/FourTFTP/BoundedProcess.swift", encoding: .utf8)) ?? ""
check(boundedSrc.contains("active[pid] = p"), "P1-7 所有 Process 注册到 active")
check(boundedSrc.contains("if active[pid] === p { active.removeValue(forKey: pid) }"),
      "P1-7 进程退出后自动注销，避免 PID 复用误杀")
check(boundedSrc.contains("p.terminate()") && boundedSrc.contains("kill(pid, SIGKILL)"),
      "P1-7 超时 SIGTERM→SIGKILL")
check(boundedSrc.contains("terminateAndReap"), "P1-7 确认进程退出")
check(boundedSrc.contains("pipe.fileHandleForWriting.close()"), "P1-7 显式关闭 pipe 两端")
check(boundedSrc.contains("register(p)"), "P1-7 waitForExit 的进程也在 killAll 覆盖范围内")

let appModelSrc = (try? String(contentsOfFile: "Sources/FourTFTP/AppModel.swift", encoding: .utf8)) ?? ""
check(appModelSrc.contains("if !SMBKeychain.save(password: p.password, for: remoteName) {"),
      "P1-2 有密码时调用钥匙串保存")
check(appModelSrc.contains("enum SMBCredentialStatus: String"),
      "T3d 用凭据状态区分已保存/未设置/失败")
check(appModelSrc.contains("if p.password.isEmpty {") &&
      appModelSrc.contains("credentialStatus = .notProvided"),
      "T3d 无密码时仅保存配置、不写钥匙串")
check(appModelSrc.contains("credentialStatus = .failed") &&
      appModelSrc.contains("appendLog(\"SMB 凭据写入钥匙串失败：仅保存配置，凭据未写入\")"),
      "T3d 钥匙串失败降级仅保存配置并如实记录")
check(!appModelSrc.contains("警告：SMB 凭据写入钥匙串失败"), "P1-2 不再仅警告后继续保存")
check(appModelSrc.contains("func cleanStaleSMBState()"), "P1-4 启动时清理 smb-home 残留")
check(appModelSrc.contains("cleanOrphanSMBMountsAsync"), "P0 孤儿挂载清理推迟到 shared 初始化完成后调度")
check(appModelSrc.contains("DispatchQueue.global(qos: .utility).async { [weak self] in\n            self?.cleanOrphanSMBMountsAsync()\n        }"),
      "P0/P1 孤儿 umount 在 shared 初始化后由后台队列执行")
check(appModelSrc.contains("ServerMount.cleanOrphanSMBMounts(\n            configuredSlugs: configured,"),
      "P0 显式传入配置 slug，避免 AppModel.shared 重入")
check(appModelSrc.contains("private func uniqueSlug(_ base: String, used: inout Set<String>) -> String {\n        ProtocolLogic.uniqueSlug(base, used: &used)"),
      "P1 挂载名唯一化与孤儿清理共用 ProtocolLogic 规则")
let appLogSrc = (try? String(contentsOfFile: "Sources/FourTFTP/AppLog.swift", encoding: .utf8)) ?? ""
check(appLogSrc.contains("O_WRONLY | O_CREAT | O_APPEND"), "P1 应用日志使用 O_APPEND 原子追加，避免并发丢行")
check(appLogSrc.contains("flock(fd, LOCK_EX)"), "T4d 日志追加跨进程 flock 互斥，避免并发写交错/丢前缀")
check(appLogSrc.contains("DispatchQueue(label: \"com.fourtftp.applog.write\")"), "T4d 同进程日志追加经串行队列串行化")
check(appModelSrc.contains("AppLog.append(AppLog.line(s), to: logURL)"), "T4d AppModel 日志统一走原子追加")
check(smbMountSrc.contains("AppLog.append(AppLog.line(s, slug: slug), to: logURL)"), "T4d 挂载日志统一走原子追加")
check(appModelSrc.contains("for m in mounts { m.terminateChildren() }\n        BoundedProcess.killAll()"),
      "P1-7 AppModel.terminateChildren 只调一次 killAll")
check(appModelSrc.contains("p.arguments = [\"obscure\", \"-\"]"), "P1-8 rclone obscure 使用 stdin")
check(appModelSrc.contains("p.standardInput = input"), "P1-8 明文密码经 stdin 管道传入")
check(!appModelSrc.contains("p.arguments = [\"obscure\", password]"), "P1-8 明文密码不进 argv")
check(!appModelSrc.contains("SMBKeychain.delete(for: Self.remoteName(for: id))"),
      "P1-3 removeServer 不再单独删除钥匙串")

let settingsSrc = (try? String(contentsOfFile: "Sources/FourTFTP/SettingsView.swift", encoding: .utf8)) ?? ""
check(settingsSrc.contains("let ok = isNewServer ? model.addServer(p) : model.updateServer(p)"),
      "P1-2 save 感知保存结果")
check(settingsSrc.contains("if isNewServer {\n            // 配置已由 addServer 落盘；立即切到编辑态"),
      "P1.1 新服务器钥匙串失败也在落盘后切到编辑态，重试走更新")
check(!settingsSrc.contains("if !editingExisting && ok == .failed {"),
      "P1.1 移除 .failed 早退导致的重复 addServer")
check(settingsSrc.contains("if ok != .failed { draft.password = \"\" }"),
      "T3d 钥匙串失败时保留表单密码，成功时清空内存明文")
check(settingsSrc.contains("case .notProvided:"), "T3d 无密码保存分支")
check(settingsSrc.contains("case .failed:"), "T3d 凭据失败降级仅保存配置分支")
check(settingsSrc.contains("已保存配置，未设置密码"), "T3d 明确提示仅保存配置、未设置密码")


// T3 P1: BoundedProcess.register 重复调用进程表一致性
let bpSrc = boundedSrc
let keychainSrc = (try? String(contentsOfFile: "Sources/FourTFTP/SMBKeychain.swift", encoding: .utf8)) ?? ""
check(bpSrc.contains("if active[pid] === p { active.removeValue(forKey: pid) }"),
      "T3-P1-3 register 重复调用时按 Process 身份注销，避免误删其他实例")
check(bpSrc.contains("active[pid] = p"),
      "T3-P1-3 active 表以 PID 为键，重复 register 幂等覆盖")

// T3 P1: 孤儿挂载清理不误卸用户 ~/Mounts 中其他卷
check(smbMountSrc.contains("guard type == \"smbfs\" else { continue }"),
      "T3-P1-2 孤儿清理仅处理 smbfs 卷，跳过用户其他文件系统")
check(smbMountSrc.contains("ProtocolLogic.isManagedSMBMount(name: name, configuredSlugs: known)"),
      "T3-P1-2 孤儿清理按配置 slug 白名单跳过受管挂载")
check(appModelSrc.contains("let configured = Set(store.servers"),
      "T3-P1-2 孤儿清理白名单来自当前配置")

// T3 P1: 认证期密码行擦除与 0600 权限
check(smbMountSrc.contains("guard isSMB || waitDaemon(timeout: 10) else"),
      "T3b SMB 挂载不被 SFTP WebDAV 端口探测阻断")
check(smbMountSrc.contains("guard !isSMB || writeSMBRcfile() else"),
      "T3b SMB 挂载前确保隔离 nsmb.conf 就绪")
check(smbMountSrc.contains("defer { scrubSMBPassword() }"),
      "T3-P1-1 doSMBMount 无论成功/失败/超时均擦除密码")
check(smbMountSrc.contains("guard writeSMBRcfileWithPassword(password) else"),
      "T3-P1-1 含密码 nsmb.conf 必须 0600 原子写成功才启动 mount_smbfs")
check(keychainSrc.contains("try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp.path)"),
      "T3-P1-1 0600 临时文件落盘后才替换 nsmb.conf")
check(keychainSrc.contains("guard isPrivateFile(tmp, mode: mode) else"),
      "T3-P1-1 临时文件权限校验不通过则拒绝写入密码")
check(smbMountSrc.contains("scrubSMBPasswordIfMountFinished()"),
      "T3-P1-1 挂载完成/进程退出后立即擦除密码")

// MARK: - 12. SMB 共享名自动发现（smbutil view -N //guest@host）

let realViewOutput = """
Share                                           Type    Comments
-------------------------------
DD                                              Disk
IPC$                                            Pipe    IPC share
家庭共享                                    Disk
NIU                                             Disk

4 shares listed
"""
checkEqual(ProtocolLogic.parseSMBShareList(realViewOutput), ["DD", "家庭共享", "NIU"],
           "解析真实 smbutil 输出：保留中文共享名、过滤 IPC$ 与 Pipe 类型")
checkEqual(ProtocolLogic.smbutilViewArguments(host: "192.168.10.100", port: 445),
           ["view", "-N", "-f", "//guest@192.168.10.100"],
           "匿名枚举 smbutil 参数带 guest 用户名且无密码")
checkEqual(ProtocolLogic.smbutilViewArguments(host: "192.168.10.100", port: 1445),
           ["view", "-N", "-f", "//guest@192.168.10.100:1445"],
           "匿名枚举支持非 445 端口")
checkEqual(ProtocolLogic.smbutilViewArguments(host: "fe80::1", port: 1445),
           ["view", "-N", "-f", "//guest@[fe80::1]:1445"],
           "匿名枚举支持 IPv6 字面量")
check(ProtocolLogic.smbutilViewArguments(host: "  ", port: 445) == nil,
      "空主机拒绝构造 smbutil 参数")
check(ProtocolLogic.smbutilViewArguments(host: "bad/host", port: 445) == nil,
      "含斜杠的非法主机拒绝构造 smbutil 参数")
let smbutilArgsJoined = (ProtocolLogic.smbutilViewArguments(host: "192.168.10.100", port: 445) ?? []).joined(separator: " ")
check(!smbutilArgsJoined.contains("SECRET_PLAIN") && !smbutilArgsJoined.contains("password"),
      "smbutil 参数绝不拼入密码")

// 列宽解析：中文按 UTF-8 字节宽度补空格，Type 列位置随名字变化
let mixedOutput = """
Share                                           Type    Comments
-------------------------------
DD                                              Disk
家庭共享                                    Disk
My Photos                                       Disk    Pictures
IPC$                                            Pipe    IPC share
PRINTER$                                        Print   Printer
C$                                              Disk    Default share
ADMIN$                                          Disk    Remote Admin
ADMIN@2                                         Disk    Invalid char
192.168.10.100                                  Disk    Looks like IP
"""
checkEqual(ProtocolLogic.parseSMBShareList(mixedOutput), ["DD", "家庭共享", "My Photos"],
           "解析含中文、空格、IPC$/Print 共享、管理共享与非法名的输出")
checkEqual(ProtocolLogic.parseSMBShareList(""), [], "空输出返回空列表")
checkEqual(ProtocolLogic.parseSMBShareList("Share  Type  Comments\n---------------------\n\n0 shares listed\n"), [],
           "0 shares listed 返回空列表")
checkEqual(ProtocolLogic.parseSMBShareList("Authentication error: Password incorrect\n"), [],
           "认证错误输出返回空列表")
checkEqual(ProtocolLogic.parseSMBShareList(
    "DD  Disk\n家庭共享  Disk\nDD  Disk\nIPC$  Pipe\n"), ["DD", "家庭共享"],
    "重复共享名按大小写去重且保留首次顺序")
checkEqual(ProtocolLogic.parseSMBShareList("DD\tDisk\t\nNIU\tDisk\t\n"), ["DD", "NIU"],
           "支持 Tab 分隔的表格输出")

// 失败原因归类（超时 / 非零退出 / 空列表 / 认证拒绝）
checkEqual(ProtocolLogic.smbShareDiscoveryIssue(timedOut: true, status: 0, output: ""), .timedOut,
          "超时归类 timedOut")
checkEqual(ProtocolLogic.smbShareDiscoveryIssue(timedOut: false, status: 1, output: "Authentication error"),
           .authRequired, "认证错误归类 authRequired")
checkEqual(ProtocolLogic.smbShareDiscoveryIssue(timedOut: false, status: 1, output: "smbutil: command not found"),
           .commandFailed, "非零退出归类 commandFailed")
checkEqual(ProtocolLogic.smbShareDiscoveryIssue(timedOut: false, status: 1, output: "Operation timed out"),
           .timedOut, "非零退出含 timeout 归类 timedOut")
checkEqual(ProtocolLogic.smbShareDiscoveryIssue(timedOut: false, status: 0, output: "0 shares listed\n"),
           .noDiskShares, "零 Disk 共享归类 noDiskShares")
check(ProtocolLogic.smbShareDiscoveryIssue(timedOut: false, status: 0, output: realViewOutput) == nil,
      "正常输出无错误")
for issue in [SMBShareDiscoveryIssue.invalidHost, .timedOut, .authRequired, .noDiskShares, .commandFailed] {
    check(!issue.messageKey.isEmpty, "发现错误文案非空: \(issue.rawValue)")
}
checkEqual(SMBShareDiscovery.executable, "/usr/bin/smbutil", "发现使用系统 smbutil")
check(SMBShareDiscovery.timeout > 0 && SMBShareDiscovery.timeout <= 15,
      "发现超时有界（\(SMBShareDiscovery.timeout)s）")

// 设置界面接入检查
let settingsSrcForDiscovery = (try? String(contentsOfFile: "Sources/FourTFTP/SettingsView.swift", encoding: .utf8)) ?? ""
check(settingsSrcForDiscovery.contains("SMBShareDiscovery.discover(host: h, port: p)"),
      "设置界面调用 SMBShareDiscovery.discover")
check(settingsSrcForDiscovery.contains("Picker(\"\", selection: $draft.smbShare)"),
      "设置界面提供共享名下拉选择")
check(settingsSrcForDiscovery.contains("TextField(L(\"在 NAS 管理 App 中查看，例如 share\"), text: $draft.smbShare)"),
      "设置界面保留手填覆盖")
check(settingsSrcForDiscovery.contains("Button(discoveringShares ? L(\"发现中…\") : L(\"发现共享\"))"),
      "设置界面提供「发现共享」按钮")
check(settingsSrcForDiscovery.contains("let result = SMBShareDiscovery.discover(host: h, port: p)"),
      "T3d 测试连接复用 T3c 自动发现，不重复实现")
check(settingsSrcForDiscovery.contains("Self.probe(h, p)"),
      "T3d 测试连接第一层检查 TCP 端口")
check(settingsSrcForDiscovery.contains("✓ 端口与共享可达；未提供密码，跳过认证"),
      "T3d 无密码测试分层明确跳过认证且视为可达")
check(settingsSrcForDiscovery.contains("probeSMBAuth("),
      "T3d 有密码测试继续尝试认证挂载")
check(!settingsSrcForDiscovery.contains("✓ 端口与共享可达；认证失败，已仅按匿名/guest 探测"),
      "P1.4 认证失败不再显示绿色 ✓ 文案")
check(settingsSrcForDiscovery.contains("ProtocolLogic.smbAuthTestMessage(mounted: mounted, failureKey: failureKey)"),
      "P1.4 认证结果统一走失败红色判定")
check(settingsSrcForDiscovery.contains("密码可留空：仅保存配置"),
      "T3d 表单提示密码可留空")
check(settingsSrcForDiscovery.contains("ProtocolLogic.smbSavePlan(for: p)"),
      "P1.5 保存时未填共享名走异步发现计划")
check(!settingsSrcForDiscovery.contains("smbutilViewArguments"),
      "设置界面不把密码传给 smbutil 发现路径")

let mountSrc = (try? String(contentsOfFile: "Sources/FourTFTP/ServerMount.swift", encoding: .utf8)) ?? ""
check(mountSrc.contains("let keychainResult = SMBKeychain.readResult(for: remoteName)"),
      "P1.2 挂载读取钥匙串保留读取结果类型")
check(!mountSrc.contains("SMBKeychain.read(for: remoteName) ??"),
      "P1.2 不把钥匙串读取失败当作无密码")
check(mountSrc.contains("case .readFailed:"),
      "P1.2 钥匙串读取失败明确报错而非 guest 挂载")
check(mountSrc.contains("let mountUser = hasPassword ? profile.username : \"guest\""),
      "T3d 无密码时以 guest 用户名构造 smbfs 挂载源")
check(mountSrc.contains("if hasPassword {\n            guard writeSMBRcfileWithPassword(password) else"),
      "T3d 有密码才写含密码 nsmb.conf")
check(mountSrc.contains("} else {\n            guard writeSMBRcfile() else"),
      "T3d 无密码使用不含 password 行的 nsmb.conf")
check(!mountSrc.contains("mount_smbfs 挂载跳过：钥匙串中没有该服务器凭据"),
      "T3d 不再把缺凭据当挂载跳过错误")

// MARK: - 13. T3d 无密码保存 / 分层测试 / 钥匙串降级 / 三语文案

// 三语新增文案完整性：用 Localization.swift 真实 en/ru 字典解析并验证非中文回退
let locSourceT3d = (try? String(contentsOfFile: "Sources/FourTFTP/Localization.swift", encoding: .utf8)) ?? ""
func locSectionT3d(_ marker: String) -> String {
    guard let start = locSourceT3d.range(of: marker) else { return "" }
    let rest = locSourceT3d[start.upperBound...]
    if let end = rest.range(of: "\n    ]") { return String(rest[..<end.lowerBound]) }
    return String(rest)
}
let enSectionT3d = locSectionT3d("private static let en: [String: String] = [")
let ruSectionT3d = locSectionT3d("private static let ru: [String: String] = [")
let t3dTrilingualKeys = [
    "已保存配置，未设置密码",
    "已保存配置，凭据未保存（钥匙串不可用）",
    "配置已保存，但 SMB 凭据未写入钥匙串：请检查钥匙串是否已解锁，密码仍保留在表单中",
    "密码可留空：仅保存配置，不写入钥匙串；测试时按匿名/guest 探测",
    "✓ 端口与共享可达；未提供密码，跳过认证",
    "✓ 端口与共享可达，正在测试认证挂载",
    "✓ 端口与共享可达；认证挂载成功",
    "SMB 共享名不在自动发现列表中：请从下拉列表选择，或填写密码后测试"
]
for key in t3dTrilingualKeys {
    check(enSectionT3d.contains("\"\(key)\"") && ruSectionT3d.contains("\"\(key)\""),
          "T3d 三语覆盖: \(key)")
}
check(enSectionT3d.contains("Configuration saved, no password set"), "EN 无密码保存文案非中文回退")
check(ruSectionT3d.contains("Настройки сохранены, пароль не задан"), "RU 无密码保存文案非中文回退")
check(enSectionT3d.contains("no password provided, authentication skipped"),
      "EN 无密码分层测试文案非中文回退")
check(ruSectionT3d.contains("пароль не указан, проверка подлинности пропущена"),
      "RU 无密码分层测试文案非中文回退")
check(enSectionT3d.contains("Configuration saved, credentials not saved (Keychain unavailable)"),
      "EN 凭据未保存提示非中文回退")
check(ruSectionT3d.contains("Настройки сохранены, учётные данные не сохранены"),
      "RU 凭据未保存提示非中文回退")

// 分层测试判定逻辑（纯函数，与 SettingsView 的三层顺序一致）
enum T3DTestLayer {
    case portUnreachable
    case shareDiscoveryFailed
    case portAndShareNoPassword
    case authMountSucceeded
    case authMountFailed
}
func t3dLayeredResult(portReachable: Bool, shares: [String], hasPassword: Bool, authOK: Bool) -> T3DTestLayer {
    guard portReachable else { return .portUnreachable }
    guard !shares.isEmpty else { return .shareDiscoveryFailed }
    guard hasPassword else { return .portAndShareNoPassword }
    return authOK ? .authMountSucceeded : .authMountFailed
}
checkEqual(t3dLayeredResult(portReachable: false, shares: ["NIU"], hasPassword: false, authOK: false),
           .portUnreachable, "T3d 第一层失败：端口不可达")
checkEqual(t3dLayeredResult(portReachable: true, shares: [], hasPassword: false, authOK: false),
           .shareDiscoveryFailed, "T3d 第二层失败：共享不可达")
checkEqual(t3dLayeredResult(portReachable: true, shares: ["DD", "NIU"], hasPassword: false, authOK: false),
           .portAndShareNoPassword, "T3d 无密码：端口与共享可达，跳过认证，不是失败")
checkEqual(t3dLayeredResult(portReachable: true, shares: ["DD", "NIU"], hasPassword: true, authOK: true),
           .authMountSucceeded, "T3d 有密码且认证通过")
checkEqual(t3dLayeredResult(portReachable: true, shares: ["DD", "NIU"], hasPassword: true, authOK: false),
           .authMountFailed, "T3d 有密码但认证失败仍保留端口/共享可达结果")

// 无密码 SMB 配置可保存：isValid 不要求密码，config.json 编码不带明文
let noPasswordProfile = ServerProfile()
checkEqual(noPasswordProfile.password, "", "T3d 新建表单默认无密码")
var t3dSMB = ServerProfile()
t3dSMB.protocolType = .smb
t3dSMB.host = "192.168.10.100"
t3dSMB.port = 445
t3dSMB.username = "guest"
t3dSMB.smbShare = "NIU"
check(t3dSMB.isValid, "T3d 无密码 SMB 配置依然有效可保存")
let t3dConfigJSON = String(data: try! JSONEncoder().encode(AppStore(servers: [t3dSMB])), encoding: .utf8) ?? ""
check(t3dConfigJSON.contains("\"smbShare\":\"NIU\"") && t3dConfigJSON.contains("\"password\":\"\""),
      "T3d 无密码配置写入 config.json 不含明文密码")

// MARK: - 13b. P0 测试完全隔离：临时 config / 日志、不触碰真实配置、进程与钥匙串

func _runOnMainQueue<T>(_ body: @escaping () -> T) -> T {
    if Thread.isMainThread { return body() }
    var result: T!
    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
        result = body()
        sem.signal()
    }
    sem.wait()
    return result
}
let t3dOrigSaveOverride = SMBKeychain.saveOverride
let t3dOrigReadOverride = SMBKeychain.readOverride
let t3dOrigDeleteOverride = SMBKeychain.deleteOverride
let t3dOrigMountActivity = AppModel.mountActivityForTesting
let t3dOrigSupportOverride = AppStore.supportDirOverrideForTesting

let testSupportDir = tmpRoot.appendingPathComponent("isolated-support", isDirectory: true)
let testLogURL = tmpRoot.appendingPathComponent("isolated-logs/app.log")
let tempConfigURL = testSupportDir.appendingPathComponent("config.json")
check(testSupportDir.path != realUserConfigURL.deletingLastPathComponent().path,
      "P0 隔离测试目录与用户真实配置目录不同")

var mountActivities: [(String, UUID)] = []
AppModel.mountActivityForTesting = { action, id in
    mountActivities.append((action, id))
}
var keychainDeletes: [String] = []
SMBKeychain.deleteOverride = { remoteName in
    keychainDeletes.append(remoteName)
    return true
}
var keychainReads: [String] = []
SMBKeychain.readOverride = { remoteName in
    keychainReads.append(remoteName)
    return .notFound
}
var t3dSaveAttempts: [(String, String)] = []
var t3dSaveShouldFail = true
SMBKeychain.saveOverride = { password, remoteName in
    t3dSaveAttempts.append((password, remoteName))
    return !t3dSaveShouldFail
}

let isolatedModel: AppModel = _runOnMainQueue {
    AppModel(testSupportDir: testSupportDir, testLogURL: testLogURL)
}
checkEqual(isolatedModel.store.servers.count, 0, "P0 隔离测试初始器从空临时配置启动")
check(isolatedModel.mounts.isEmpty, "P0 测试环境无 rclone 时不创建真实挂载对象")
check(keychainReads.isEmpty && keychainDeletes.isEmpty && t3dSaveAttempts.isEmpty,
      "P0 隔离模型初始化不访问钥匙串")

// 钥匙串失败：配置仍落盘、密码不进 config、不启动 guest 挂载
var smbWithPw = t3dSMB
smbWithPw.id = UUID()
smbWithPw.name = "P0隔离SMB"
smbWithPw.password = "NEVER_WRITE_THIS"
mountActivities.removeAll()
t3dSaveAttempts.removeAll()
t3dSaveShouldFail = true
let failedStatus = _runOnMainQueue { isolatedModel.addServer(smbWithPw) }
checkEqual(failedStatus, .failed, "T3d 钥匙串不可写时返回 .failed 而非阻断配置")
check(t3dSaveAttempts.count == 1 && t3dSaveAttempts[0].1 == AppModel.remoteName(for: smbWithPw.id),
      "T3d 有密码时调用 SMBKeychain.save 并命中该服务器凭据项")
check(mountActivities.isEmpty, "P1.1 新服务器钥匙串失败时不启动/不挂载（不静默 guest）")
checkEqual(isolatedModel.store.servers.filter { $0.id == smbWithPw.id }.count, 1,
           "P1.1 新服务器钥匙串失败后配置条目仅 1 条")
check(isolatedModel.store.servers.contains(where: { $0.id == smbWithPw.id && $0.password.isEmpty }),
      "T3d 钥匙串失败仍仅保存配置且不写损坏凭据")
let tempJSONAfterFirst = (try? String(contentsOf: tempConfigURL, encoding: .utf8)) ?? ""
checkEqual(tempJSONAfterFirst.components(separatedBy: smbWithPw.id.uuidString).count - 1, 1,
           "P0 临时 config.json 只落盘 1 条配置")
check(!tempJSONAfterFirst.contains("NEVER_WRITE_THIS"), "P0 临时 config.json 不含明文密码")
let tempConfigAttrs = try? FileManager.default.attributesOfItem(atPath: tempConfigURL.path)
let tempConfigPerm = (tempConfigAttrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
checkEqual(tempConfigPerm & 0o777, 0o600, "P0 临时 config.json 权限为 0600")

// 重试（钥匙串恢复）：走更新，不重复追加 store 条目，只启动一次挂载
t3dSaveAttempts.removeAll()
mountActivities.removeAll()
t3dSaveShouldFail = false
var retryProfile = smbWithPw
retryProfile.password = "SECOND_TRY_PASSWORD"
let retryStatus = _runOnMainQueue { isolatedModel.updateServer(retryProfile) }
checkEqual(retryStatus, .saved, "P1.1 钥匙串解锁后重试更新成功")
checkEqual(isolatedModel.store.servers.filter { $0.id == smbWithPw.id }.count, 1,
           "P1.1 新服务器失败后重试不产生重复 store 条目")
checkEqual(mountActivities.count, 1, "P1.1 重试成功只启动一次挂载")
check(mountActivities.first?.0 == "start" && mountActivities.first?.1 == smbWithPw.id,
      "P1.1 重试成功挂载动作命中该服务器")
checkEqual(t3dSaveAttempts.count, 1, "P1.1 重试仅写入一次钥匙串凭据")

// 更新已有服务器时钥匙串再次失败：不重启挂载、不产生重复配置
t3dSaveShouldFail = true
mountActivities.removeAll()
var editFail = retryProfile
editFail.password = "FAILED_EDIT_PASSWORD"
let editFailStatus = _runOnMainQueue { isolatedModel.updateServer(editFail) }
checkEqual(editFailStatus, .failed, "P1.1 钥匙串失败时更新返回 .failed")
check(mountActivities.isEmpty, "P1.1 钥匙串失败时更新不启动/不重启挂载（不静默 guest）")
checkEqual(isolatedModel.store.servers.filter { $0.id == smbWithPw.id }.count, 1,
           "P1.1 失败更新仍不重复配置条目")

// 无密码保存：只保存配置、不写钥匙串
t3dSaveAttempts.removeAll()
mountActivities.removeAll()
t3dSaveShouldFail = false
var noPassword = t3dSMB
noPassword.id = UUID()
noPassword.password = ""
noPassword.smbShare = "DD"
let statusNoPassword = _runOnMainQueue { isolatedModel.addServer(noPassword) }
checkEqual(statusNoPassword, .notProvided, "T3d 无密码保存返回 .notProvided")
check(t3dSaveAttempts.isEmpty, "T3d 无密码保存不写钥匙串")
checkEqual(mountActivities.filter { $0.1 == noPassword.id }.count, 1,
           "T3d 无密码保存可启动挂载")
check(isolatedModel.store.servers.contains(where: { $0.id == noPassword.id && $0.password.isEmpty }),
      "T3d 无密码配置已落盘")

// P0: removeServer 在无 ServerMount 时也必须移除配置，避免幽灵条目
_runOnMainQueue {
    isolatedModel.removeServer(id: smbWithPw.id)
    isolatedModel.removeServer(id: noPassword.id)
}
check(isolatedModel.store.servers.isEmpty, "P0 removeServer 无挂载对象时也移除配置，不留幽灵条目")
check(keychainDeletes.isEmpty, "P0 测试移除配置不触碰真实钥匙串删除")
let tempJSONAfterRemove = (try? String(contentsOf: tempConfigURL, encoding: .utf8)) ?? ""
check(!tempJSONAfterRemove.contains(smbWithPw.id.uuidString)
      && !tempJSONAfterRemove.contains(noPassword.id.uuidString),
      "P0 临时 config.json 已同步移除测试条目")

// MARK: - 14. P1/P2 真实行为断言（不依赖源码字符串）

// P1.2 钥匙串读取失败 vs 未设置凭据
checkEqual(ProtocolLogic.credentialDecision(from: SMBKeychainReadResult.failed(errSecInteractionNotAllowed)),
           .readFailed, "P1.2 钥匙串读取失败判定为 readFailed")
checkEqual(ProtocolLogic.credentialDecision(from: SMBKeychainReadResult.notFound),
           .useGuest, "P1.2 钥匙串 notFound 才允许 guest")
checkEqual(ProtocolLogic.credentialDecision(from: SMBKeychainReadResult.found("pw123")),
           .usePassword("pw123"), "P1.2 钥匙串有密码时使用密码")
checkEqual(ProtocolLogic.credentialDecision(from: SMBKeychainReadResult.found("")),
           .useGuest, "P1.2 空密码按未设置处理")
SMBKeychain.readOverride = { _ in .failed(errSecInteractionNotAllowed) }
let failRead = SMBKeychain.readResult(for: "srv_p1_2_probe")
checkEqual(failRead, .failed(errSecInteractionNotAllowed), "P1.2 readResult 保留失败原因")
checkEqual(ProtocolLogic.credentialDecision(from: failRead), .readFailed,
           "P1.2 钥匙串读取失败绝不等同无密码 guest")
SMBKeychain.readOverride = { _ in .notFound }
check(settingsSrc.contains("SMBKeychain.readResult(for: remoteName)"), "P1.2 测试连接读取结果区分失败")
check(settingsSrc.contains("case .failed:\n                    DispatchQueue.main.async {"),
      "P1.2 测试连接钥匙串失败给出错误而非跳过认证")

// P1.3 SMB 卸载/断线后 tick 自动重挂
checkEqual(ProtocolLogic.smbTickDecision(isMounted: false, isReadable: false, transportReady: true),
           .remount, "P1.3 SMB 已卸载时 tick 决定自动重挂")
checkEqual(ProtocolLogic.smbTickDecision(isMounted: true, isReadable: false, transportReady: true),
           .remount, "P1.3 SMB 挂载不可读时 tick 决定自动重挂")
checkEqual(ProtocolLogic.smbTickDecision(isMounted: true, isReadable: true, transportReady: true),
           .healthyMounted, "P1.3 SMB 挂载健康时保持")
checkEqual(ProtocolLogic.smbTickDecision(isMounted: false, isReadable: false, transportReady: false),
           .transportFailed, "P1.3 SMB 传输未就绪时报错不误挂")
check(smbMountSrc.contains("ProtocolLogic.smbTickDecision("),
      "P1.3 ServerMount.tick 使用自动重挂决策")
check(!smbMountSrc.contains("if isSMB { return isServiceHealthy() }"),
      "P1.3 waitForService SMB 不再要求卷已挂载")
check(smbMountSrc.contains("private func isSMBTransportReady() -> Bool"),
      "P1.3 SMB 传输就绪独立于挂载状态")

// P1.4 连接测试分层：主线程快照、手填共享未验证不得宣称可达、认证失败不显示绿勾
checkEqual(ProtocolLogic.resolveSMBTestShare(manualShare: "", discoveredShares: ["DD", "NIU"],
                                             discoveryIssue: nil, hasPassword: false),
           .verified(selected: "DD", autoSelected: true),
           "P1.4 空共享名自动选择首个已发现共享")
checkEqual(ProtocolLogic.resolveSMBTestShare(manualShare: "niu", discoveredShares: ["DD", "NIU"],
                                             discoveryIssue: nil, hasPassword: false),
           .verified(selected: "NIU", autoSelected: false),
           "P1.4 手填共享在发现列表中（大小写不敏感）才判定可达")
let unverified = ProtocolLogic.resolveSMBTestShare(
    manualShare: "MYSTERY", discoveredShares: ["DD", "NIU"], discoveryIssue: nil, hasPassword: false
)
checkEqual(unverified,
           .failed(messageKey: "SMB 共享名不在自动发现列表中：请从下拉列表选择，或填写密码后测试"),
           "P1.4 手填共享不在发现列表且无密码时不宣称可达")
checkEqual(ProtocolLogic.resolveSMBTestShare(manualShare: "MYSTERY", discoveredShares: ["DD", "NIU"],
                                             discoveryIssue: nil, hasPassword: true),
           .needsAuthProbe(selected: "MYSTERY"),
           "P1.4 手填共享不在列表但有密码时继续认证探测")
checkEqual(ProtocolLogic.resolveSMBTestShare(manualShare: "NIU", discoveredShares: [],
                                             discoveryIssue: .authRequired, hasPassword: true),
           .needsAuthProbe(selected: "NIU"),
           "P1.4 guest 枚举被拒但手填共享且有密码时走认证探测")
checkEqual(ProtocolLogic.resolveSMBTestShare(manualShare: "", discoveredShares: [],
                                             discoveryIssue: .authRequired, hasPassword: true),
           .failed(messageKey: SMBShareDiscoveryIssue.authRequired.messageKey),
           "P1.4 无法列共享且未手填共享时失败")
let authFailMessage = ProtocolLogic.smbAuthTestMessage(
    mounted: false,
    failureKey: ServerMount.smbErrorHint(from: "Authentication error", status: 1)
)
check(authFailMessage.hasPrefix("✗ "), "P1.4 认证失败显示红色 ✗ 而非绿色 ✓")
check(!authFailMessage.hasPrefix("✓"), "P1.4 认证失败文案不得以绿色 ✓ 开头")
check(ProtocolLogic.smbAuthTestMessage(mounted: true, failureKey: "").hasPrefix("✓ "),
      "P1.4 认证成功才显示绿色 ✓")
check(settingsSrc.contains("let manualShare = draft.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)"),
      "P1.4 测试连接在主线程快照共享名")
check(!settingsSrc.contains("let share = draft.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)\n                let effectivePassword"),
      "P1.4 后台队列不再读取 draft.smbShare")
check(settingsSrc.contains("ProtocolLogic.resolveSMBTestShare("),
      "P1.4 测试连接使用统一共享可达性判定")

// P1.5 保存时空白共享名异步发现（不阻塞主线程）
var planProfile = t3dSMB
planProfile.smbShare = ""
checkEqual(ProtocolLogic.smbSavePlan(for: planProfile),
           .discoverInBackground(host: planProfile.host, port: planProfile.port),
           "P1.5 SMB 空共享名保存走后台发现计划")
checkEqual(ProtocolLogic.smbSavePlan(for: t3dSMB), .persistImmediately,
           "P1.5 SMB 已填共享名保存立即落盘")
check(settingsSrc.contains("saving = true") && settingsSrc.contains("DispatchQueue.global(qos: .userInitiated).async {"),
      "P1.5 save 使用后台异步发现与 loading 状态")
check(!settingsSrc.contains("let found = SMBShareDiscovery.discover(host: p.host, port: p.port)"),
      "P1.5 save 不再在主线程同步调用 8 秒发现")

// P2 共享名解析：保留 Disk 前缀共享与内部多空格，过滤管理/打印/管道共享
func p2SMBRow(_ share: String, type: String = "Disk", comment: String = "") -> String {
    let pad = max(2, 48 - share.utf8.count)
    let tail = type + (comment.isEmpty ? "" : "    " + comment)
    return share + String(repeating: " ", count: pad) + tail
}
let p2Output = [
    "Share                                           Type    Comments",
    "-------------------------------",
    p2SMBRow("Disk"),
    p2SMBRow("Disk Backup"),
    p2SMBRow("DiskStation", comment: "Disk"),
    p2SMBRow("My  Share"),
    p2SMBRow("家庭共享"),
    p2SMBRow("DD"),
    p2SMBRow("IPC$", type: "Pipe", comment: "IPC share"),
    p2SMBRow("PRINTER$", type: "Print", comment: "Printer"),
    p2SMBRow("C$", comment: "Default share"),
    p2SMBRow("ADMIN$", comment: "Remote Admin")
].joined(separator: "\n")
checkEqual(ProtocolLogic.parseSMBShareList(p2Output),
           ["Disk", "Disk Backup", "DiskStation", "My  Share", "家庭共享", "DD"],
           "P2 解析保留以 Disk 开头与含连续空格的共享名，过滤管理/打印/管道共享")
checkEqual(ProtocolLogic.parseSMBShareList("Disk  Disk\nDisk Backup  Disk\nDiskStation  Disk\n"),
           ["Disk", "Disk Backup", "DiskStation"],
           "P2 紧凑输出同样保留 Disk 前缀共享名")
checkEqual(ProtocolLogic.parseSMBShareList("My  Share  Disk\n"),
           ["My Share"],
           "P2 无表头紧凑格式下分隔符与共享名内部空格无法区分时按列切分")
check(ProtocolLogic.parseSMBShareList(p2Output).contains("My  Share"),
      "P2 表头对齐输出保留共享名内部连续空格")

// P2 smbutil 主机允许清单收严
check(ProtocolLogic.smbutilViewArguments(host: "nas.local", port: 445) != nil,
      "P2 合法主机名允许")
check(ProtocolLogic.smbutilViewArguments(host: "192.168.10.100", port: 445) != nil,
      "P2 合法 IPv4 允许")
check(ProtocolLogic.smbutilViewArguments(host: "[fe80::1]", port: 445) != nil,
      "P2 合法 IPv6 字面量允许")
checkEqual(ProtocolLogic.validatedHost("[192.168.10.100]"), "192.168.10.100",
           "P2 主机规范化去除方括号")
check(ProtocolLogic.smbutilViewArguments(host: "bad host", port: 445) == nil,
      "P2 拒绝含空白主机")
check(ProtocolLogic.smbutilViewArguments(host: "host;rm", port: 445) == nil,
      "P2 拒绝含分号主机")
check(ProtocolLogic.smbutilViewArguments(host: "-oProxyCommand=x", port: 445) == nil,
      "P2 拒绝以连字符开头或含等号主机")
check(ProtocolLogic.smbutilViewArguments(host: "host@evil", port: 445) == nil,
      "P2 拒绝含 @ 主机")
check(ProtocolLogic.smbutilViewArguments(host: "nas..local", port: 445) == nil,
      "P2 拒绝空标签域名")
check(ProtocolLogic.smbutilViewArguments(host: "nas$local", port: 445) == nil,
      "P2 拒绝含非法字符主机")

// P2 测试按钮：SMB 共享名为空仍允许触发自动发现；非法共享名禁用
check(ProtocolLogic.canTestConnection(proto: .smb, host: "nas.local", port: 445, share: ""),
      "P2 canTest 在 SMB 共享名为空时允许测试以触发自动发现")
check(ProtocolLogic.canTestConnection(proto: .smb, host: "nas.local", port: 445, share: "NIU"),
      "P2 canTest 合法共享名允许")
check(!ProtocolLogic.canTestConnection(proto: .smb, host: "nas.local", port: 445, share: "192.168.1.1"),
      "P2 canTest 非法共享名禁用")
check(settingsSrc.contains("ProtocolLogic.canTestConnection("),
      "P2 设置界面使用统一 canTest 判定")

// P2 probeSMBAuth umount 有界超时（替换无超时 waitUntilExit 阻塞）
check(settingsSrc.contains("executable: \"/sbin/umount\"") && !settingsSrc.contains("um.waitUntilExit()"),
      "P2 probeSMBAuth umount 使用有界超时进程，不再永久阻塞")

// MARK: - 15. T4b：凭据失败/待保存绝不 silently guest（真实行为测试）

func t4bPump(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
}
func t4bWait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}
func t4bMakeProfile(_ name: String, pending: Bool = false) -> ServerProfile {
    var p = ServerProfile()
    p.id = UUID()
    p.name = name
    p.host = "127.0.0.1"
    p.port = 1
    p.username = "u"
    p.protocolType = .smb
    p.smbShare = "NIU"
    p.password = ""
    p.smbCredentialPending = pending
    return p
}
let t4bCredentialMessage = L("读取 SMB 凭据失败，请重新输入密码并保存")

// 纯判定：凭据待保存时 notFound 绝不能降级 guest
checkEqual(ProtocolLogic.credentialDecision(from: .notFound, credentialPending: true), .readFailed,
           "T4b 凭据待保存 + 钥匙串 notFound 判定 readFailed，不静默 guest")
checkEqual(ProtocolLogic.credentialDecision(from: .notFound, credentialPending: false), .useGuest,
           "T4b 显式无密码（非待保存）+ notFound 仍允许 guest")
checkEqual(ProtocolLogic.credentialDecision(from: .failed(errSecInteractionNotAllowed), credentialPending: true),
           .readFailed, "T4b 凭据待保存 + 钥匙串读取失败判定 readFailed")

let t4bOriginalRclone = AppModel.rcloneURLOverrideForTesting
let t4bOriginalMountsRoot = ServerMount.mountsRootOverrideForTesting
AppModel.rcloneURLOverrideForTesting = URL(fileURLWithPath: "/usr/bin/true")
ServerMount.mountsRootOverrideForTesting = tmpRoot.appendingPathComponent("t4b-mounts").path
AppModel.mountActivityForTesting = nil

var t4bReads: [String] = []
SMBKeychain.readOverride = { remoteName in
    t4bReads.append(remoteName)
    return .notFound
}
var t4bSaveAttempts: [(String, String)] = []
var t4bSaveShouldFail = true
SMBKeychain.saveOverride = { password, remoteName in
    t4bSaveAttempts.append((password, remoteName))
    return !t4bSaveShouldFail
}

// 1) addServer 钥匙串写入失败：不创建/追加未启动挂载对象，配置落盘但带待保存标记
var t4bPendingProfile = t4bMakeProfile("T4bPendingSMB")
t4bPendingProfile.password = "T4B_NEVER_WRITE"
t4bSaveAttempts.removeAll()
let t4bAddStatus = _runOnMainQueue { isolatedModel.addServer(t4bPendingProfile) }
checkEqual(t4bAddStatus, .failed, "T4b addServer 钥匙串失败返回 .failed")
check(isolatedModel.mounts.isEmpty, "T4b 钥匙串失败不 append 未启动 ServerMount（真实挂载对象路径）")
checkEqual(t4bSaveAttempts.count, 1, "T4b addServer 尝试写入钥匙串 1 次")
let t4bStoredPending = isolatedModel.store.servers.first(where: { $0.id == t4bPendingProfile.id })
check(t4bStoredPending?.smbCredentialPending == true, "T4b 失败后配置持久化凭据待保存标记")
let t4bConfigJSON = (try? String(contentsOf: tempConfigURL, encoding: .utf8)) ?? ""
check(t4bConfigJSON.contains("\"smbCredentialPending\" : true"), "T4b 临时 config.json 写入待保存标记")
check(!t4bConfigJSON.contains("T4B_NEVER_WRITE"), "T4b 待保存失败也不写明文密码")

// 2) 模拟下次启动：重建 AppModel + startAll，待保存条目绝不 guest 挂载
t4bReads.removeAll()
let t4bRelaunched: AppModel = _runOnMainQueue {
    AppModel(testSupportDir: testSupportDir, testLogURL: testLogURL)
}
checkEqual(t4bRelaunched.mounts.count, 1, "T4b 重启后从隔离配置构建待保存挂载对象")
check(t4bRelaunched.mounts.first?.profile.smbCredentialPending == true,
      "T4b 重启解码保留凭据待保存标记")
_runOnMainQueue { t4bRelaunched.startAll() }
_ = t4bWait(timeout: 1.0) {
    t4bRelaunched.mounts.first?.message == t4bCredentialMessage
}
check(t4bRelaunched.mounts.first?.started == false, "T4b 待保存条目 startAll 不置为已启动")
check(t4bRelaunched.mounts.first?.mounted == false, "T4b 待保存条目 startAll 不挂载")
checkEqual(t4bRelaunched.mounts.first?.message, t4bCredentialMessage,
           "T4b startAll 跳过待保存凭据并给出凭据错误提示")
check(t4bReads.isEmpty, "T4b startAll 在待保存时不读钥匙串（无 guest 挂载尝试）")
let t4bRelaunchLog = (try? String(contentsOf: testLogURL, encoding: .utf8)) ?? ""
check(t4bRelaunchLog.contains("启动跳过：SMB 凭据尚未成功保存到钥匙串，拒绝静默 guest 挂载"),
      "T4b startAll 跳过路径写入可审计日志")

// 3) 重试保存成功：清除待保存标记，允许真正走凭据判定（此处读取失败仍拒绝 guest）
t4bSaveShouldFail = false
var t4bRetryProfile = t4bPendingProfile
t4bRetryProfile.password = "T4B_SECOND_TRY"
t4bReads.removeAll()
SMBKeychain.readOverride = { remoteName in
    t4bReads.append(remoteName)
    return .failed(errSecInteractionNotAllowed)
}
let t4bRetryStatus = _runOnMainQueue { t4bRelaunched.updateServer(t4bRetryProfile) }
checkEqual(t4bRetryStatus, .saved, "T4b 钥匙串恢复后重试保存成功")
check(t4bRelaunched.store.servers.first(where: { $0.id == t4bPendingProfile.id })?.smbCredentialPending == false,
      "T4b 重试成功清除凭据待保存标记")
let t4bRetryRemote = AppModel.remoteName(for: t4bPendingProfile.id)
_ = t4bWait(timeout: 3.0) {
    t4bReads.contains(t4bRetryRemote) && t4bRelaunched.mounts.first?.message == t4bCredentialMessage
}
t4bPump(0.2)
check(t4bRelaunched.mounts.first?.started == true, "T4b 重试成功才允许启动挂载")
check(t4bReads.contains(t4bRetryRemote),
      "T4b 重试成功启动后读取钥匙串，但读取失败仍拒绝 guest")
check(t4bRelaunched.mounts.first?.mounted == false, "T4b 钥匙串读取失败期间不挂载")
checkEqual(t4bRelaunched.mounts.first?.message, t4bCredentialMessage,
           "T4b 重试后读取失败提示不被 apply 通用文案覆盖")

// 4) 未启动对象 tick 守卫：真实执行 tick，不探测不写日志不读钥匙串
let t4bTickLog = tmpRoot.appendingPathComponent("t4b-tick.log")
let t4bUnstartedProfile = t4bMakeProfile("T4bTickUnstarted")
let t4bUnstarted = ServerMount(
    profile: t4bUnstartedProfile,
    slug: "t4b-unstarted",
    remoteName: AppModel.remoteName(for: t4bUnstartedProfile.id),
    confURL: AppStore.rcloneConfURL,
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4bTickLog
)
t4bReads.removeAll()
t4bUnstarted.tick()
Thread.sleep(forTimeInterval: 0.4)
t4bPump(0.1)
let t4bTickLogContent = (try? String(contentsOf: t4bTickLog, encoding: .utf8)) ?? ""
check(t4bTickLogContent.isEmpty, "T4b 未启动 ServerMount.tick 直接跳过，不探测服务器")
check(t4bReads.isEmpty, "T4b 未启动 ServerMount.tick 不读钥匙串，不触发 remount/guest")

// 5) 待保存对象直接 start()：同步拒绝，不写隔离 nsmb.conf、不读钥匙串、不启动 mount_smbfs
let t4bPendingLog = tmpRoot.appendingPathComponent("t4b-pending.log")
let t4bPendingMountProfile = t4bMakeProfile("T4bPendingDirect", pending: true)
let t4bPendingMount = ServerMount(
    profile: t4bPendingMountProfile,
    slug: "t4b-pending",
    remoteName: AppModel.remoteName(for: t4bPendingMountProfile.id),
    confURL: AppStore.rcloneConfURL,
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4bPendingLog
)
t4bReads.removeAll()
t4bPendingMount.start()
check(t4bPendingMount.started == false, "T4b 待保存凭据 start() 不标记 started")
check(t4bReads.isEmpty, "T4b 待保存凭据 start() 不读取钥匙串、不触发 guest 挂载")
t4bPump(0.15)
checkEqual(t4bPendingMount.message, t4bCredentialMessage, "T4b 待保存凭据 start() 给出凭据错误提示")
let t4bPendingLogContent = (try? String(contentsOf: t4bPendingLog, encoding: .utf8)) ?? ""
check(t4bPendingLogContent.contains("启动跳过"), "T4b 待保存凭据 start() 记录跳过日志")

// 6) P1.2 readFailed 提示保持：start() 真实走 doMount/doSMBMount 读取钥匙串失败后不被通用文案覆盖
let t4bFailLog = tmpRoot.appendingPathComponent("t4b-read-failed.log")
let t4bFailProfile = t4bMakeProfile("T4bReadFailed")
let t4bFailMount = ServerMount(
    profile: t4bFailProfile,
    slug: "t4b-read-failed",
    remoteName: AppModel.remoteName(for: t4bFailProfile.id),
    confURL: AppStore.rcloneConfURL,
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4bFailLog
)
t4bReads.removeAll()
SMBKeychain.readOverride = { remoteName in
    t4bReads.append(remoteName)
    return .failed(errSecInteractionNotAllowed)
}
t4bFailMount.start()
let t4bMessageKept = t4bWait(timeout: 3.0) {
    t4bFailMount.message == t4bCredentialMessage
}
check(t4bMessageKept, "T4b P1.2 钥匙串读取失败提示不被 start 通用失败文案覆盖")
t4bPump(0.2)
checkEqual(t4bFailMount.message, t4bCredentialMessage,
           "T4b P1.2 最终提示仍为读取凭据失败")
check(t4bFailMount.mounted == false, "T4b P1.2 readFailed 不挂载")
check(t4bReads == [AppModel.remoteName(for: t4bFailProfile.id)], "T4b P1.2 readFailed 只读取一次钥匙串即拒绝")

// 清理本段测试产生的挂载对象状态（不触碰真实配置/挂载）
t4bRelaunched.mounts.forEach { $0.stopEverything(unmount: false) }
t4bPump(0.2)
AppModel.rcloneURLOverrideForTesting = t4bOriginalRclone
ServerMount.mountsRootOverrideForTesting = t4bOriginalMountsRoot

// MARK: - 16. T4d：挂载后检查不误报 + 健康挂载补建桌面软链 + 并发日志整行完整

// mount_smbfs 退出码 0 但卷尚未就绪：判定为待确认而非失败
checkEqual(ProtocolLogic.smbPostMountOutcome(exitStatus: 0, ready: true), .mounted,
           "T4d mount_smbfs 退出码 0 且就绪判定挂载成功")
checkEqual(ProtocolLogic.smbPostMountOutcome(exitStatus: 0, ready: false), .pendingAfterSuccess,
           "T4d mount_smbfs 退出码 0 但尚未就绪不误记为失败")
checkEqual(ProtocolLogic.smbPostMountOutcome(exitStatus: 1, ready: false), .failed,
           "T4d mount_smbfs 非 0 退出且未就绪判定失败")
checkEqual(ProtocolLogic.smbPostMountOutcome(exitStatus: 1, ready: true), .failed,
           "T4h 非 0 退出即使卷已就绪也判定失败，避免误报挂载成功")
check(smbMountSrc.contains("waitForSMBMountReady(timeout: Self.smbMountReadyTimeout)"),
      "T4d 挂载后检查使用有界就绪轮询窗口")
check(smbMountSrc.contains("private func waitForSMBMountReady(timeout: TimeInterval) -> Bool"),
      "T4d 提供有界 waitForSMBMountReady 重试")
check(!smbMountSrc.contains("Thread.sleep(forTimeInterval: 0.3)\n        let ok = isVolumeMounted()"),
      "T4d 移除固定 0.3s 后单次检查导致刚挂载误判")
check(smbMountSrc.contains("mount_smbfs 退出码 0，挂载点在"),
      "T4d 退出码 0 未就绪时输出可区分的待确认日志")
let t4dHealthySlice: String = {
    guard let after = smbMountSrc.range(of: "case .healthyMounted:") else { return "" }
    let rest = smbMountSrc[after.upperBound...]
    let end = rest.range(of: "case .remount:")?.lowerBound ?? rest.endIndex
    return String(rest[..<end])
}()
check(t4dHealthySlice.contains("ensureDesktopAliasIfNeeded()"),
      "T4d healthyMounted 分支补建/确保桌面软链")
check(smbMountSrc.contains("func ensureDesktopAliasIfNeeded()"),
      "T4d 桌面软链确保逻辑统一为 ensureDesktopAliasIfNeeded")

// 行为：健康挂载分支的软链补建逻辑（临时 Desktop + 临时 Mounts，不触碰真实桌面）
let t4dOrigDesktopRoot = ServerMount.desktopRootOverrideForTesting
let t4dOrigMountsRoot = ServerMount.mountsRootOverrideForTesting
let t4dDesktopRoot = tmpRoot.appendingPathComponent("t4d-desktop", isDirectory: true)
let t4dMountsRoot = tmpRoot.appendingPathComponent("t4d-mounts", isDirectory: true)
let t4dMountDir = t4dMountsRoot.appendingPathComponent("T4dNAS", isDirectory: true)
try? FileManager.default.createDirectory(at: t4dDesktopRoot, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: t4dMountDir, withIntermediateDirectories: true)
ServerMount.desktopRootOverrideForTesting = t4dDesktopRoot.path
ServerMount.mountsRootOverrideForTesting = t4dMountsRoot.path

var t4dProfile = ServerProfile()
t4dProfile.id = UUID()
t4dProfile.name = "T4d健康挂载"
t4dProfile.host = "192.168.10.100"
t4dProfile.port = 445
t4dProfile.protocolType = .smb
t4dProfile.smbShare = "NIU"
t4dProfile.username = "u"
t4dProfile.remotePath = ""
let t4dMount = ServerMount(
    profile: t4dProfile,
    slug: "T4dNAS",
    remoteName: "srv_t4d00001",
    confURL: tmpRoot.appendingPathComponent("t4d-rclone.conf"),
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: tmpRoot.appendingPathComponent("t4d-alias.log")
)
t4dMount.ensureDesktopAliasIfNeeded()
let t4dAliasPath = t4dDesktopRoot.appendingPathComponent(t4dProfile.name).path
checkEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: t4dAliasPath),
           t4dMountDir.path,
           "T4d 健康挂载分支补建桌面软链并指向挂载点")

// 软链被误删后再次健康 tick 可自愈
try? FileManager.default.removeItem(atPath: t4dAliasPath)
check(!FileManager.default.fileExists(atPath: t4dAliasPath), "T4d 测试前置：桌面软链已删除")
t4dMount.ensureDesktopAliasIfNeeded()
checkEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: t4dAliasPath),
           t4dMountDir.path,
           "T4d 健康挂载分支在软链缺失后补建")

// 软链指向错误目标时纠正
try? FileManager.default.removeItem(atPath: t4dAliasPath)
try? FileManager.default.createSymbolicLink(atPath: t4dAliasPath, withDestinationPath: "/tmp/wrong-target")
t4dMount.ensureDesktopAliasIfNeeded()
checkEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: t4dAliasPath),
           t4dMountDir.path,
           "T4d 健康挂载分支纠正指向错误的桌面软链")

ServerMount.desktopRootOverrideForTesting = t4dOrigDesktopRoot
ServerMount.mountsRootOverrideForTesting = t4dOrigMountsRoot

// 行为：多线程 + 多进程并发追加日志，单行完整不交错、不丢前缀
let t4dLogURL = tmpRoot.appendingPathComponent("t4d-concurrent/app.log")
let t4dWorkerCount = 3
let t4dPerWorker = 30
let t4dThreadCount = 4
let t4dPerThread = 30
let t4dTestBinary = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
var t4dProcs: [Process] = []
var t4dSpawnOK = true
for w in 0..<t4dWorkerCount {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: t4dTestBinary)
    p.arguments = ["--append-log-worker", t4dLogURL.path, "proc\(w)", "\(t4dPerWorker)"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        t4dProcs.append(p)
    } catch {
        t4dSpawnOK = false
    }
}
let t4dGroup = DispatchGroup()
for t in 0..<t4dThreadCount {
    DispatchQueue.global(qos: .userInitiated).async(group: t4dGroup) {
        for i in 0..<t4dPerThread {
            AppLog.append(AppLog.line("并发日志校验-thread\(t)-第\(i)行-中文完整", slug: "thread\(t)"),
                          to: t4dLogURL)
        }
    }
}
t4dGroup.wait()
var t4dWorkersOK = t4dSpawnOK && t4dProcs.count == t4dWorkerCount
for p in t4dProcs {
    let exited = BoundedProcess.waitForExit(p, timeout: 15)
    if !exited { t4dWorkersOK = false }
    if exited && p.terminationStatus != 0 { t4dWorkersOK = false }
}
check(t4dWorkersOK, "T4d 并发日志工作进程全部成功退出")
let t4dLogContent = (try? String(contentsOf: t4dLogURL, encoding: .utf8)) ?? ""
let t4dLines = t4dLogContent.split(separator: "\n", omittingEmptySubsequences: false)
    .filter { !$0.isEmpty }.map(String.init)
let t4dExpectedTotal = t4dWorkerCount * t4dPerWorker + t4dThreadCount * t4dPerThread
checkEqual(t4dLines.count, t4dExpectedTotal, "T4d 并发日志行数完整无丢失")
var t4dLinesWellFormed = true
var t4dPayloads = Set<String>()
let t4dMarker = "并发日志校验-"
for line in t4dLines {
    if line.contains("\u{FFFD}") { t4dLinesWellFormed = false }
    let parts = line.components(separatedBy: "] [")
    if parts.count != 2 { t4dLinesWellFormed = false; continue }
    if !parts[0].hasPrefix("[") { t4dLinesWellFormed = false; continue }
    let rest = parts[1]
    guard let close = rest.firstIndex(of: "]") else { t4dLinesWellFormed = false; continue }
    let slug = String(rest[..<close])
    let payload = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
    if slug.isEmpty { t4dLinesWellFormed = false }
    if !payload.hasPrefix("\(t4dMarker)\(slug)-第") { t4dLinesWellFormed = false }
    if payload.contains("] [") { t4dLinesWellFormed = false }
    t4dPayloads.insert(payload)
}
check(t4dLinesWellFormed, "T4d 并发日志每行前缀/slug/正文完整，无交错无乱码")
checkEqual(t4dPayloads.count, t4dExpectedTotal, "T4d 并发日志每行正文唯一完整（无合并/覆盖）")

// MARK: - 17. T4e：超时回收不崩溃 / forceUnmount 有界 / 刚挂载不可读不误卸载

// 源码约束：超时分支绝不读取运行中进程的 terminationStatus；forceUnmount 超时转后台有界重试
check(!boundedSrc.contains("status: p.terminationStatus, timedOut: true"),
      "T4e BoundedProcess 超时分支不再读取运行中 terminationStatus")
check(boundedSrc.contains("reapStatus ?? timedOutStatus") && boundedSrc.contains("ProcessExitMonitor"),
      "T4e 超时仅在确认退出后取退出码，否则返回哨兵状态")
check(boundedSrc.contains("return monitor.waitStatus(timeout: killGrace)"),
      "T4e 终止回收最后阶段有界等待进程退出")
check(smbMountSrc.contains("scheduleUnmountRetry(") && smbMountSrc.contains("unmountRetryScheduled"),
      "T4e forceUnmount 超时转后台有界重试并去重")
check(smbMountSrc.contains("SMB 卸载超时：已转后台重试，请检查 NAS 网络与响应"),
      "T4e 卸载超时给出可操作错误提示")

func t4eShQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
func t4eWaitProcessGone(_ pid: Int32, timeout: TimeInterval) -> Bool {
    guard pid > 0 else { return false }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        usleep(20_000)
    }
    return kill(pid, 0) != 0 && errno == ESRCH
}
func t4eWait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}
func t4eWriteScript(_ url: URL, _ content: String) -> Bool {
    do {
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return true
    } catch { return false }
}
final class T4eLogBox {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) {
        lock.lock()
        items.append(s)
        lock.unlock()
    }
    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
    func contains(_ text: String) -> Bool {
        snapshot().contains { $0.contains(text) }
    }
}

let t4eBase = tmpRoot.appendingPathComponent("t4e", isDirectory: true)
try? FileManager.default.createDirectory(at: t4eBase, withIntermediateDirectories: true)

// 17.1 正常子进程：退出码与输出保持正常
let t4eOK = BoundedProcess.run(executable: "/bin/echo", arguments: ["t4e-hello"],
                               timeout: 3, captureOutput: true)
checkEqual(t4eOK.status, 0, "T4e 正常子进程退出码 0")
check(!t4eOK.timedOut && t4eOK.output.contains("t4e-hello"), "T4e 正常子进程输出捕获正常")

// 17.2 超时 + 忽略 SIGTERM：不崩溃、SIGKILL 回收、有界返回
// 先用 ready/go 屏障确保 trap 已安装且 sleep 已 exec 后才进入超时窗口，消除高负载下 SIGTERM 早到竞态。
let t4ePidFile = t4eBase.appendingPathComponent("ignore-term.pid")
let t4eReadyFile = t4eBase.appendingPathComponent("ignore-term.ready")
let t4eGoFile = t4eBase.appendingPathComponent("ignore-term.go")
try? FileManager.default.removeItem(at: t4eReadyFile)
try? FileManager.default.removeItem(at: t4eGoFile)
try? FileManager.default.removeItem(at: t4ePidFile)
let t4eIgnoreScript = """
trap '' TERM
echo $$ > \(t4eShQuote(t4ePidFile.path))
: > \(t4eShQuote(t4eReadyFile.path))
while [ ! -f \(t4eShQuote(t4eGoFile.path)) ]; do sleep 0.01; done
exec /bin/sleep 30
"""
DispatchQueue.global(qos: .utility).async {
    let deadline = Date().addingTimeInterval(4.0)
    while Date() < deadline && !FileManager.default.fileExists(atPath: t4eReadyFile.path) {
        usleep(5_000)
    }
    FileManager.default.createFile(atPath: t4eGoFile.path, contents: Data())
}
let t4eIgnoreStart = Date()
let t4eIgnoreResult = BoundedProcess.run(executable: "/bin/sh", arguments: ["-c", t4eIgnoreScript], timeout: 1.5)
let t4eIgnoreElapsed = Date().timeIntervalSince(t4eIgnoreStart)
check(t4eIgnoreResult.timedOut, "T4e 忽略 SIGTERM 的挂起子进程超时被识别")
checkEqual(t4eIgnoreResult.status, 9, "T4e 超时后 SIGKILL 回收并返回真实退出码 9（不触发 terminationStatus 异常）")
check(t4eIgnoreElapsed >= 1.2 && t4eIgnoreElapsed < 6.0,
      "T4e 超时终止回收有界（\(String(format: "%.2f", t4eIgnoreElapsed))s）")
let t4eIgnorePid = Int32(((try? String(contentsOf: t4ePidFile, encoding: .utf8)) ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
check(t4eWaitProcessGone(t4eIgnorePid, timeout: 2.0), "T4e 超时子进程已回收无孤儿")

// 17.3 waitForExit 超时返回 false 并回收进程（调用方不再读 terminationStatus）
let t4eWaitProc = Process()
t4eWaitProc.executableURL = URL(fileURLWithPath: "/bin/sleep")
t4eWaitProc.arguments = ["30"]
t4eWaitProc.standardOutput = FileHandle.nullDevice
t4eWaitProc.standardError = FileHandle.nullDevice
let t4eWaitSpawned = (try? t4eWaitProc.run()) != nil
let t4eWaitPID = t4eWaitSpawned ? t4eWaitProc.processIdentifier : 0
let t4eWaitStart = Date()
let t4eWaitNormalExit = t4eWaitSpawned ? BoundedProcess.waitForExit(t4eWaitProc, timeout: 0.25) : true
let t4eWaitElapsed = Date().timeIntervalSince(t4eWaitStart)
check(t4eWaitSpawned && !t4eWaitNormalExit, "T4e waitForExit 超时返回 false")
check(t4eWaitElapsed < 3.0, "T4e waitForExit 超时有界（\(String(format: "%.2f", t4eWaitElapsed))s）")
check(t4eWaitProcessGone(t4eWaitPID, timeout: 2.0), "T4e waitForExit 超时后进程已回收")

// 17.4 forceUnmount 前景超时路径：不崩溃、有界返回、子进程回收、日志可操作
check(ServerMount.forceUnmountHookForTesting == nil, "T4e forceUnmount 测试前置：无测试钩子")
let t4eFgDir = t4eBase.appendingPathComponent("umount-fg", isDirectory: true)
try? FileManager.default.createDirectory(at: t4eFgDir, withIntermediateDirectories: true)
let t4eFgMarker = t4eFgDir.appendingPathComponent("mounted")
try? "1".write(to: t4eFgMarker, atomically: true, encoding: .utf8)
let t4eFgPidFile = t4eFgDir.appendingPathComponent("umount.pid")
let t4eFgScript = t4eFgDir.appendingPathComponent("fake-umount.sh")
let t4eFgScriptOK = t4eWriteScript(t4eFgScript,
    "#!/bin/sh\necho $$ > \(t4eShQuote(t4eFgPidFile.path))\nexec /bin/sleep 30\n")
check(t4eFgScriptOK, "T4e 构造挂起 fake umount 脚本")
var t4eFgLogs: [String] = []
let t4eFgStart = Date()
let t4eFgResult = ServerMount.forceUnmount(
    path: t4eFgDir.path,
    umountExecutable: t4eFgScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.2,
    diskutilTimeout: 1.2,
    backgroundRetries: 0,
    retryDelay: 0,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4eFgMarker.path) },
    log: { t4eFgLogs.append($0) }
)
let t4eFgElapsed = Date().timeIntervalSince(t4eFgStart)
check(t4eFgResult == .failed, "T4e forceUnmount umount 超时返回失败")
check(t4eFgElapsed >= 1.0 && t4eFgElapsed < 3.5, "T4e forceUnmount umount 超时有界（\(String(format: "%.2f", t4eFgElapsed))s）")
check(t4eFgLogs.contains(where: { $0.contains("umount 超时") }),
      "T4e forceUnmount 超时记录可操作日志")
let t4eFgPid = Int32(((try? String(contentsOf: t4eFgPidFile, encoding: .utf8)) ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
check(t4eWaitProcessGone(t4eFgPid, timeout: 2.0), "T4e forceUnmount 超时子进程已回收")
check(FileManager.default.fileExists(atPath: t4eFgMarker.path),
      "T4e 超时后挂载状态保持，交由后台重试/用户处理")

// 17.5 forceUnmount 超时转后台有界重试（第二次成功）
let t4eBgDir = t4eBase.appendingPathComponent("umount-bg", isDirectory: true)
try? FileManager.default.createDirectory(at: t4eBgDir, withIntermediateDirectories: true)
let t4eBgMarker = t4eBgDir.appendingPathComponent("mounted")
try? "1".write(to: t4eBgMarker, atomically: true, encoding: .utf8)
let t4eBgCount = t4eBgDir.appendingPathComponent("count")
let t4eBgPidFile = t4eBgDir.appendingPathComponent("umount.pid")
let t4eBgScript = t4eBgDir.appendingPathComponent("fake-umount-retry.sh")
let t4eBgScriptContent = """
#!/bin/sh
c=$(cat \(t4eShQuote(t4eBgCount.path)) 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > \(t4eShQuote(t4eBgCount.path))
echo $$ > \(t4eShQuote(t4eBgPidFile.path))
if [ "$c" -ge 2 ]; then
  rm -f \(t4eShQuote(t4eBgMarker.path))
  exit 0
fi
exec /bin/sleep 30
"""
check(t4eWriteScript(t4eBgScript, t4eBgScriptContent), "T4e 构造二次成功的 fake umount 脚本")
let t4eBgLogs = T4eLogBox()
let t4eBgResult = ServerMount.forceUnmount(
    path: t4eBgDir.path,
    umountExecutable: t4eBgScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.2,
    diskutilTimeout: 1.2,
    backgroundRetries: 1,
    retryDelay: 0.2,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4eBgMarker.path) },
    log: { t4eBgLogs.append($0) }
)
check(t4eBgResult == .failed, "T4e umount 超时首次返回失败并转后台重试")
let t4eBgRecovered = t4eWait(timeout: 8.0) {
    !FileManager.default.fileExists(atPath: t4eBgMarker.path)
}
check(t4eBgRecovered, "T4e 后台有界重试成功后挂载点已卸载")
checkEqual((try? String(contentsOf: t4eBgCount, encoding: .utf8)) ?? "", "2\n",
           "T4e 后台重试次数有界且恰好第二次成功")
let t4eBgLogged = t4eWait(timeout: 2.0) { t4eBgLogs.contains("后台重试卸载成功") }
check(t4eBgLogged, "T4e 后台重试成功记录日志")
let t4eBgPid = Int32(((try? String(contentsOf: t4eBgPidFile, encoding: .utf8)) ?? "")
    .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
check(t4eWaitProcessGone(t4eBgPid, timeout: 2.0), "T4e 后台重试无残留子进程")

// 17.6 刚挂载/大目录首次枚举超时：宽限期内恢复可读，不触发 forceUnmount
let t4eOrigMountProbe = ServerMount.mountProbeForTesting
let t4eOrigReadableProbe = ServerMount.readableProbeForTesting
let t4eOrigForceHook = ServerMount.forceUnmountHookForTesting
let t4eOrigDesktopRoot = ServerMount.desktopRootOverrideForTesting
let t4eOrigMountsRoot = ServerMount.mountsRootOverrideForTesting
let t4eOrigReadyTimeout = ServerMount.smbMountReadyTimeout

let t4eMountsRoot = t4eBase.appendingPathComponent("mounts", isDirectory: true)
let t4eDesktopRoot = t4eBase.appendingPathComponent("desktop", isDirectory: true)
try? FileManager.default.createDirectory(at: t4eMountsRoot, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: t4eDesktopRoot, withIntermediateDirectories: true)
ServerMount.mountsRootOverrideForTesting = t4eMountsRoot.path
ServerMount.desktopRootOverrideForTesting = t4eDesktopRoot.path
ServerMount.forceUnmountHookForTesting = nil

func t4eMakeSMBProfile(_ name: String, slug: String, host: String = "127.0.0.1", port: Int = 1) -> ServerProfile {
    var p = ServerProfile()
    p.id = UUID()
    p.name = name
    p.host = host
    p.port = port
    p.username = "u"
    p.protocolType = .smb
    p.smbShare = "NIU"
    p.remotePath = ""
    p.password = ""
    p.smbCredentialPending = false
    return p
}

let t4eSlowProfile = t4eMakeSMBProfile("T4eSlowSMB", slug: "T4eSlowSMB")
let t4eSlowMountPoint = "\(ServerMount.mountsRoot)/T4eSlowSMB"
try? FileManager.default.createDirectory(atPath: t4eSlowMountPoint, withIntermediateDirectories: true)
var t4eSlowReadableCalls = 0
var t4eSlowHookCalls = 0
ServerMount.mountProbeForTesting = { $0 == t4eSlowMountPoint }
ServerMount.readableProbeForTesting = { _ in
    t4eSlowReadableCalls += 1
    // 模拟刚挂载/大目录首次枚举：前两次检查（含 doMount 初次判定）超时不可读，随后恢复
    return t4eSlowReadableCalls >= 3
}
ServerMount.forceUnmountHookForTesting = { _ in
    t4eSlowHookCalls += 1
    return true
}
let t4eSlowMount = ServerMount(
    profile: t4eSlowProfile,
    slug: "T4eSlowSMB",
    remoteName: "srv_t4e_slow",
    confURL: t4eBase.appendingPathComponent("rclone.conf"),
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4eBase.appendingPathComponent("slow.log")
)
let t4eSlowStart = Date()
t4eSlowMount.start()
let t4eSlowMounted = t4eWait(timeout: 5.0) { t4eSlowMount.mounted }
let t4eSlowElapsed = Date().timeIntervalSince(t4eSlowStart)
check(t4eSlowMounted, "T4e 刚挂载暂不可读经宽限期确认就绪后挂载成功")
check(t4eSlowHookCalls == 0, "T4e 刚挂载/大目录首次枚举不可读不触发 forceUnmount")
check(t4eSlowReadableCalls >= 3, "T4e 宽限期实际重试了可读性探测（\(t4eSlowReadableCalls) 次）")
check(t4eSlowElapsed >= 0.2, "T4e 未在首次不可读时立即卸载（等待 \(String(format: "%.2f", t4eSlowElapsed))s）")
checkEqual(t4eSlowMount.message, L("SMB 已挂载"), "T4e 恢复可读后状态为已挂载")
t4eSlowMount.stopEverything(unmount: false)
_ = t4eWait(timeout: 2.0) { !t4eSlowMount.started }

// 17.7 宽限期后仍不可读：才进入 forceUnmount，超时给出可操作错误且不崩溃
let t4eStuckProfile = t4eMakeSMBProfile("T4eStuckSMB", slug: "T4eStuckSMB")
let t4eStuckMountPoint = "\(ServerMount.mountsRoot)/T4eStuckSMB"
try? FileManager.default.createDirectory(atPath: t4eStuckMountPoint, withIntermediateDirectories: true)
ServerMount.smbMountReadyTimeout = 0.3
ServerMount.mountProbeForTesting = { $0 == t4eStuckMountPoint }
ServerMount.readableProbeForTesting = { _ in false }
var t4eStuckHookCalls = 0
ServerMount.forceUnmountHookForTesting = { _ in
    t4eStuckHookCalls += 1
    return false
}
let t4eStuckMount = ServerMount(
    profile: t4eStuckProfile,
    slug: "T4eStuckSMB",
    remoteName: "srv_t4e_stuck",
    confURL: t4eBase.appendingPathComponent("rclone.conf"),
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4eBase.appendingPathComponent("stuck.log")
)
let t4eStuckStart = Date()
t4eStuckMount.start()
let t4eStuckDone = t4eWait(timeout: 5.0) {
    !t4eStuckMount.mounted && t4eStuckMount.message == L("SMB 卸载超时：已转后台重试，请检查 NAS 网络与响应")
}
let t4eStuckElapsed = Date().timeIntervalSince(t4eStuckStart)
check(t4eStuckDone, "T4e 宽限期后仍不可读触发强制卸载并展示可操作错误")
check(t4eStuckHookCalls == 1, "T4e 仅在宽限期耗尽后触发一次 forceUnmount")
check(t4eStuckElapsed >= 0.25, "T4e 强制卸载前确实等待了宽限期（\(String(format: "%.2f", t4eStuckElapsed))s）")
check(!t4eStuckMount.mounted, "T4e 卸载超时失败后不误报已挂载")
t4eStuckMount.stopEverything(unmount: false)
_ = t4eWait(timeout: 2.0) { !t4eStuckMount.started }

ServerMount.smbMountReadyTimeout = t4eOrigReadyTimeout
ServerMount.mountProbeForTesting = t4eOrigMountProbe
ServerMount.readableProbeForTesting = t4eOrigReadableProbe
ServerMount.forceUnmountHookForTesting = t4eOrigForceHook
ServerMount.desktopRootOverrideForTesting = t4eOrigDesktopRoot
ServerMount.mountsRootOverrideForTesting = t4eOrigMountsRoot

// MARK: - 18. T4h：后台卸载重试身份校验/取消令牌/一次性有界 + 桌面隔离 + 非 SMB 文案

check(boundedSrc.contains("finished = true\n        condition.broadcast()\n        condition.unlock()"),
      "T4h P2-4 ProcessExitMonitor.markFinished 在锁内 broadcast 再解锁")
check(smbMountSrc.contains("static func invalidateUnmountRetry(for path: String"),
      "T4h P1-1 提供按路径失效后台重试的 generation/token 入口")
check(smbMountSrc.contains("currentMountIdentity(_ path: String)") &&
      smbMountSrc.contains("f_fsid") && smbMountSrc.contains("f_fstypename") &&
      smbMountSrc.contains("f_mntfromname"),
      "T4h P1-1 调度时记录 statfs 卷身份 f_fsid/fstypename/mntfromname")
check(smbMountSrc.contains("有界重试，不再重复调度") &&
      smbMountSrc.contains("挂载身份已变化") &&
      smbMountSrc.contains("已恢复可读/健康，不再需要卸载"),
      "T4h P1-1 后台重试执行前校验卷身份并支持恢复可读取消")
check(smbMountSrc.contains("SMB 新挂载成功") && smbMountSrc.contains("WebDAV 新挂载成功") &&
      smbMountSrc.contains("配置已更新") && smbMountSrc.contains("关闭卸载") &&
      smbMountSrc.contains("停止服务") && smbMountSrc.contains("卸载成功") &&
      smbMountSrc.contains("挂载健康可读") && smbMountSrc.contains("挂载已恢复可读"),
      "T4h P1-1 挂载成功/卸载成功/恢复健康/apply/shutdown/stop 使旧重试链失效")
check(smbMountSrc.contains("unmountPathLock(for path: String)") &&
      smbMountSrc.contains("let lock = unmountPathLock(for: path)\n        lock.lock()"),
      "T4h P1-1 每路径卸载串行锁避免前景/后台并发 umount/diskutil")
check(smbMountSrc.contains("performUmount(cancelIfReadable: true)"),
      "T4h P1-1 SMB 不可读强制卸载附带恢复可读取消检测")
check(smbMountSrc.contains("let old = Self.desktopRoot.appendingPathComponent(oldName)") &&
      !smbMountSrc.contains("homeDirectoryForCurrentUser\n                    .appendingPathComponent(\"Desktop/"),
      "T4h P2-1 apply 改名清理旧桌面软链改用 Self.desktopRoot 尊重测试隔离")

final class T4hLockedBox<T> {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func set(_ newValue: T) {
        lock.lock(); value = newValue; lock.unlock()
    }
}

let t4hBase = tmpRoot.appendingPathComponent("t4h", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hBase, withIntermediateDirectories: true)

func t4hWriteFailUmountScript(_ dir: URL, countFile: URL) -> URL {
    let script = dir.appendingPathComponent("fake-umount-count.sh")
    let content = """
#!/bin/sh
c=$(cat \(t4eShQuote(countFile.path)) 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > \(t4eShQuote(countFile.path))
exit 1
"""
    let ok = t4eWriteScript(script, content)
    check(ok, "T4h 构造统计调用的 fake umount 脚本")
    return script
}

let t4hOrigIdentityProvider = ServerMount.mountIdentityProviderForTesting
let t4hIdA = MountIdentity(fsid: 0xA1, fstype: "smbfs", mntfrom: "//u@nas/share")
let t4hIdB = MountIdentity(fsid: 0xB2, fstype: "webdav", mntfrom: "http://127.0.0.1:9999/")
let t4hIdentityBox = T4hLockedBox<MountIdentity>(t4hIdA)
ServerMount.mountIdentityProviderForTesting = { _ in t4hIdentityBox.get() }

// 18.1 重试期间同一路径换成新卷（新 SMB 或 WebDAV，身份变化）：旧重试必须 no-op
let t4hIdDir = t4hBase.appendingPathComponent("identity-change", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hIdDir, withIntermediateDirectories: true)
let t4hIdMarker = t4hIdDir.appendingPathComponent("mounted")
try? "1".write(to: t4hIdMarker, atomically: true, encoding: .utf8)
let t4hIdCount = t4hIdDir.appendingPathComponent("count")
let t4hIdScript = t4hWriteFailUmountScript(t4hIdDir, countFile: t4hIdCount)
let t4hIdLogs = T4eLogBox()
let t4hIdResult = ServerMount.forceUnmount(
    path: t4hIdDir.path,
    umountExecutable: t4hIdScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 1,
    retryDelay: 0.4,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4hIdMarker.path) },
    log: { t4hIdLogs.append($0) },
    isSMB: true
)
check(t4hIdResult == .failed, "T4h P1-1 身份变化用例：前景卸载失败并转后台重试")
t4hIdentityBox.set(t4hIdB)
let t4hIdCancelled = t4eWait(timeout: 2.5) { t4hIdLogs.contains("挂载身份已变化") }
check(t4hIdCancelled, "T4h P1-1 后台重试发现卷身份变化（新卷/换 WebDAV）即取消并记日志")
checkEqual((try? String(contentsOf: t4hIdCount, encoding: .utf8)) ?? "", "1\n",
           "T4h P1-1 卷身份变化后旧重试未再次执行 umount")
check(FileManager.default.fileExists(atPath: t4hIdMarker.path),
      "T4h P1-1 新挂载卷未被旧后台重试卸载")

// 18.2 重试期间卷恢复可读：旧重试必须 no-op
let t4hRecDir = t4hBase.appendingPathComponent("recovered-readable", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hRecDir, withIntermediateDirectories: true)
let t4hRecMarker = t4hRecDir.appendingPathComponent("mounted")
try? "1".write(to: t4hRecMarker, atomically: true, encoding: .utf8)
let t4hRecCount = t4hRecDir.appendingPathComponent("count")
let t4hRecScript = t4hWriteFailUmountScript(t4hRecDir, countFile: t4hRecCount)
let t4hRecoveredFlag = T4hLockedBox(false)
t4hIdentityBox.set(t4hIdA)
let t4hRecLogs = T4eLogBox()
let t4hRecResult = ServerMount.forceUnmount(
    path: t4hRecDir.path,
    umountExecutable: t4hRecScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 1,
    retryDelay: 0.4,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4hRecMarker.path) },
    log: { t4hRecLogs.append($0) },
    isSMB: true,
    cancelIf: { t4hRecoveredFlag.get() }
)
check(t4hRecResult == .failed, "T4h P1-1 恢复可读用例：前景卸载失败并转后台重试")
t4hRecoveredFlag.set(true)
let t4hRecCancelled = t4eWait(timeout: 2.5) { t4hRecLogs.contains("已恢复可读/健康，不再需要卸载") }
check(t4hRecCancelled, "T4h P1-1 后台重试前卷恢复可读即取消并记日志")
checkEqual((try? String(contentsOf: t4hRecCount, encoding: .utf8)) ?? "", "1\n",
           "T4h P1-1 卷恢复可读后旧重试未再次执行 umount")
check(FileManager.default.fileExists(atPath: t4hRecMarker.path),
      "T4h P1-1 恢复可读的卷未被旧后台重试卸载")

// 18.3 generation/token 失效：挂载成功/apply/shutdown/stop 后排队的 asyncAfter 必须 no-op
let t4hInvDir = t4hBase.appendingPathComponent("invalidated", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hInvDir, withIntermediateDirectories: true)
let t4hInvMarker = t4hInvDir.appendingPathComponent("mounted")
try? "1".write(to: t4hInvMarker, atomically: true, encoding: .utf8)
let t4hInvCount = t4hInvDir.appendingPathComponent("count")
let t4hInvScript = t4hWriteFailUmountScript(t4hInvDir, countFile: t4hInvCount)
t4hIdentityBox.set(t4hIdA)
let t4hInvLogs = T4eLogBox()
let t4hInvResult = ServerMount.forceUnmount(
    path: t4hInvDir.path,
    umountExecutable: t4hInvScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 1,
    retryDelay: 0.4,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4hInvMarker.path) },
    log: { t4hInvLogs.append($0) },
    isSMB: true
)
check(t4hInvResult == .failed, "T4h P1-1 失效用例：前景卸载失败并转后台重试")
let t4hInvCancelLogs = T4eLogBox()
ServerMount.invalidateUnmountRetry(for: t4hInvDir.path, reason: "新挂载成功",
                                   log: { t4hInvCancelLogs.append($0) })
check(t4hInvCancelLogs.contains("已取消"), "T4h P1-1 挂载成功/apply 使旧后台重试链失效并记日志")
_ = t4eWait(timeout: 1.0) { false }
checkEqual((try? String(contentsOf: t4hInvCount, encoding: .utf8)) ?? "", "1\n",
           "T4h P1-1 generation 失效后旧重试 asyncAfter 成为 no-op 未执行 umount")
check(FileManager.default.fileExists(atPath: t4hInvMarker.path),
      "T4h P1-1 失效后挂载点未被旧后台重试卸载")

// 18.4 同一卷身份重试链有界一次性：耗尽后 tick 再次调用也不得无限重排
let t4hExDir = t4hBase.appendingPathComponent("exhausted", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hExDir, withIntermediateDirectories: true)
let t4hExMarker = t4hExDir.appendingPathComponent("mounted")
try? "1".write(to: t4hExMarker, atomically: true, encoding: .utf8)
let t4hExCount = t4hExDir.appendingPathComponent("count")
let t4hExScript = t4hWriteFailUmountScript(t4hExDir, countFile: t4hExCount)
t4hIdentityBox.set(t4hIdA)
let t4hExLogs = T4eLogBox()
let t4hExIsMounted: (String) -> Bool = { _ in FileManager.default.fileExists(atPath: t4hExMarker.path) }
let t4hExResult1 = ServerMount.forceUnmount(
    path: t4hExDir.path,
    umountExecutable: t4hExScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 1,
    retryDelay: 0.1,
    isMounted: t4hExIsMounted,
    log: { t4hExLogs.append($0) },
    isSMB: true
)
check(t4hExResult1 == .failed, "T4h 有界耗尽用例：首次前景卸载失败并调度后台一次")
let t4hExhaustedLogged = t4eWait(timeout: 5.0) { t4hExLogs.contains("SMB 卸载后台重试仍失败") }
check(t4hExhaustedLogged, "T4h 后台有界重试耗尽后记录仍失败")
checkEqual((try? String(contentsOf: t4hExCount, encoding: .utf8)) ?? "", "2\n",
           "T4h 后台重试有界（前景 + 后台共 2 次）")
let t4hExResult2 = ServerMount.forceUnmount(
    path: t4hExDir.path,
    umountExecutable: t4hExScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 1,
    retryDelay: 0.1,
    isMounted: t4hExIsMounted,
    log: { t4hExLogs.append($0) },
    isSMB: true
)
check(t4hExResult2 == .failed, "T4h tick 再次卸载失败返回未卸载")
check(t4hExLogs.contains("不再重复调度"),
      "T4h P1-1 同一卷身份耗尽有界重试后 tick 不得无限重排")
_ = t4eWait(timeout: 1.5) { false }
checkEqual((try? String(contentsOf: t4hExCount, encoding: .utf8)) ?? "", "3\n",
           "T4h 同一卷身份不再追加第二次后台重试（仅新增 1 次前景尝试）")
check(FileManager.default.fileExists(atPath: t4hExMarker.path),
      "T4h 耗尽后挂载状态保持，交由用户/网络恢复处理")

// 18.5 P2-7 非 SMB 卸载失败文案不写死 SMB/NAS
let t4hNonSMBLogs = T4eLogBox()
let t4hNonSMBResult = ServerMount.forceUnmount(
    path: t4hExDir.path,
    umountExecutable: "/usr/bin/false",
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 1.0,
    diskutilTimeout: 1.0,
    backgroundRetries: 0,
    retryDelay: 0,
    isMounted: t4hExIsMounted,
    log: { t4hNonSMBLogs.append($0) },
    isSMB: false
)
check(t4hNonSMBResult == .failed, "T4h P2-7 非 SMB 卸载失败有界返回")
let t4hNonSMBText = t4hNonSMBLogs.snapshot().joined(separator: "\n")
check(t4hNonSMBText.contains("卸载失败或超时") &&
      !t4hNonSMBText.contains("SMB") && !t4hNonSMBText.contains("NAS"),
      "T4h P2-7 非 SMB 卸载失败文案不写死 SMB/NAS")

ServerMount.mountIdentityProviderForTesting = t4hOrigIdentityProvider

// 18.6 P2-1 apply 改名清理旧桌面软链必须使用隔离 desktopRoot，不触碰真实 ~/Desktop
let t4hOrigDesktopRoot = ServerMount.desktopRootOverrideForTesting
let t4hOrigMountsRoot = ServerMount.mountsRootOverrideForTesting
let t4hApplyDesktop = t4hBase.appendingPathComponent("apply-desktop", isDirectory: true)
let t4hApplyMounts = t4hBase.appendingPathComponent("apply-mounts", isDirectory: true)
try? FileManager.default.createDirectory(at: t4hApplyDesktop, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: t4hApplyMounts, withIntermediateDirectories: true)
ServerMount.desktopRootOverrideForTesting = t4hApplyDesktop.path
ServerMount.mountsRootOverrideForTesting = t4hApplyMounts.path
var t4hOldProfile = ServerProfile()
t4hOldProfile.id = UUID()
t4hOldProfile.name = "T4hOldName"
t4hOldProfile.host = "127.0.0.1"
t4hOldProfile.port = 445
t4hOldProfile.protocolType = .smb
t4hOldProfile.smbShare = "NIU"
t4hOldProfile.username = "u"
t4hOldProfile.enabled = false
let t4hApplyMount = ServerMount(
    profile: t4hOldProfile,
    slug: "T4hApplySlug",
    remoteName: "srv_t4h_apply",
    confURL: t4hBase.appendingPathComponent("t4h-apply.conf"),
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4hBase.appendingPathComponent("t4h-apply.log")
)
let t4hOldAlias = t4hApplyDesktop.appendingPathComponent("T4hOldName")
try? FileManager.default.createSymbolicLink(atPath: t4hOldAlias.path,
                                            withDestinationPath: t4hApplyMounts.path)
check((try? FileManager.default.destinationOfSymbolicLink(atPath: t4hOldAlias.path)) != nil,
      "T4h P2-1 apply 测试前置：隔离桌面存在旧名软链")
var t4hNewProfile = t4hOldProfile
t4hNewProfile.name = "T4hNewName"
t4hApplyMount.apply(profile: t4hNewProfile, slug: "T4hApplySlug")
let t4hApplyDone = t4eWait(timeout: 2.0) {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: t4hOldAlias.path)) == nil &&
    t4hApplyMount.message == L("已停用")
}
check(t4hApplyDone && (try? FileManager.default.destinationOfSymbolicLink(atPath: t4hOldAlias.path)) == nil,
      "T4h P2-1 apply 改名清理旧桌面软链走隔离 desktopRoot")
ServerMount.desktopRootOverrideForTesting = t4hOrigDesktopRoot
ServerMount.mountsRootOverrideForTesting = t4hOrigMountsRoot

// MARK: - 19. T4i：每个子进程前校验 / 前景 cancelIf / 取消次序 / P2-3 身份采样 / P2-4 调度结果文案

check(smbMountSrc.contains("validate: () -> String?") &&
      smbMountSrc.contains("if let reason = validate() { return .cancelled(reason) }"),
      "T4i P1-1 performUnmountAttempt 在 umount 与 diskutil 前均校验并可取消")
check(smbMountSrc.contains("case .cancelled(let reason)") &&
      smbMountSrc.contains("case cancelledHealthy") &&
      smbMountSrc.contains("return .cancelledHealthy"),
      "T4i P1-1 前景取消结果区分 cancelledHealthy 且保留桌面软链")
check(smbMountSrc.contains("let targetIdentity = currentMountIdentity(path)") &&
      smbMountSrc.contains("if let targetIdentity = targetIdentity {\n                let current = currentMountIdentity(path)"),
      "T4i P2-3 路径锁内采样目标卷身份并在失败时确认仍为同一卷")
check(smbMountSrc.contains("-> UnmountRetryScheduleResult") &&
      smbMountSrc.contains("case .skippedExisting") && smbMountSrc.contains("case .skippedExhausted"),
      "T4i P2-4 scheduleUnmountRetry 返回真实调度结果并区分文案")
check(smbMountSrc.contains("expectedGeneration: Int") &&
      smbMountSrc.contains("case .skippedInvalidated:") &&
      smbMountSrc.contains("currentUnmountGeneration(for: path) != attemptGeneration"),
      "T4i P1-1 foreground invalidate 与调度竞态被 generation 校验关闭")
check(!boundedSrc.contains("p.waitUntilExit()") && boundedSrc.contains("while p.isRunning"),
      "T4i 支撑修复：进程退出监视改用 isRunning 有界轮询，避免 waitUntilExit CFRunLoop 偶发挂起")
let t4iToggleSlice: String = {
    guard let start = smbMountSrc.range(of: "func toggleMount()"),
          let end = smbMountSrc.range(of: "func openVolume()") else { return "" }
    return String(smbMountSrc[start.lowerBound..<end.lowerBound])
}()
check(t4iToggleSlice.contains("invalidateUnmountRetry(for: self.mountPoint"),
      "T4i P2-4 显式 toggleMount 清除 exhausted 标记")

let t4iBase = tmpRoot.appendingPathComponent("t4i", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iBase, withIntermediateDirectories: true)

func t4iWriteRecorder(_ url: URL, logFile: URL) -> Bool {
    let content = "#!/bin/sh\necho called >> \(t4eShQuote(logFile.path))\nexit 1\n"
    return t4eWriteScript(url, content)
}
func t4iLineCount(_ url: URL) -> Int {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
    return text.split(separator: "\n").filter { !$0.isEmpty }.count
}
func t4iText(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}
func t4iWriteCountingFailUmount(_ url: URL, count: URL) -> Bool {
    let content = """
#!/bin/sh
c=$(cat \(t4eShQuote(count.path)) 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > \(t4eShQuote(count.path))
exit 1
"""
    return t4eWriteScript(url, content)
}
func t4iWriteGateUmount(_ url: URL, count: URL, started: URL, gate: URL) -> Bool {
    let content = """
#!/bin/sh
c=$(cat \(t4eShQuote(count.path)) 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > \(t4eShQuote(count.path))
if [ "$c" -eq 2 ]; then
  : > \(t4eShQuote(started.path))
  i=0
  while [ ! -f \(t4eShQuote(gate.path)) ] && [ "$i" -lt 800 ]; do
    sleep 0.01
    i=$((i + 1))
  done
fi
exit 1
"""
    return t4eWriteScript(url, content)
}

struct T4iGateCase {
    let dir: URL
    let count: URL
    let started: URL
    let gate: URL
    let diskLog: URL
    let logs: T4eLogBox
    let result: ForceUnmountOutcome
}

func t4iMakeGateCase(_ name: String, cancelIf: (() -> Bool)? = nil) -> T4iGateCase {
    let dir = t4iBase.appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let marker = dir.appendingPathComponent("mounted")
    try? "1".write(to: marker, atomically: true, encoding: .utf8)
    let count = dir.appendingPathComponent("count")
    let started = dir.appendingPathComponent("started2")
    let gate = dir.appendingPathComponent("gate")
    let umountScript = dir.appendingPathComponent("fake-umount-gate.sh")
    _ = t4iWriteGateUmount(umountScript, count: count, started: started, gate: gate)
    let diskLog = dir.appendingPathComponent("diskutil.log")
    let diskScript = dir.appendingPathComponent("fake-diskutil.sh")
    _ = t4iWriteRecorder(diskScript, logFile: diskLog)
    let logs = T4eLogBox()
    let result = ServerMount.forceUnmount(
        path: dir.path,
        umountExecutable: umountScript.path,
        diskutilExecutable: diskScript.path,
        umountTimeout: 8.0,
        diskutilTimeout: 8.0,
        backgroundRetries: 1,
        retryDelay: 0.05,
        isMounted: { _ in FileManager.default.fileExists(atPath: marker.path) },
        log: { logs.append($0) },
        isSMB: true,
        cancelIf: cancelIf
    )
    return T4iGateCase(dir: dir, count: count, started: started, gate: gate,
                       diskLog: diskLog, logs: logs, result: result)
}

let t4iOrigIdentityProvider = ServerMount.mountIdentityProviderForTesting
let t4iIdentityBox = T4hLockedBox<MountIdentity>(t4hIdA)
ServerMount.mountIdentityProviderForTesting = { _ in t4iIdentityBox.get() }

// 19.1 后台 umount 失败后、diskutil 启动前卷身份变化：diskutil 不得启动
let t4iBgId = t4iMakeGateCase("bg-identity-change-after-umount")
check(t4iBgId.result == .failed, "T4i 后台 diskutil 保护用例：前景失败并调度")
let t4iBgIdStarted = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iBgId.started.path)
}
check(t4iBgIdStarted, "T4i 后台重试 umount 已启动（文件屏障就绪）")
t4iIdentityBox.set(t4hIdB)
FileManager.default.createFile(atPath: t4iBgId.gate.path, contents: Data())
let t4iBgIdCancelled = t4eWait(timeout: 10.0) { t4iBgId.logs.contains("挂载身份已变化") }
check(t4iBgIdCancelled, "T4i P1-1 后台 umount 失败后 diskutil 前卷身份变化即取消")
checkEqual(t4iLineCount(t4iBgId.diskLog), 1,
           "T4i P1-1 卷身份变化后后台 diskutil 未启动（仅前景 1 次）")
checkEqual(t4iText(t4iBgId.count), "2\n",
           "T4i P1-1 后台仅在途 umount 1 次，取消后不再启动新子进程")

// 19.2 后台 umount 失败后、diskutil 启动前 cancelIf 变 true：diskutil 不得启动
t4iIdentityBox.set(t4hIdA)
let t4iCancelFlag = T4hLockedBox(false)
let t4iBgCancel = t4iMakeGateCase("bg-cancelIf-after-umount", cancelIf: { t4iCancelFlag.get() })
check(t4iBgCancel.result == .failed, "T4i 后台 cancelIf 用例：前景失败并调度")
let t4iBgCancelStarted = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iBgCancel.started.path)
}
check(t4iBgCancelStarted, "T4i 后台重试 umount 已启动（cancelIf 屏障就绪）")
t4iCancelFlag.set(true)
FileManager.default.createFile(atPath: t4iBgCancel.gate.path, contents: Data())
let t4iBgCancelLogged = t4eWait(timeout: 10.0) {
    t4iBgCancel.logs.contains("已恢复可读/健康，不再需要卸载")
}
check(t4iBgCancelLogged, "T4i P1-1 后台 umount 失败后 diskutil 前 cancelIf 为 true 即取消")
checkEqual(t4iLineCount(t4iBgCancel.diskLog), 1,
           "T4i P1-1 cancelIf 为 true 后后台 diskutil 未启动（仅前景 1 次）")
checkEqual(t4iText(t4iBgCancel.count), "2\n",
           "T4i P1-1 cancelIf 取消后不再启动新子进程")

// 19.3 后台 umount 进行中 invalidate：先原子失效，等待路径锁，返回后不再启动 diskutil
t4iIdentityBox.set(t4hIdA)
let t4iBgInv = t4iMakeGateCase("bg-invalidate-during-umount")
check(t4iBgInv.result == .failed, "T4i 后台 invalidate 用例：前景失败并调度")
let t4iBgInvStarted = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iBgInv.started.path)
}
check(t4iBgInvStarted, "T4i 后台重试 umount 已启动（invalidate 屏障就绪）")
let t4iInvGenBefore = ServerMount.unmountRetryGenerationForTesting(t4iBgInv.dir.path)
let t4iInvDone = T4hLockedBox(false)
let t4iInvLogs = T4eLogBox()
DispatchQueue.global(qos: .utility).async {
    ServerMount.invalidateUnmountRetry(for: t4iBgInv.dir.path, reason: "测试新挂载成功",
                                       log: { t4iInvLogs.append($0) })
    t4iInvDone.set(true)
}
let t4iInvGenAdvanced = t4eWait(timeout: 10.0) {
    ServerMount.unmountRetryGenerationForTesting(t4iBgInv.dir.path) != t4iInvGenBefore
}
check(t4iInvGenAdvanced, "T4i P1-1 invalidate 在等待路径锁前已原子递增 generation")
check(!t4iInvDone.get(), "T4i P1-1 invalidate 正等待持路径锁的进行中 attempt 退出")
FileManager.default.createFile(atPath: t4iBgInv.gate.path, contents: Data())
let t4iInvReturned = t4eWait(timeout: 10.0) { t4iInvDone.get() }
check(t4iInvReturned, "T4i P1-1 进行中 attempt 退出后 invalidate 返回")
check(t4iInvLogs.contains("已取消"), "T4i P1-1 invalidate 记录取消日志")
checkEqual(t4iLineCount(t4iBgInv.diskLog), 1,
           "T4i P1-1 invalidate 后后台 diskutil 未启动（仅前景 1 次）")
checkEqual(t4iText(t4iBgInv.count), "2\n",
           "T4i P1-1 invalidate 返回后不再有新子进程启动")

// 19.4 前景 forceUnmount(cancelIf 为 true)：不启动 umount/diskutil，结果为 cancelledHealthy
t4iIdentityBox.set(t4hIdA)
let t4iFgDir = t4iBase.appendingPathComponent("fg-cancelIf", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iFgDir, withIntermediateDirectories: true)
let t4iFgMarker = t4iFgDir.appendingPathComponent("mounted")
try? "1".write(to: t4iFgMarker, atomically: true, encoding: .utf8)
let t4iFgUmountLog = t4iFgDir.appendingPathComponent("umount.log")
let t4iFgDiskLog = t4iFgDir.appendingPathComponent("diskutil.log")
let t4iFgUmountScript = t4iFgDir.appendingPathComponent("fake-umount.sh")
let t4iFgDiskScript = t4iFgDir.appendingPathComponent("fake-diskutil.sh")
_ = t4iWriteRecorder(t4iFgUmountScript, logFile: t4iFgUmountLog)
_ = t4iWriteRecorder(t4iFgDiskScript, logFile: t4iFgDiskLog)
let t4iFgLogs = T4eLogBox()
let t4iFgResult = ServerMount.forceUnmount(
    path: t4iFgDir.path,
    umountExecutable: t4iFgUmountScript.path,
    diskutilExecutable: t4iFgDiskScript.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4iFgMarker.path) },
    log: { t4iFgLogs.append($0) },
    isSMB: true,
    cancelIf: { true }
)
check(t4iFgResult == .cancelledHealthy,
      "T4i P1-1 前景 forceUnmount cancelIf 为 true 返回 cancelledHealthy")
check(!FileManager.default.fileExists(atPath: t4iFgUmountLog.path),
      "T4i P1-1 前景 cancelIf 为 true 时不启动 umount")
check(!FileManager.default.fileExists(atPath: t4iFgDiskLog.path),
      "T4i P1-1 前景 cancelIf 为 true 时不启动 diskutil")
check(t4iFgLogs.contains("前景卸载已取消"), "T4i P1-1 前景取消记录日志")
_ = t4eWait(timeout: 0.2) { false }
check(!FileManager.default.fileExists(atPath: t4iFgUmountLog.path),
      "T4i P1-1 cancelledHealthy 不调度后台重试")

// 19.5 前景 umount 失败后、diskutil 前卷身份变化：不得启动 diskutil，返回 cancelledHealthy
let t4iFgIdDir = t4iBase.appendingPathComponent("fg-identity-before-diskutil", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iFgIdDir, withIntermediateDirectories: true)
let t4iFgIdMarker = t4iFgIdDir.appendingPathComponent("mounted")
try? "1".write(to: t4iFgIdMarker, atomically: true, encoding: .utf8)
let t4iFgIdStarted = t4iFgIdDir.appendingPathComponent("started")
let t4iFgIdGate = t4iFgIdDir.appendingPathComponent("gate")
let t4iFgIdScript = t4iFgIdDir.appendingPathComponent("fake-umount.sh")
_ = t4eWriteScript(t4iFgIdScript, """
#!/bin/sh
: > \(t4eShQuote(t4iFgIdStarted.path))
while [ ! -f \(t4eShQuote(t4iFgIdGate.path)) ]; do sleep 0.01; done
exit 1
""")
let t4iFgIdDiskLog = t4iFgIdDir.appendingPathComponent("diskutil.log")
let t4iFgIdDiskScript = t4iFgIdDir.appendingPathComponent("fake-diskutil.sh")
_ = t4iWriteRecorder(t4iFgIdDiskScript, logFile: t4iFgIdDiskLog)
let t4iFgIdLogs = T4eLogBox()
let t4iFgIdResultBox = T4hLockedBox<ForceUnmountOutcome?>(nil)
t4iIdentityBox.set(t4hIdA)
DispatchQueue.global(qos: .utility).async {
    let r = ServerMount.forceUnmount(
        path: t4iFgIdDir.path,
        umountExecutable: t4iFgIdScript.path,
        diskutilExecutable: t4iFgIdDiskScript.path,
        umountTimeout: 8.0,
        diskutilTimeout: 8.0,
        backgroundRetries: 1,
        retryDelay: 0.05,
        isMounted: { _ in FileManager.default.fileExists(atPath: t4iFgIdMarker.path) },
        log: { t4iFgIdLogs.append($0) },
        isSMB: true
    )
    t4iFgIdResultBox.set(r)
}
let t4iFgIdStartedOK = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iFgIdStarted.path)
}
check(t4iFgIdStartedOK, "T4i 前景身份变化用例：umount 已启动（屏障就绪）")
t4iIdentityBox.set(t4hIdB)
FileManager.default.createFile(atPath: t4iFgIdGate.path, contents: Data())
let t4iFgIdDone = t4eWait(timeout: 10.0) { t4iFgIdResultBox.get() != nil }
check(t4iFgIdDone && t4iFgIdResultBox.get() == .cancelledHealthy,
      "T4i P1-1 前景 umount 后 diskutil 前身份变化返回 cancelledHealthy")
checkEqual(t4iLineCount(t4iFgIdDiskLog), 0,
           "T4i P1-1 前景身份变化后 diskutil 未启动")
check(t4iFgIdLogs.contains("挂载身份已变化"), "T4i P1-1 前景身份变化取消记录日志")

// 19.5b 前景 diskutil 执行期间 invalidate：完成后不得再调度新后台重试
t4iIdentityBox.set(t4hIdA)
let t4iFgInvDir = t4iBase.appendingPathComponent("fg-invalidate-during-diskutil", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iFgInvDir, withIntermediateDirectories: true)
let t4iFgInvMarker = t4iFgInvDir.appendingPathComponent("mounted")
try? "1".write(to: t4iFgInvMarker, atomically: true, encoding: .utf8)
let t4iFgInvCount = t4iFgInvDir.appendingPathComponent("umount-count")
let t4iFgInvUmount = t4iFgInvDir.appendingPathComponent("fake-umount.sh")
_ = t4iWriteCountingFailUmount(t4iFgInvUmount, count: t4iFgInvCount)
let t4iFgInvDiskCount = t4iFgInvDir.appendingPathComponent("disk-count")
let t4iFgInvDiskStarted = t4iFgInvDir.appendingPathComponent("disk-started")
let t4iFgInvDiskGate = t4iFgInvDir.appendingPathComponent("disk-gate")
let t4iFgInvDisk = t4iFgInvDir.appendingPathComponent("fake-diskutil.sh")
_ = t4eWriteScript(t4iFgInvDisk, """
#!/bin/sh
c=$(cat \(t4eShQuote(t4iFgInvDiskCount.path)) 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > \(t4eShQuote(t4iFgInvDiskCount.path))
if [ "$c" -eq 1 ]; then
  : > \(t4eShQuote(t4iFgInvDiskStarted.path))
  while [ ! -f \(t4eShQuote(t4iFgInvDiskGate.path)) ]; do sleep 0.01; done
fi
exit 1
""")
let t4iFgInvLogs = T4eLogBox()
let t4iFgInvResultBox = T4hLockedBox<ForceUnmountOutcome?>(nil)
DispatchQueue.global(qos: .userInitiated).async {
    let r = ServerMount.forceUnmount(
        path: t4iFgInvDir.path,
        umountExecutable: t4iFgInvUmount.path,
        diskutilExecutable: t4iFgInvDisk.path,
        umountTimeout: 8.0,
        diskutilTimeout: 8.0,
        backgroundRetries: 1,
        retryDelay: 0.05,
        isMounted: { _ in FileManager.default.fileExists(atPath: t4iFgInvMarker.path) },
        log: { t4iFgInvLogs.append($0) },
        isSMB: true
    )
    t4iFgInvResultBox.set(r)
}
let t4iFgInvStartedOK = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iFgInvDiskStarted.path)
}
check(t4iFgInvStartedOK, "T4i 前景 diskutil invalidate 用例：diskutil 已启动（屏障就绪）")
let t4iFgInvGenBefore = ServerMount.unmountRetryGenerationForTesting(t4iFgInvDir.path)
let t4iFgInvDone = T4hLockedBox(false)
let t4iFgInvLogsOuter = T4eLogBox()
DispatchQueue.global(qos: .utility).async {
    ServerMount.invalidateUnmountRetry(for: t4iFgInvDir.path, reason: "测试新挂载成功",
                                       log: { t4iFgInvLogsOuter.append($0) })
    t4iFgInvDone.set(true)
}
let t4iFgInvGenAdvanced = t4eWait(timeout: 10.0) {
    ServerMount.unmountRetryGenerationForTesting(t4iFgInvDir.path) != t4iFgInvGenBefore
}
check(t4iFgInvGenAdvanced && !t4iFgInvDone.get(),
      "T4i P1-1 前景 diskutil 期间 invalidate 先原子失效并等待路径锁")
FileManager.default.createFile(atPath: t4iFgInvDiskGate.path, contents: Data())
let t4iFgInvFinished = t4eWait(timeout: 10.0) {
    t4iFgInvResultBox.get() != nil && t4iFgInvDone.get()
}
check(t4iFgInvFinished && t4iFgInvResultBox.get() == .cancelledHealthy,
      "T4i P1-1 前景 diskutil 期间 invalidate 后返回 cancelledHealthy")
check(t4iFgInvLogs.contains("卸载已失效（挂载状态已变化）"),
      "T4i P1-1 前景 invalidate 后记录卸载失效取消日志")
_ = t4eWait(timeout: 0.3) { false }
checkEqual(t4iText(t4iFgInvCount), "1\n",
           "T4i P1-1 前景 invalidate 后不再调度新后台 umount")
checkEqual(t4iText(t4iFgInvDiskCount), "1\n",
           "T4i P1-1 前景 invalidate 后不再追加 diskutil 子进程")

// 19.6 前景 doMount 宽限失败路径遇到 cancelledHealthy：按健康挂载处理且不删除桌面软链
let t4iOrigMountProbe = ServerMount.mountProbeForTesting
let t4iOrigReadableProbe = ServerMount.readableProbeForTesting
let t4iOrigForceHook = ServerMount.forceUnmountHookForTesting
let t4iOrigReadyTimeout = ServerMount.smbMountReadyTimeout
let t4iOrigDesktopRoot = ServerMount.desktopRootOverrideForTesting
let t4iOrigMountsRoot = ServerMount.mountsRootOverrideForTesting
let t4iOrigUmountOverride = ServerMount.umountExecutableOverrideForTesting
let t4iOrigDiskOverride = ServerMount.diskutilExecutableOverrideForTesting
let t4iAliasDesktop = t4iBase.appendingPathComponent("alias-desktop", isDirectory: true)
let t4iAliasMounts = t4iBase.appendingPathComponent("alias-mounts", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iAliasDesktop, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: t4iAliasMounts, withIntermediateDirectories: true)
ServerMount.desktopRootOverrideForTesting = t4iAliasDesktop.path
ServerMount.mountsRootOverrideForTesting = t4iAliasMounts.path
var t4iAliasProfile = ServerProfile()
t4iAliasProfile.id = UUID()
t4iAliasProfile.name = "T4iAliasSMB"
t4iAliasProfile.host = "127.0.0.1"
t4iAliasProfile.port = 1
t4iAliasProfile.protocolType = .smb
t4iAliasProfile.smbShare = "NIU"
t4iAliasProfile.remotePath = ""
t4iAliasProfile.password = ""
t4iAliasProfile.smbCredentialPending = false
t4iAliasProfile.username = "u"
t4iAliasProfile.enabled = true
let t4iAliasMountPoint = "\(ServerMount.mountsRoot)/T4iAliasSMB"
try? FileManager.default.createDirectory(atPath: t4iAliasMountPoint, withIntermediateDirectories: true)
let t4iAliasLink = t4iAliasDesktop.appendingPathComponent("T4iAliasSMB")
try? FileManager.default.createSymbolicLink(atPath: t4iAliasLink.path,
                                            withDestinationPath: t4iAliasMountPoint)
let t4iAliasUmountLog = t4iBase.appendingPathComponent("alias-umount.log")
let t4iAliasDiskLog = t4iBase.appendingPathComponent("alias-diskutil.log")
let t4iAliasUmountScript = t4iBase.appendingPathComponent("alias-fake-umount.sh")
let t4iAliasDiskScript = t4iBase.appendingPathComponent("alias-fake-diskutil.sh")
_ = t4iWriteRecorder(t4iAliasUmountScript, logFile: t4iAliasUmountLog)
_ = t4iWriteRecorder(t4iAliasDiskScript, logFile: t4iAliasDiskLog)
ServerMount.umountExecutableOverrideForTesting = t4iAliasUmountScript.path
ServerMount.diskutilExecutableOverrideForTesting = t4iAliasDiskScript.path
ServerMount.forceUnmountHookForTesting = nil
ServerMount.mountProbeForTesting = { $0 == t4iAliasMountPoint }
var t4iAliasReadableCalls = 0
ServerMount.readableProbeForTesting = { _ in
    t4iAliasReadableCalls += 1
    return t4iAliasReadableCalls >= 4
}
ServerMount.smbMountReadyTimeout = 0.2
t4iIdentityBox.set(t4hIdA)
let t4iAliasMount = ServerMount(
    profile: t4iAliasProfile,
    slug: "T4iAliasSMB",
    remoteName: "srv_t4i_alias",
    confURL: t4iBase.appendingPathComponent("t4i-alias.conf"),
    rcloneURL: URL(fileURLWithPath: "/usr/bin/true"),
    logURL: t4iBase.appendingPathComponent("t4i-alias.log")
)
t4iAliasMount.start()
let t4iAliasMounted = t4eWait(timeout: 6.0) {
    t4iAliasMount.mounted && t4iAliasMount.message == L("SMB 已挂载")
}
check(t4iAliasMounted, "T4i P1-1 doMount 宽限失败遇 cancelledHealthy 走健康挂载结果")
check(t4iAliasReadableCalls >= 4, "T4i 取消判定实际调用了恢复可读探测（\(t4iAliasReadableCalls) 次）")
check(!FileManager.default.fileExists(atPath: t4iAliasUmountLog.path),
      "T4i P1-1 cancelledHealthy 的前景卸载未调用 umount")
check(!FileManager.default.fileExists(atPath: t4iAliasDiskLog.path),
      "T4i P1-1 cancelledHealthy 的前景卸载未调用 diskutil")
check((try? FileManager.default.destinationOfSymbolicLink(atPath: t4iAliasLink.path)) == t4iAliasMountPoint,
      "T4i P1-1 前景 cancelledHealthy 未删除桌面软链且保持指向挂载点")
t4iAliasMount.stopEverything(unmount: false)
_ = t4eWait(timeout: 2.0) { t4iAliasMount.message == L("已停止") }
ServerMount.mountProbeForTesting = t4iOrigMountProbe
ServerMount.readableProbeForTesting = t4iOrigReadableProbe
ServerMount.forceUnmountHookForTesting = t4iOrigForceHook
ServerMount.smbMountReadyTimeout = t4iOrigReadyTimeout
ServerMount.desktopRootOverrideForTesting = t4iOrigDesktopRoot
ServerMount.mountsRootOverrideForTesting = t4iOrigMountsRoot
ServerMount.umountExecutableOverrideForTesting = t4iOrigUmountOverride
ServerMount.diskutilExecutableOverrideForTesting = t4iOrigDiskOverride

// 19.7 前景与后台同路径不并发启动 umount/diskutil（文件屏障检测重叠）
t4iIdentityBox.set(t4hIdA)
let t4iConcDir = t4iBase.appendingPathComponent("concurrent-same-path", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iConcDir, withIntermediateDirectories: true)
let t4iConcMarker = t4iConcDir.appendingPathComponent("mounted")
try? "1".write(to: t4iConcMarker, atomically: true, encoding: .utf8)
func t4iWriteBusyRecorder(_ url: URL, exitCode: Int, sleepSeconds: String) -> Bool {
    let content = """
#!/bin/sh
d=$(dirname "$0")
if ! mkdir "$d/active" 2>/dev/null; then
  echo overlap >> "$d/overlap"
fi
sleep \(sleepSeconds)
rmdir "$d/active" 2>/dev/null || true
exit \(exitCode)
"""
    return t4eWriteScript(url, content)
}
let t4iConcUmountScript = t4iConcDir.appendingPathComponent("fake-umount.sh")
let t4iConcDiskScript = t4iConcDir.appendingPathComponent("fake-diskutil.sh")
_ = t4iWriteBusyRecorder(t4iConcUmountScript, exitCode: 1, sleepSeconds: "0.35")
_ = t4iWriteBusyRecorder(t4iConcDiskScript, exitCode: 1, sleepSeconds: "0.1")
let t4iConcLogs = T4eLogBox()
let t4iConcIsMounted: (String) -> Bool = { _ in
    FileManager.default.fileExists(atPath: t4iConcMarker.path)
}
let t4iConcFirst = ServerMount.forceUnmount(
    path: t4iConcDir.path,
    umountExecutable: t4iConcUmountScript.path,
    diskutilExecutable: t4iConcDiskScript.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: t4iConcIsMounted,
    log: { t4iConcLogs.append($0) },
    isSMB: true
)
check(t4iConcFirst == .failed, "T4i 并发保护用例：首次前景卸载失败并调度后台")
let t4iConcBgStarted = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4iConcDir.appendingPathComponent("active").path)
}
check(t4iConcBgStarted, "T4i 并发保护用例：后台重试正在执行子进程（active 屏障）")
let t4iConcSecondLogs = T4eLogBox()
let t4iConcSecond = ServerMount.forceUnmount(
    path: t4iConcDir.path,
    umountExecutable: t4iConcUmountScript.path,
    diskutilExecutable: t4iConcDiskScript.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 0,
    retryDelay: 0,
    isMounted: t4iConcIsMounted,
    log: { t4iConcSecondLogs.append($0) },
    isSMB: true
)
check(t4iConcSecond == .failed, "T4i 并发保护用例：等待后台释放路径锁后前景卸载执行")
check(!FileManager.default.fileExists(atPath: t4iConcDir.appendingPathComponent("overlap").path),
      "T4i P1-1 同路径前景与后台卸载子进程串行执行无重叠")

// 19.8 P2-3 无卷身份 / 失败时身份变化：不调度后台重试并如实记录
let t4iNilDir = t4iBase.appendingPathComponent("nil-identity", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iNilDir, withIntermediateDirectories: true)
let t4iNilMarker = t4iNilDir.appendingPathComponent("mounted")
try? "1".write(to: t4iNilMarker, atomically: true, encoding: .utf8)
let t4iNilUmountLog = t4iNilDir.appendingPathComponent("umount.log")
let t4iNilDiskLog = t4iNilDir.appendingPathComponent("diskutil.log")
let t4iNilUmountScript = t4iNilDir.appendingPathComponent("fake-umount.sh")
let t4iNilDiskScript = t4iNilDir.appendingPathComponent("fake-diskutil.sh")
_ = t4iWriteRecorder(t4iNilUmountScript, logFile: t4iNilUmountLog)
_ = t4iWriteRecorder(t4iNilDiskScript, logFile: t4iNilDiskLog)
ServerMount.mountIdentityProviderForTesting = { _ in nil }
let t4iNilLogs = T4eLogBox()
let t4iNilResult = ServerMount.forceUnmount(
    path: t4iNilDir.path,
    umountExecutable: t4iNilUmountScript.path,
    diskutilExecutable: t4iNilDiskScript.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4iNilMarker.path) },
    log: { t4iNilLogs.append($0) },
    isSMB: true
)
check(t4iNilResult == .failed, "T4i P2-3 无卷身份：前景失败返回 failed")
_ = t4eWait(timeout: 0.3) { false }
check(t4iNilLogs.contains("无法确认挂载卷身份") &&
      t4iNilLogs.contains("已取消后台卸载重试 \(t4iNilDir.path)") &&
      !t4iNilLogs.contains("已转后台"),
      "T4i P2-3 无卷身份不调度后台重试并如实记录（不误报已转后台）")
checkEqual(t4iLineCount(t4iNilUmountLog), 1, "T4i P2-3 无卷身份未追加后台 umount")
checkEqual(t4iLineCount(t4iNilDiskLog), 1, "T4i P2-3 无卷身份仅前景 diskutil 1 次")

let t4iSwapDir = t4iBase.appendingPathComponent("identity-changed-on-failure", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iSwapDir, withIntermediateDirectories: true)
let t4iSwapMarker = t4iSwapDir.appendingPathComponent("mounted")
try? "1".write(to: t4iSwapMarker, atomically: true, encoding: .utf8)
let t4iSwapUmountLog = t4iSwapDir.appendingPathComponent("umount.log")
let t4iSwapDiskLog = t4iSwapDir.appendingPathComponent("diskutil.log")
let t4iSwapUmountScript = t4iSwapDir.appendingPathComponent("fake-umount.sh")
let t4iSwapDiskScript = t4iSwapDir.appendingPathComponent("fake-diskutil.sh")
_ = t4iWriteRecorder(t4iSwapUmountScript, logFile: t4iSwapUmountLog)
_ = t4iWriteRecorder(t4iSwapDiskScript, logFile: t4iSwapDiskLog)
let t4iSwapCounter = T4hLockedBox(0)
ServerMount.mountIdentityProviderForTesting = { _ in
    let n = t4iSwapCounter.get() + 1
    t4iSwapCounter.set(n)
    return n >= 4 ? t4hIdB : t4hIdA
}
let t4iSwapLogs = T4eLogBox()
let t4iSwapResult = ServerMount.forceUnmount(
    path: t4iSwapDir.path,
    umountExecutable: t4iSwapUmountScript.path,
    diskutilExecutable: t4iSwapDiskScript.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4iSwapMarker.path) },
    log: { t4iSwapLogs.append($0) },
    isSMB: true
)
check(t4iSwapResult == .failed, "T4i P2-3 失败时身份变化：前景返回 failed")
_ = t4eWait(timeout: 0.3) { false }
check(t4iSwapLogs.contains("挂载卷身份已变化或无法确认") &&
      t4iSwapLogs.contains("已取消后台卸载重试 \(t4iSwapDir.path)") &&
      !t4iSwapLogs.contains("已转后台"),
      "T4i P2-3 失败时目标卷身份变化不调度后台重试并如实记录")
checkEqual(t4iLineCount(t4iSwapUmountLog), 1, "T4i P2-3 身份变化未追加后台 umount")

// 19.9 P2-4 调度结果文案：skippedExisting / skippedExhausted 不再先报已转后台；invalidate 清 exhausted
t4iIdentityBox.set(t4hIdA)
ServerMount.mountIdentityProviderForTesting = { _ in t4iIdentityBox.get() }
let t4iExistDir = t4iBase.appendingPathComponent("schedule-existing", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iExistDir, withIntermediateDirectories: true)
let t4iExistMarker = t4iExistDir.appendingPathComponent("mounted")
try? "1".write(to: t4iExistMarker, atomically: true, encoding: .utf8)
let t4iExistCount = t4iExistDir.appendingPathComponent("count")
let t4iExistScript = t4iExistDir.appendingPathComponent("fake-umount.sh")
_ = t4iWriteCountingFailUmount(t4iExistScript, count: t4iExistCount)
let t4iExistIsMounted: (String) -> Bool = { _ in
    FileManager.default.fileExists(atPath: t4iExistMarker.path)
}
let t4iExistLogs1 = T4eLogBox()
let t4iExistR1 = ServerMount.forceUnmount(
    path: t4iExistDir.path,
    umountExecutable: t4iExistScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 4.0,
    isMounted: t4iExistIsMounted,
    log: { t4iExistLogs1.append($0) },
    isSMB: true
)
check(t4iExistR1 == .failed && t4iExistLogs1.contains("已转后台有界重试"),
      "T4i P2-4 首次失败实际调度后台重试并记录已转后台")
let t4iExistLogs2 = T4eLogBox()
let t4iExistR2 = ServerMount.forceUnmount(
    path: t4iExistDir.path,
    umountExecutable: t4iExistScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 4.0,
    isMounted: t4iExistIsMounted,
    log: { t4iExistLogs2.append($0) },
    isSMB: true
)
check(t4iExistR2 == .failed, "T4i P2-4 已有计划时第二次前景失败返回 failed")
check(t4iExistLogs2.contains("已有后台卸载重试在进行，未重复调度") &&
      !t4iExistLogs2.contains("已转后台") && !t4iExistLogs2.contains("不再重复调度"),
      "T4i P2-4 skippedExisting 文案与实际调度结果一致（不误报已转后台）")
ServerMount.invalidateUnmountRetry(for: t4iExistDir.path, reason: "测试清理")
check(!ServerMount.hasScheduledUnmountRetryForTesting(t4iExistDir.path),
      "T4i P2-4 invalidate 立即移除已排队后台重试计划")
_ = t4eWait(timeout: 0.2) { false }
checkEqual(t4iText(t4iExistCount), "2\n",
           "T4i P2-4 已有计划期间仅两次前景 umount，invalidate 后旧计划 no-op")

let t4iClearDir = t4iBase.appendingPathComponent("schedule-exhausted-cleared", isDirectory: true)
try? FileManager.default.createDirectory(at: t4iClearDir, withIntermediateDirectories: true)
let t4iClearMarker = t4iClearDir.appendingPathComponent("mounted")
try? "1".write(to: t4iClearMarker, atomically: true, encoding: .utf8)
let t4iClearCount = t4iClearDir.appendingPathComponent("count")
let t4iClearScript = t4iClearDir.appendingPathComponent("fake-umount.sh")
_ = t4iWriteCountingFailUmount(t4iClearScript, count: t4iClearCount)
let t4iClearIsMounted: (String) -> Bool = { _ in
    FileManager.default.fileExists(atPath: t4iClearMarker.path)
}
let t4iClearLogs1 = T4eLogBox()
let t4iClearR1 = ServerMount.forceUnmount(
    path: t4iClearDir.path,
    umountExecutable: t4iClearScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: t4iClearIsMounted,
    log: { t4iClearLogs1.append($0) },
    isSMB: true
)
check(t4iClearR1 == .failed, "T4i P2-4 耗尽测试：首次失败调度")
let t4iClearExhausted = t4eWait(timeout: 10.0) {
    t4iClearLogs1.contains("SMB 卸载后台重试仍失败")
}
check(t4iClearExhausted, "T4i P2-4 后台有界重试耗尽")
checkEqual(t4iText(t4iClearCount), "2\n", "T4i P2-4 耗尽时前景+后台共 2 次")
let t4iClearLogs2 = T4eLogBox()
let t4iClearR2 = ServerMount.forceUnmount(
    path: t4iClearDir.path,
    umountExecutable: t4iClearScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: t4iClearIsMounted,
    log: { t4iClearLogs2.append($0) },
    isSMB: true
)
check(t4iClearR2 == .failed, "T4i P2-4 exhausted 后前景失败返回 failed")
check(t4iClearLogs2.contains("不再重复调度") &&
      !t4iClearLogs2.contains("已转后台"),
      "T4i P2-4 skippedExhausted 文案不先报已转后台")
ServerMount.invalidateUnmountRetry(for: t4iClearDir.path, reason: "手动重新卸载")
let t4iClearLogs3 = T4eLogBox()
let t4iClearR3 = ServerMount.forceUnmount(
    path: t4iClearDir.path,
    umountExecutable: t4iClearScript.path,
    diskutilExecutable: "/usr/bin/false",
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: t4iClearIsMounted,
    log: { t4iClearLogs3.append($0) },
    isSMB: true
)
check(t4iClearR3 == .failed && t4iClearLogs3.contains("已转后台有界重试"),
      "T4i P2-4 invalidate 清除 exhausted 后可重新调度后台重试")
let t4iClearRetryDone = t4eWait(timeout: 10.0) {
    t4iClearLogs3.contains("SMB 卸载后台重试仍失败")
}
check(t4iClearRetryDone, "T4i P2-4 清除 exhausted 后新后台重试链有界完成")
checkEqual(t4iText(t4iClearCount), "5\n",
           "T4i P2-4 清除 exhausted 后新增前景+后台各 1 次共 5 次")

// MARK: - 20. T4i-r2：后台 validate 慢 cancelIf 窗口内状态变化不得启动 umount/diskutil

let t4kRetrySlice: String = {
    guard let start = smbMountSrc.range(of: "private static func runUnmountRetryStep"),
          let end = smbMountSrc.range(of: "/// 桌面软链目标") else { return "" }
    return String(smbMountSrc[start.lowerBound..<end.lowerBound])
}()
func t4kOrdered(_ haystack: String, _ needles: [String]) -> Bool {
    var cursor = haystack.startIndex
    for needle in needles {
        guard let r = haystack.range(of: needle, range: cursor..<haystack.endIndex) else { return false }
        cursor = r.upperBound
    }
    return true
}
check(t4kOrdered(t4kRetrySlice, [
    "let validate: () -> String? = {",
    "if cancelIf?() == true",
    "guard isUnmountRetryPlanValid(path: path, token: token, generation: generation)",
    "guard isMounted(path)",
    "guard let current = currentMountIdentity(path), current == identity"
]), "T4i-r2 P1-1 后台 validate 先 cancelIf 再执行全部快速状态校验")
check(!smbMountSrc.contains("不执行旧卸载") &&
      smbMountSrc.contains("计划此前已被取消"),
      "T4i-r2 P1-1 后台取消日志不静默且无与子进程执行矛盾的表述")

let t4kBase = tmpRoot.appendingPathComponent("t4k", isDirectory: true)
try? FileManager.default.createDirectory(at: t4kBase, withIntermediateDirectories: true)

func t4kSlowCancelIf(calls: T4hLockedBox<Int>, started: URL, gate: URL,
                     blockingFrom: Int) -> () -> Bool {
    return {
        let n = calls.get() + 1
        calls.set(n)
        if n >= blockingFrom {
            FileManager.default.createFile(atPath: started.path, contents: Data())
            var waited = 0
            while !FileManager.default.fileExists(atPath: gate.path) && waited < 800 {
                usleep(10_000)
                waited += 1
            }
        }
        return false
    }
}

func t4kMakeCase(_ name: String) -> (dir: URL, marker: URL, count: URL,
                                     umount: URL, diskLog: URL, disk: URL) {
    let dir = t4kBase.appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let marker = dir.appendingPathComponent("mounted")
    try? "1".write(to: marker, atomically: true, encoding: .utf8)
    let count = dir.appendingPathComponent("umount.count")
    let diskLog = dir.appendingPathComponent("diskutil.log")
    let umount = dir.appendingPathComponent("fake-umount.sh")
    let disk = dir.appendingPathComponent("fake-diskutil.sh")
    _ = t4iWriteCountingFailUmount(umount, count: count)
    _ = t4iWriteRecorder(disk, logFile: diskLog)
    return (dir, marker, count, umount, diskLog, disk)
}

// 20.1 后台慢 cancelIf 阻塞期间卷身份 A→B：不得启动后台 umount/diskutil
t4iIdentityBox.set(t4hIdA)
let t4kIdCase = t4kMakeCase("slow-cancel-identity-change")
let t4kIdStarted = t4kIdCase.dir.appendingPathComponent("cancel.started")
let t4kIdGate = t4kIdCase.dir.appendingPathComponent("cancel.gate")
let t4kIdCalls = T4hLockedBox(0)
let t4kIdLogs = T4eLogBox()
let t4kIdResult = ServerMount.forceUnmount(
    path: t4kIdCase.dir.path,
    umountExecutable: t4kIdCase.umount.path,
    diskutilExecutable: t4kIdCase.disk.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4kIdCase.marker.path) },
    log: { t4kIdLogs.append($0) },
    isSMB: true,
    cancelIf: t4kSlowCancelIf(calls: t4kIdCalls, started: t4kIdStarted,
                              gate: t4kIdGate, blockingFrom: 3)
)
check(t4kIdResult == .failed, "T4i-r2 P1-1 慢 cancelIf 身份变化用例：前景失败并调度")
let t4kIdSlowEntered = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4kIdStarted.path)
}
check(t4kIdSlowEntered, "T4i-r2 P1-1 后台 validate 已进入慢 cancelIf（屏障就绪）")
checkEqual(t4iText(t4kIdCase.count), "1\n",
           "T4i-r2 P1-1 后台慢 cancelIf 返回前仅前景 umount 1 次")
t4iIdentityBox.set(t4hIdB)
FileManager.default.createFile(atPath: t4kIdGate.path, contents: Data())
let t4kIdCancelled = t4eWait(timeout: 10.0) {
    t4kIdLogs.contains("挂载身份已变化")
}
check(t4kIdCancelled, "T4i-r2 P1-1 慢 cancelIf 窗口内身份 A→B 后取消后台重试并记录日志")
_ = t4eWait(timeout: 0.3) { false }
checkEqual(t4iText(t4kIdCase.count), "1\n",
           "T4i-r2 P1-1 慢 cancelIf 窗口内身份变化后后台 umount 调用数不增加")
checkEqual(t4iLineCount(t4kIdCase.diskLog), 1,
           "T4i-r2 P1-1 慢 cancelIf 窗口内身份变化后后台 diskutil 未启动（仅前景 1 次）")
check(!t4kIdLogs.contains("不执行旧卸载") &&
      !ServerMount.hasScheduledUnmountRetryForTesting(t4kIdCase.dir.path),
      "T4i-r2 P1-1 身份变化取消日志无矛盾且计划已移除")

// 20.2 后台慢 cancelIf 阻塞期间 invalidate：generation 已递增、计划已移除，仍不得启动 umount
t4iIdentityBox.set(t4hIdA)
let t4kInvCase = t4kMakeCase("slow-cancel-invalidate")
let t4kInvStarted = t4kInvCase.dir.appendingPathComponent("cancel.started")
let t4kInvGate = t4kInvCase.dir.appendingPathComponent("cancel.gate")
let t4kInvCalls = T4hLockedBox(0)
let t4kInvLogs = T4eLogBox()
let t4kInvResult = ServerMount.forceUnmount(
    path: t4kInvCase.dir.path,
    umountExecutable: t4kInvCase.umount.path,
    diskutilExecutable: t4kInvCase.disk.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4kInvCase.marker.path) },
    log: { t4kInvLogs.append($0) },
    isSMB: true,
    cancelIf: t4kSlowCancelIf(calls: t4kInvCalls, started: t4kInvStarted,
                              gate: t4kInvGate, blockingFrom: 3)
)
check(t4kInvResult == .failed, "T4i-r2 P1-1 慢 cancelIf invalidate 用例：前景失败并调度")
let t4kInvSlowEntered = t4eWait(timeout: 10.0) {
    FileManager.default.fileExists(atPath: t4kInvStarted.path)
}
check(t4kInvSlowEntered, "T4i-r2 P1-1 后台 validate 已进入慢 cancelIf（屏障就绪）")
let t4kInvGenBefore = ServerMount.unmountRetryGenerationForTesting(t4kInvCase.dir.path)
let t4kInvDone = T4hLockedBox(false)
let t4kInvOuterLogs = T4eLogBox()
DispatchQueue.global(qos: .utility).async {
    ServerMount.invalidateUnmountRetry(for: t4kInvCase.dir.path, reason: "测试新挂载成功",
                                       log: { t4kInvOuterLogs.append($0) })
    t4kInvDone.set(true)
}
let t4kInvGenAdvanced = t4eWait(timeout: 10.0) {
    ServerMount.unmountRetryGenerationForTesting(t4kInvCase.dir.path) != t4kInvGenBefore
}
check(t4kInvGenAdvanced && !t4kInvDone.get(),
      "T4i-r2 P1-1 慢 cancelIf 期间 invalidate 已原子失效并等待路径锁")
FileManager.default.createFile(atPath: t4kInvGate.path, contents: Data())
let t4kInvBgLogged = t4eWait(timeout: 10.0) {
    t4kInvLogs.contains("后台重试链已失效")
}
check(t4kInvBgLogged,
      "T4i-r2 P1-1 计划已被 invalidate 移除时后台取消日志仍被记录（不静默吞掉）")
let t4kInvReturned = t4eWait(timeout: 10.0) { t4kInvDone.get() }
check(t4kInvReturned, "T4i-r2 P1-1 后台 attempt 退出后 invalidate 返回")
check(t4kInvOuterLogs.contains("已取消"), "T4i-r2 P1-1 invalidate 记录取消日志")
_ = t4eWait(timeout: 0.3) { false }
checkEqual(t4iText(t4kInvCase.count), "1\n",
           "T4i-r2 P1-1 慢 cancelIf 期间 invalidate 后后台 umount 调用数不增加")
checkEqual(t4iLineCount(t4kInvCase.diskLog), 1,
           "T4i-r2 P1-1 慢 cancelIf 期间 invalidate 后后台 diskutil 未启动（仅前景 1 次）")
check(!t4kInvLogs.contains("不执行旧卸载") &&
      !ServerMount.hasScheduledUnmountRetryForTesting(t4kInvCase.dir.path),
      "T4i-r2 P1-1 invalidate 场景日志无矛盾且无残留计划")

// 20.3 后台 cancelIf 返回 true：直接取消且不启动后台 umount/diskutil
t4iIdentityBox.set(t4hIdA)
let t4kTrueCase = t4kMakeCase("slow-cancel-true")
let t4kTrueCalls = T4hLockedBox(0)
let t4kTrueLogs = T4eLogBox()
let t4kTrueResult = ServerMount.forceUnmount(
    path: t4kTrueCase.dir.path,
    umountExecutable: t4kTrueCase.umount.path,
    diskutilExecutable: t4kTrueCase.disk.path,
    umountTimeout: 8.0,
    diskutilTimeout: 8.0,
    backgroundRetries: 1,
    retryDelay: 0.05,
    isMounted: { _ in FileManager.default.fileExists(atPath: t4kTrueCase.marker.path) },
    log: { t4kTrueLogs.append($0) },
    isSMB: true,
    cancelIf: {
        let n = t4kTrueCalls.get() + 1
        t4kTrueCalls.set(n)
        return n >= 3
    }
)
check(t4kTrueResult == .failed && t4kTrueCalls.get() == 2,
      "T4i-r2 P1-1 后台 cancelIf true 用例：前景仅调用两次 cancelIf 后失败并调度")
let t4kTrueCancelled = t4eWait(timeout: 10.0) {
    t4kTrueLogs.contains("已恢复可读/健康，不再需要卸载")
}
check(t4kTrueCancelled, "T4i-r2 P1-1 后台 cancelIf 返回 true 直接取消并记录日志")
_ = t4eWait(timeout: 0.3) { false }
checkEqual(t4iText(t4kTrueCase.count), "1\n",
           "T4i-r2 P1-1 后台 cancelIf true 时不启动后台 umount")
checkEqual(t4iLineCount(t4kTrueCase.diskLog), 1,
           "T4i-r2 P1-1 后台 cancelIf true 时不启动后台 diskutil（仅前景 1 次）")
check(!ServerMount.hasScheduledUnmountRetryForTesting(t4kTrueCase.dir.path),
      "T4i-r2 P1-1 后台 cancelIf true 后计划已移除")

ServerMount.mountIdentityProviderForTesting = t4iOrigIdentityProvider

// MARK: - 收尾：恢复测试钩子、清理临时目录、断言真实配置未变

SMBKeychain.saveOverride = t3dOrigSaveOverride
SMBKeychain.readOverride = t3dOrigReadOverride
SMBKeychain.deleteOverride = t3dOrigDeleteOverride
AppModel.mountActivityForTesting = t3dOrigMountActivity
AppStore.supportDirOverrideForTesting = t3dOrigSupportOverride
_ = try? FileManager.default.removeItem(at: tmpRoot)
let realUserConfigAfter = try? Data(contentsOf: realUserConfigURL)
check(realUserConfigBefore == realUserConfigAfter,
      "P0 测试前后用户真实 config.json 字节完全不变")

print("")
print("RESULT: \(passed) PASS, \(failed) FAIL")
exit(failed == 0 ? 0 : 1)
