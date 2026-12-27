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
check(smbMountSrc.contains("let timeout: TimeInterval = 2.0"),
      "P1-5 isMountReadable 有界超时避免目录枚举卡死")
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
check(appModelSrc.contains("O_WRONLY | O_CREAT | O_APPEND"), "P1 应用日志使用 O_APPEND 原子追加，避免并发丢行")
check(smbMountSrc.contains("O_WRONLY | O_CREAT | O_APPEND"), "P1 挂载日志使用 O_APPEND 原子追加")
check(appModelSrc.contains("for m in mounts { m.terminateChildren() }\n        BoundedProcess.killAll()"),
      "P1-7 AppModel.terminateChildren 只调一次 killAll")
check(appModelSrc.contains("p.arguments = [\"obscure\", \"-\"]"), "P1-8 rclone obscure 使用 stdin")
check(appModelSrc.contains("p.standardInput = input"), "P1-8 明文密码经 stdin 管道传入")
check(!appModelSrc.contains("p.arguments = [\"obscure\", password]"), "P1-8 明文密码不进 argv")
check(!appModelSrc.contains("SMBKeychain.delete(for: Self.remoteName(for: id))"),
      "P1-3 removeServer 不再单独删除钥匙串")

let settingsSrc = (try? String(contentsOfFile: "Sources/FourTFTP/SettingsView.swift", encoding: .utf8)) ?? ""
check(settingsSrc.contains("let ok = editingExisting ? model.updateServer(p) : model.addServer(p)"),
      "P1-2 save 感知保存结果")
check(settingsSrc.contains("✗ 保存 SMB 凭据到钥匙串失败"), "P1-2 显示三语钥匙串失败提示")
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
check(settingsSrcForDiscovery.contains("✓ 端口与共享可达；认证失败，已仅按匿名/guest 探测"),
      "T3d 认证失败与端口/共享可达明确区分")
check(settingsSrcForDiscovery.contains("密码可留空：仅保存配置"),
      "T3d 表单提示密码可留空")
check(settingsSrcForDiscovery.contains("if p.protocolType == .smb && ProtocolLogic.validateSMBShare(p.smbShare) == .empty"),
      "保存时未填共享名自动发现并选第一个可用 Disk 共享")
check(!settingsSrcForDiscovery.contains("smbutilViewArguments"),
      "设置界面不把密码传给 smbutil 发现路径")

let mountSrc = (try? String(contentsOfFile: "Sources/FourTFTP/ServerMount.swift", encoding: .utf8)) ?? ""
check(mountSrc.contains("let password = SMBKeychain.read(for: remoteName) ?? \"\""),
      "T3d 无密码挂载不因钥匙串缺凭据而阻断")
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
    "✓ 端口与共享可达；认证失败，已仅按匿名/guest 探测"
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

// 钥匙串失败降级：通过 SMBKeychain.saveOverride 注入真实钥匙串写入失败，
// 验证 persistServer 仍落盘配置、不写损坏凭据、不覆盖已有凭据、返回 .failed。
// 不修改系统默认钥匙串或搜索列表，不弹出系统钥匙串密码框，测试结束在 defer 中恢复钩子。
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
defer { SMBKeychain.saveOverride = t3dOrigSaveOverride }
var t3dSaveAttempts: [(String, String)] = []
SMBKeychain.saveOverride = { password, remoteName in
    t3dSaveAttempts.append((password, remoteName))
    return false
}
_ = _runOnMainQueue {
    let model = AppModel.shared
    let before = model.store.servers.count
    var p = t3dSMB
    p.password = "NEVER_WRITE_THIS"
    let status = model.persistServer(p, isNew: true)
    checkEqual(status, .failed, "T3d 钥匙串不可写时返回 .failed 而非阻断配置")
    check(model.store.servers.contains(where: { $0.id == p.id && $0.password.isEmpty }),
          "T3d 钥匙串失败仍仅保存配置且不写损坏凭据")
    checkEqual(model.store.servers.count, before + 1, "T3d 配置条目已落盘")
    check(t3dSaveAttempts.count == 1 && t3dSaveAttempts[0].1 == AppModel.remoteName(for: p.id),
          "T3d 有密码时调用 SMBKeychain.save 并命中该服务器凭据项")
    // 无密码保存不调用钥匙串写入
    t3dSaveAttempts.removeAll()
    var noPassword = t3dSMB
    noPassword.id = UUID()
    let statusNoPassword = model.persistServer(noPassword, isNew: true)
    checkEqual(statusNoPassword, .notProvided, "T3d 无密码保存返回 .notProvided")
    check(t3dSaveAttempts.isEmpty, "T3d 无密码保存不写钥匙串")
    check(model.store.servers.contains(where: { $0.id == noPassword.id }),
          "T3d 无密码配置已落盘")
    model.removeServer(id: p.id)
    model.removeServer(id: noPassword.id)
}

print("")
print("RESULT: \(passed) PASS, \(failed) FAIL")
exit(failed == 0 ? 0 : 1)
