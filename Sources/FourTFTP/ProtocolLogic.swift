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
        case .empty: return "SMB 共享名不能为空，请点击「发现共享」自动获取，或手填 NAS 上设置的共享名（例如 NIU）"
        case .looksLikeIP: return "共享名不能是 IP 地址，请点击「发现共享」自动获取，地址请填在「地址」栏"
        case .illegalChars: return "共享名含非法字符（如 / \\ @ : 或 $），请只使用字母、数字、空格、._-() 或中文"
        }
    }
}

/// SMB 共享名自动发现失败原因（驱动三语可操作提示）
enum SMBShareDiscoveryIssue: String, Equatable {
    case invalidHost
    case timedOut
    case authRequired
    case noDiskShares
    case commandFailed

    var messageKey: String {
        switch self {
        case .invalidHost: return "自动发现共享失败：请先填写有效的 NAS 地址与端口"
        case .timedOut: return "自动发现共享超时：检查网络、NAS 的 SMB 开关与端口，或手填共享名"
        case .authRequired: return "自动发现共享被拒绝：NAS 关闭了 guest 匿名枚举，请在下方手填共享名或开启 guest 访问"
        case .noDiskShares: return "自动发现共享：NAS 未返回可用的磁盘共享，请检查 NAS 共享设置或手填共享名"
        case .commandFailed: return "自动发现共享失败：无法调用 smbutil，请检查系统工具或手填共享名"
        }
    }
}

/// 钥匙串读取结果对应的凭据处理决定
enum SMBCredentialDecision: Equatable {
    case usePassword(String)
    case useGuest
    case readFailed
}

/// SMB 周期检查的自动重挂决策
enum SMBTickDecision: Equatable {
    case healthyMounted
    case remount
    case transportFailed
}

/// mount_smbfs 退出后的判定：退出码 0 但卷尚未就绪时属于“待确认”，不得误报为 mount_smbfs 失败。
enum SMBPostMountOutcome: Equatable {
    case mounted
    case pendingAfterSuccess
    case failed
}

/// 连接测试对共享名的处理决定
enum SMBTestShareResolution: Equatable {
    case verified(selected: String, autoSelected: Bool)
    case needsAuthProbe(selected: String)
    case failed(messageKey: String)
}

/// 保存前的异步发现计划
enum SMBSavePlan: Equatable {
    case persistImmediately
    case discoverInBackground(host: String, port: Int)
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

    // MARK: - SMB 共享名自动发现（smbutil view -N //guest@host）

    /// 构造匿名枚举共享的 smbutil 参数：绝不拼接密码，也不传用户名表单里的凭据。
    /// 必须带 `guest` 用户名；不带用户名的 `smbutil view -N //host` 会直接报 Authentication error。
    /// 非 445 端口写在服务器段 `host:port`，与 smbfsMountSource 一致。
    /// host 采用严格允许清单：合法 IPv4/IPv6 字面量或 RFC 风格主机名，拒绝空白、斜杠、@、分号等。
    static func smbutilViewArguments(host: String, port: Int) -> [String]? {
        guard let cleanHost = validatedHost(host) else { return nil }
        let hostPart = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        let hostPort = (port > 0 && port != 445) ? "\(hostPart):\(port)" : hostPart
        return ["view", "-N", "-f", "//guest@\(hostPort)"]
    }

    /// 校验主机参数并返回去掉首尾空白/方括号的规范值。
    /// 只接受 IPv4/IPv6 字面量或由字母、数字、连字符组成的点分主机名标签。
    static func validatedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var candidate = trimmed
        if candidate.hasPrefix("[") && candidate.hasSuffix("]") {
            candidate = String(candidate.dropFirst().dropLast())
        }
        guard !candidate.isEmpty else { return nil }
        if isIPAddress(candidate) { return candidate }
        guard candidate.count <= 253, !candidate.hasPrefix("."), !candidate.hasSuffix(".") else {
            return nil
        }
        let labels = candidate.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for labelSlice in labels {
            let label = String(labelSlice)
            guard !label.isEmpty, label.count <= 63 else { return nil }
            guard label.first != "-", label.last != "-" else { return nil }
            let valid = label.unicodeScalars.allSatisfy { s in
                (s.value >= 48 && s.value <= 57) || // 0-9
                (s.value >= 65 && s.value <= 90) || // A-Z
                (s.value >= 97 && s.value <= 122) || // a-z
                s.value == 45 // '-'
            }
            guard valid else { return nil }
        }
        return candidate
    }

    private static let smbShareTypeTokens: Set<String> = ["Disk", "Pipe", "Print", "Comm", "IPC"]

    /// 解析 `smbutil view -N` 的输出，只保留 Disk 类型共享。
    /// 输出格式：固定列宽表格，表头 Type 从 UTF-8 字节偏移 N 开始（真实输出为 48），
    /// 中文共享名按 UTF-8 字节宽度补空格，因此按字节列切片读取 Share / Type，
    /// 保留共享名内部多个空格，不再 token 拼接合并空格，也不会把以 Disk 开头的共享名过滤掉。
    /// 过滤 IPC$、打印/管道共享、隐藏管理共享（$ 结尾）与非 Disk 类型；保留中文等非 ASCII 共享名。
    static func parseSMBShareList(_ output: String) -> [String] {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        var typeColumn: Int?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Share"), trimmed.contains("Type"),
               let range = line.range(of: "Type") {
                typeColumn = line.utf8.distance(from: line.utf8.startIndex, to: range.lowerBound)
                break
            }
        }
        var result: [String] = []
        var seen = Set<String>()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("---") { continue }
            if trimmed.hasSuffix("shares listed") { continue }
            if trimmed.hasPrefix("Share") && trimmed.contains("Type") { continue }
            guard let row = splitSMBShareRow(line, typeColumn: typeColumn) else { continue }
            guard row.type == "Disk" else { continue }
            let name = row.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.hasSuffix("$"), validateSMBShare(name) == nil else { continue }
            let key = name.lowercased()
            if seen.insert(key).inserted { result.append(name) }
        }
        return result
    }

    private static func splitSMBShareRow(_ line: String, typeColumn: Int?) -> (name: String, type: String)? {
        // 1) 表头固定列宽：按 UTF-8 字节偏移切分 Share / Type，完整保留共享名内部空格
        if let col = typeColumn {
            let bytes = Array(line.utf8)
            if bytes.count > col {
                let share = String(decoding: bytes[..<col], as: UTF8.self)
                let tail = String(decoding: bytes[col...], as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                guard let type = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
                      smbShareTypeTokens.contains(String(type)) else {
                    return splitSMBShareRowByColumns(line)
                }
                return (share, String(type))
            }
        }
        return splitSMBShareRowByColumns(line)
    }

    /// 无表头或短行兜底：先按 Tab / 连续 2+ 空格切列（保留共享名内单个空格），
    /// 再退回 token 扫描并选择第一个位于共享名之后的已知 Type token。
    private static func splitSMBShareRowByColumns(_ line: String) -> (name: String, type: String)? {
        let columns = splitOnWideGaps(line)
        if columns.count >= 2, smbShareTypeTokens.contains(columns[1]) {
            return (columns[0], columns[1])
        }
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count >= 2 else { return nil }
        let typeIndices = fields.indices.filter { $0 > 0 && smbShareTypeTokens.contains(fields[$0]) }
        guard let typeIdx = typeIndices.first else { return nil }
        return (fields[..<typeIdx].joined(separator: " "), fields[typeIdx])
    }

    private static func splitOnWideGaps(_ line: String) -> [String] {
        var columns: [String] = []
        var current = ""
        var spaces = 0
        func flush() {
            let t = current.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { columns.append(t) }
            current = ""
        }
        for ch in line {
            if ch == "\t" {
                flush()
                spaces = 0
            } else if ch == " " {
                spaces += 1
                if spaces == 1 {
                    current.append(ch)
                } else if spaces == 2 {
                    if current.hasSuffix(" ") { current.removeLast() }
                    flush()
                }
            } else {
                spaces = 0
                current.append(ch)
            }
        }
        flush()
        return columns
    }

    // MARK: - SMB 凭据读取判定 / 自动重挂 / 连接测试与保存决策

    /// 钥匙串读取结果到挂载/测试行为的统一判定：
    /// `notFound` 才是“未设置密码”可走 guest；`failed` 必须报错，绝不静默降级 guest。
    /// `credentialPending` 表示用户曾提供密码但尚未成功写入钥匙串：此时 notFound 是写入失败或
    /// 配置残留，不得当作“无密码”静默 guest 挂载。
    static func credentialDecision(from result: SMBKeychainReadResult,
                                   credentialPending: Bool = false) -> SMBCredentialDecision {
        switch result {
        case .found(let password):
            return password.isEmpty ? .useGuest : .usePassword(password)
        case .notFound:
            return credentialPending ? .readFailed : .useGuest
        case .failed:
            return .readFailed
        }
    }

    /// SMB tick 的自动重挂决策：只要服务器可达且传输就绪，未挂载或挂载不可读都应自动重挂。
    static func smbTickDecision(isMounted: Bool, isReadable: Bool, transportReady: Bool) -> SMBTickDecision {
        guard transportReady else { return .transportFailed }
        if isMounted && isReadable { return .healthyMounted }
        return .remount
    }

    /// mount_smbfs 退出后判定：仅退出码 0 才可能成功；退出码 0 但尚未就绪视为待周期确认。
    /// 非 0 退出码即使挂载点恰好可读也判定失败，避免把遗留/他处挂载误报为本次挂载成功。
    static func smbPostMountOutcome(exitStatus: Int32, ready: Bool) -> SMBPostMountOutcome {
        guard exitStatus == 0 else { return .failed }
        return ready ? .mounted : .pendingAfterSuccess
    }

    /// 连接测试的共享名解析：区分自动发现成功、手填共享不在列表需认证探测、以及未验证失败。
    static func resolveSMBTestShare(
        manualShare: String,
        discoveredShares: [String],
        discoveryIssue: SMBShareDiscoveryIssue?,
        hasPassword: Bool
    ) -> SMBTestShareResolution {
        let manual = manualShare.trimmingCharacters(in: .whitespacesAndNewlines)
        if let issue = discoveryIssue {
            if (issue == .authRequired || issue == .noDiskShares) && !manual.isEmpty && hasPassword {
                return .needsAuthProbe(selected: manual)
            }
            return .failed(messageKey: issue.messageKey)
        }
        if manual.isEmpty {
            if let first = discoveredShares.first {
                return .verified(selected: first, autoSelected: true)
            }
            return .failed(messageKey: SMBShareDiscoveryIssue.noDiskShares.messageKey)
        }
        if let canonical = discoveredShares.first(where: { $0.caseInsensitiveCompare(manual) == .orderedSame }) {
            return .verified(selected: canonical, autoSelected: false)
        }
        if hasPassword {
            return .needsAuthProbe(selected: manual)
        }
        return .failed(messageKey: "SMB 共享名不在自动发现列表中：请从下拉列表选择，或填写密码后测试")
    }

    /// 认证挂载探测结果的用户文案：成功才用绿色 ✓，失败必须用 ✗ 引导修正。
    static func smbAuthTestMessage(mounted: Bool, failureKey: String) -> String {
        if mounted { return L("✓ 端口与共享可达；认证挂载成功") }
        return "✗ " + L(failureKey)
    }

    /// 测试连接按钮是否可用：SMB 共享名为空也允许测试，以便触发自动发现。
    static func canTestConnection(proto: ServerProtocol, host: String, port: Int, share: String) -> Bool {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              port > 0, port < 65536 else { return false }
        switch proto {
        case .sftp: return true
        case .smb:
            let issue = validateSMBShare(share)
            return issue == nil || issue == .empty
        }
    }

    /// 保存计划：SMB 共享名为空时先异步发现，不在主线程同步阻塞 8 秒。
    static func smbSavePlan(for profile: ServerProfile) -> SMBSavePlan {
        if profile.protocolType == .smb && validateSMBShare(profile.smbShare) == .empty {
            return .discoverInBackground(host: profile.host, port: profile.port)
        }
        return .persistImmediately
    }

    /// 把 smbutil 的退出状态/超时/输出归类为三语可操作错误
    static func smbShareDiscoveryIssue(timedOut: Bool, status: Int32, output: String) -> SMBShareDiscoveryIssue? {
        if timedOut { return .timedOut }
        let text = output.lowercased()
        if text.contains("authentication error") || text.contains("authentication") || text.contains("logon failure")
            || text.contains("access denied") || text.contains("permission denied") {
            return .authRequired
        }
        if status != 0 {
            if text.contains("timed out") || text.contains("timeout") { return .timedOut }
            return .commandFailed
        }
        if parseSMBShareList(output).isEmpty { return .noDiskShares }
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
