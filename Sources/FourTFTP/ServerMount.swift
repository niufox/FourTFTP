import Foundation
import AppKit

/// 一台服务器对应一个实例：
/// - SFTP：rclone WebDAV 守护 + /sbin/mount_webdav 挂到 ~/Mounts/<slug>
/// - SMB：macOS 原生 /sbin/mount_smbfs 挂到 ~/Mounts/<slug>，凭据存钥匙串，隔离 HOME 的 nsmb.conf 传参数
final class ServerMount: ObservableObject, Identifiable {

    let id: UUID

    @Published private(set) var profile: ServerProfile
    @Published private(set) var slug: String
    @Published private(set) var serverOK = false
    @Published private(set) var localOK = false
    @Published private(set) var mounted = false
    @Published private(set) var message = L("待启动")

    private let queue: DispatchQueue
    private let remoteName: String
    private let confURL: URL
    private let rcloneURL: URL
    private let logURL: URL
    /// 隔离 HOME 根目录：只含 Library/Preferences/nsmb.conf（无密码），给 SMBClient 读取
    private let smbHomeURL: URL
    private let smbRcURL: URL

    private var rcloneProc: Process?
    private var checking = false
    private var offlineTicks = 0
    private var tickCount = 0
    private var lastStateKey = ""
    private var started = false
    private var daemonStdout: FileHandle?

    init(profile: ServerProfile, slug: String, remoteName: String,
         confURL: URL, rcloneURL: URL, logURL: URL) {
        self.id = profile.id
        self.profile = profile
        self.slug = slug
        self.remoteName = remoteName
        self.confURL = confURL
        self.rcloneURL = rcloneURL
        self.logURL = logURL
        let home = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/4T FTP/smb-home-\(remoteName)", isDirectory: true)
        self.smbHomeURL = home
        self.smbRcURL = home.appendingPathComponent("Library/Preferences/nsmb.conf")
        self.queue = DispatchQueue(label: "com.fourtftp.\(profile.id.uuidString.prefix(8))", qos: .utility)
    }

    // MARK: - 派生属性

    /// 所有卷统一挂在 ~/Mounts 下（普通用户有写权限，挂载不需要 root）
    static var mountsRoot: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Mounts").path
    }

    static let expectedFSTypes: Set<String> = ["webdav", "smbfs"]

    var isSMB: Bool { profile.protocolType == .smb }
    var mountPoint: String { "\(Self.mountsRoot)/\(slug)" }
    /// 本机回环上的 WebDAV 地址，仅 SFTP 使用
    var mountURLString: String { "http://127.0.0.1:\(profile.webdavPort)/" }
    var remoteSpec: String {
        ProtocolLogic.remoteSpec(
            remoteName: remoteName,
            proto: profile.protocolType,
            share: profile.smbShare,
            remotePath: profile.remotePath
        )
    }

    var menuIcon: String {
        if !profile.enabled { return "externaldrive.badge.minus" }
        if mounted { return "externaldrive.connected.to.line.below" }
        if !serverOK { return "externaldrive.badge.questionmark" }
        return "externaldrive.badge.xmark"
    }

    var statusShort: String {
        if !profile.enabled { return L("已停用") }
        if mounted && serverOK { return L("已挂载") }
        if !serverOK { return L("离线") }
        if localOK { return L("服务就绪") }
        return L("未挂载")
    }

    /// 桌面快捷方式指向挂载点，用户看到的是自己起的名字
    var desktopAlias: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/\(profile.displayName)")
    }

    // MARK: - 生命周期

    func start() {
        guard profile.enabled, profile.isValid else {
            publish {
                self.message = self.profile.enabled
                    ? L(Self.validationIssue(for: self.profile)?.messageKey ?? "配置不完整")
                    : L("已停用")
            }
            return
        }
        started = true
        queue.async { [weak self] in
            guard let self = self else { return }
            self.prepareTransport()
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.serverOK = self.probeServer()
                self.localOK = ok
                if ok {
                    self.message = L(self.isSMB ? "SMB 已挂载" : "已挂载")
                } else if !self.serverOK {
                    self.message = L(self.isSMB ? "SMB 服务未就绪：检查 NAS 的 SMB 开关与 445 端口"
                                                : "SFTP 服务未就绪：检查网络与服务器 SSH 端口")
                } else {
                    self.message = L(self.isSMB ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                                : "SFTP 挂载失败：检查远端目录与账号密码")
                }
            }
        }
    }

    func stopEverything(unmount: Bool = true) {
        started = false
        queue.async { [weak self] in
            guard let self = self else { return }
            if unmount { self.performUmount() }
            self.stopDaemon()
            self.removeDesktopAlias()
            self.publish { self.mounted = false; self.localOK = false; self.message = L("已停止") }
        }
    }

    /// 退出时快速收尾，不阻塞主线程
    func terminateChildren() {
        rcloneProc?.terminate()
        BoundedProcess.killAll()
    }

    /// 阻塞式收尾：卸载 → 停服务 → 清别名（删除服务器时用，勿在主线程调用）
    func shutdownSync() {
        started = false
        queue.sync {
            self.performUmount()
            self.stopDaemon()
            self.removeDesktopAlias()
            if self.isSMB {
                SMBKeychain.delete(for: self.remoteName)
                Self.removeSMBHome(self.smbHomeURL)
            }
        }
        publish { self.mounted = false; self.localOK = false; self.message = L("已停止") }
    }

    /// 配置变更后重启这一台
    func apply(profile new: ServerProfile, slug newSlug: String) {
        let oldName = profile.displayName
        let oldSlug = slug
        let switchedFromSMB = isSMB && new.protocolType != .smb
        queue.async { [weak self] in
            guard let self = self else { return }
            self.performUmount()
            self.stopDaemon()
            self.publish {
                self.profile = new
                self.slug = newSlug
                self.message = L("配置已更新，正在重连…")
            }
            if oldName != new.displayName {
                let old = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Desktop/\(oldName)")
                Self.removeAlias(at: old)
            }
            if oldSlug != newSlug {
                Self.forceUnmount(path: "\(Self.mountsRoot)/\(oldSlug)")
            }
            if switchedFromSMB {
                SMBKeychain.delete(for: self.remoteName)
                Self.removeSMBHome(self.smbHomeURL)
            }
            self.offlineTicks = 0
            self.lastStateKey = ""
            if new.enabled {
                self.started = true
                self.prepareTransport()
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.serverOK = self.probeServer()
                    self.localOK = ok
                    self.message = ok
                        ? L(new.protocolType == .smb ? "SMB 已挂载" : "配置已生效，已挂载")
                        : L(new.protocolType == .smb ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                                    : "配置已生效，等待挂载")
                }
            } else {
                self.publish { self.mounted = false; self.localOK = false; self.message = L("已停用") }
            }
        }
    }

    // MARK: - 周期检查

    func tick() {
        guard profile.enabled, profile.isValid else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.checking { return }
            self.checking = true
            defer { self.checking = false }
            self.tickCount += 1

            let srv = self.probeServer()
            let isMounted = self.isVolumeMounted()
            self.logState("srv=\(srv) mounted=\(isMounted)")

            if !srv {
                self.offlineTicks += 1
                self.publish {
                    self.serverOK = false
                    self.mounted = isMounted
                    self.message = LF("服务器不可达（第 %d 次）", self.offlineTicks)
                }
                if self.offlineTicks >= 6 && isMounted {
                    self.performUmount()
                    self.publish {
                        self.mounted = false
                        self.localOK = false
                        self.message = L("断网超 2 分钟，已卸载避免卡死")
                    }
                    self.offlineTicks = 0
                }
                return
            }
            self.offlineTicks = 0
            self.publish { self.serverOK = true }

            var local = self.isServiceHealthy()
            if !local {
                self.startTransport()
                local = self.waitForService(timeout: 6)
            }
            self.publish { self.localOK = local }

            if local {
                if !isMounted {
                    let ok = self.doMount()
                    self.publish {
                        self.mounted = ok
                        self.message = ok
                            ? L(self.isSMB ? "SMB 已自动挂载" : "已自动挂载")
                            : L(self.isSMB ? "SMB 未挂载，正在等待重试"
                                           : "自动挂载失败")
                    }
                } else {
                    self.publish {
                        self.mounted = true
                        self.message = L("正常")
                    }
                }
            } else {
                // 服务不健康时如实反映状态，不把 TCP 可达冒充为挂载成功
                if isMounted {
                    self.performUmount()
                }
                self.publish {
                    self.mounted = false
                    self.message = L(self.isSMB ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                                : "SFTP 服务未就绪：检查网络与服务器 SSH 端口")
                }
            }

            if !self.isSMB && self.tickCount % 15 == 0 { self.cleanupJunk() }
        }
    }

    // MARK: - 手动操作

    func reconnect() {
        guard profile.enabled else { return }
        publish { self.message = L("正在重连…") }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopDaemon()
            Thread.sleep(forTimeInterval: 0.4)
            self.performUmount()
            Thread.sleep(forTimeInterval: 0.4)
            self.prepareTransport()
            _ = self.waitForService(timeout: 6)
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.localOK = ok
                self.serverOK = self.probeServer()
                self.message = ok
                    ? L(self.isSMB ? "SMB 重连完成" : "重连完成")
                    : L(self.isSMB ? "SMB 重连失败" : "重连失败")
            }
        }
    }

    func toggleMount() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isVolumeMounted() {
                self.performUmount()
                self.publish { self.mounted = false; self.localOK = false; self.message = L("已卸载") }
            } else {
                self.prepareTransport()
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.localOK = ok
                    self.message = ok
                        ? L(self.isSMB ? "SMB 已挂载" : "已挂载")
                        : L(self.isSMB ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                       : "挂载失败")
                }
            }
        }
    }

    func openVolume() {
        if isVolumeMounted() {
            NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint))
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    // MARK: - 传输层准备（SMB: 钥匙串 + nsmb.conf；SFTP: rclone 守护）

    private func prepareTransport() {
        if isSMB {
            writeSMBRcfile()
        } else {
            startDaemon()
        }
    }

    private func startTransport() {
        if isSMB {
            writeSMBRcfile()
        } else {
            startDaemon()
        }
    }

    private func writeSMBRcfile() {
        let fm = FileManager.default
        let prefs = smbRcURL.deletingLastPathComponent()
        try? fm.createDirectory(at: prefs, withIntermediateDirectories: true)
        let content = ProtocolLogic.smbfsRcfile(host: profile.host, port: profile.port)
        do {
            try content.write(to: smbRcURL, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: smbRcURL.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: smbHomeURL.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: prefs.path)
        } catch {
            appendLog("写 nsmb.conf 失败: \(error)")
        }
    }

    /// SMB 真实健康检查：挂载点存在且为 smbfs，并且能枚举目录项（不使用 TCP 探活冒充）。
    /// SFTP 真实健康检查：rclone 守护进程在跑 + 回环端口可读 + 挂载点是 webdav。
    private func isServiceHealthy() -> Bool {
        if isSMB {
            return isVolumeMounted() && isMountReadable()
        }
        return isDaemonUp() && isVolumeMounted()
    }

    private func waitForService(timeout: TimeInterval) -> Bool {
        if isSMB { return isServiceHealthy() }
        return waitDaemon(timeout: timeout)
    }

    // MARK: - rclone 守护进程（仅 SFTP）

    private func startDaemon() {
        if let d = rcloneProc, d.isRunning { return }
        let p = Process()
        p.executableURL = rcloneURL
        p.arguments = ProtocolLogic.daemonArguments(
            remoteSpec: remoteSpec,
            proto: .sftp,
            confPath: confURL.path,
            webdavPort: profile.webdavPort
        )
        p.environment = BoundedProcess.cleanEnvironment()

        let fh = try? FileHandle(forWritingTo: logURL)
        if let fh = fh {
            fh.seekToEndOfFile()
            p.standardOutput = fh
            p.standardError = fh
        }
        do {
            try p.run()
            rcloneProc = p
            daemonStdout = fh
            appendLog("rclone 启动 pid=\(p.processIdentifier) port=\(profile.webdavPort)")
        } catch {
            try? fh?.close()
            appendLog("rclone 启动失败: \(error)")
            publish { self.message = L("本地服务启动失败") }
        }
    }

    private func stopDaemon() {
        if let d = rcloneProc, d.isRunning {
            d.terminate()
            _ = BoundedProcess.waitForExit(d, timeout: 5)
        }
        try? daemonStdout?.close()
        daemonStdout = nil
        rcloneProc = nil
    }

    private func isDaemonUp() -> Bool {
        probeTCP("127.0.0.1", UInt16(profile.webdavPort), timeout: 1.5)
    }

    /// 等本地 WebDAV 端口就绪（rclone 首次连接远端需要握手时间）
    private func waitDaemon(timeout: TimeInterval) -> Bool {
        if isDaemonUp() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.4)
            if isDaemonUp() { return true }
        }
        return false
    }

    // MARK: - 挂载 / 卸载

    /// 检查真实挂载点是否是受支持的文件系统
    private func isVolumeMounted() -> Bool {
        var fs = statfs()
        if statfs(mountPoint, &fs) != 0 { return false }
        let type = withUnsafeBytes(of: fs.f_fstypename) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return Self.expectedFSTypes.contains(type)
    }

    /// 真实可读性检查：SMB 挂载点必须能打开并枚举目录，拒绝把卡死的挂载当成正常
    private func isMountReadable() -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: mountPoint) else {
            return false
        }
        return !items.isEmpty || FileManager.default.isReadableFile(atPath: mountPoint)
    }

    @discardableResult
    private func doMount() -> Bool {
        if isVolumeMounted() {
            makeDesktopAlias()
            return true
        }
        guard waitDaemon(timeout: isSMB ? 0.1 : 10) else {
            appendLog(isSMB ? "SMB 挂载跳过：凭据或 nsmb.conf 未就绪"
                            : "挂载跳过：本地 WebDAV 端口 10 秒内未就绪")
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Self.mountsRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)

        return isSMB ? doSMBMount() : doWebDAVMount()
    }

    /// 原生 smbfs 挂载：密码只从钥匙串读入 env，再写入 0600 隔离 HOME 的 nsmb.conf；
    /// 子进程 argv 中没有任何密码，mount_smbfs 用 -N 读取该文件并复用系统 SMB 会话。
    private func doSMBMount() -> Bool {
        guard let password = SMBKeychain.read(for: remoteName) else {
            appendLog("SMB 挂载跳过：钥匙串中没有该服务器凭据")
            publish { self.message = L("读取 SMB 凭据失败，请重新输入密码并保存") }
            return false
        }
        let rcLine = "password=\(password)\n"
        do {
            try rcLine.appendFileIfNeeded(to: smbRcURL, mode: 0o600)
        } catch {
            appendLog("SMB 凭据写入隔离 nsmb.conf 失败")
            publish { self.message = L("读取 SMB 凭据失败，请重新输入密码并保存") }
            return false
        }
        defer {
            // 无论成功失败，立即移除明文密码行，仅保留不含密码的参数段
            writeSMBRcfile()
        }

        let source = ProtocolLogic.smbfsMountSource(
            host: profile.host,
            port: profile.port,
            username: profile.username,
            share: profile.smbShare,
            remotePath: profile.remotePath
        )
        let args = ProtocolLogic.smbfsArguments(mountSource: source, mountPoint: mountPoint)
        // getenv("HOME") 决定 macOS SMBClient 读取哪个 nsmb.conf；不修改用户真实 ~/Library/Preferences/nsmb.conf
        let env = ["HOME": smbHomeURL.path, "NSMB_CONF": smbRcURL.path]
        let r = BoundedProcess.run(
            executable: "/sbin/mount_smbfs",
            arguments: args,
            environment: env,
            timeout: 20,
            captureOutput: true
        )
        if r.timedOut {
            appendLog("mount_smbfs 超时，已终止（避免 Finder 卡死）")
            publish { self.message = L("SMB 挂载超时，已终止以避免 Finder 卡死") }
            return false
        }
        Thread.sleep(forTimeInterval: 0.5)
        let ok = isVolumeMounted() && isMountReadable()
        if ok {
            makeDesktopAlias()
            appendLog("已挂载 \(mountPoint) (smbfs)")
        } else {
            let hint = Self.smbErrorHint(from: r.output, status: r.status)
            appendLog("mount_smbfs 失败，退出码 \(r.status)")
            publish { self.message = L(hint) }
        }
        return ok
    }

    /// 把 mount_smbfs 的 stderr 归类为可操作的中文原文键（三语由 L() 翻译）
    static func smbErrorHint(from output: String, status: Int32) -> String {
        let text = output.lowercased()
        if text.contains("authentication") || text.contains("password") || text.contains("permission denied")
            || text.contains("nt_status_access_denied") || text.contains("logon failure") {
            return "SMB 认证失败：检查用户名与密码（可重新编辑保存凭据）"
        }
        if text.contains("does not exist") || text.contains("not found") || text.contains("bad share")
            || text.contains("nt_status_bad_network_name") || text.contains("no such file") {
            return "SMB 共享名或子目录不存在：检查 NAS 共享列表"
        }
        if text.contains("timed out") || text.contains("timeout") || text.contains("operation timed out") {
            return "SMB 连接超时：检查网络与 NAS 的 445 端口"
        }
        if text.contains("no route") || text.contains("connection refused") || text.contains("could not connect") {
            return "SMB 服务未就绪：检查 NAS 的 SMB 开关与 445 端口"
        }
        return "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
    }

    /// 仅 SFTP 使用：系统自带 mount_webdav，普通用户即可挂载，不需要 root
    @discardableResult
    private func doWebDAVMount() -> Bool {
        guard waitDaemon(timeout: 10) else {
            appendLog("挂载跳过：本地 WebDAV 端口 10 秒内未就绪")
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
        p.arguments = ["-v", sanitizedVolumeName, mountURLString, mountPoint]
        p.environment = BoundedProcess.cleanEnvironment()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice

        do { try p.run() } catch {
            appendLog("mount_webdav 启动失败: \(error)")
            return false
        }
        if !BoundedProcess.waitForExit(p, timeout: 12) {
            appendLog("mount_webdav 超时，已终止")
            return false
        }
        Thread.sleep(forTimeInterval: 0.6)
        let ok = isVolumeMounted() && isMountReadable()
        if ok {
            makeDesktopAlias()
            appendLog("已挂载 \(mountPoint) (webdav)")
        } else {
            appendLog("mount_webdav 失败，退出码 \(p.terminationStatus)")
        }
        return ok
    }

    /// 卷名用用户输入的名字，去掉路径分隔符等非法字符
    private var sanitizedVolumeName: String {
        var n = profile.displayName
        for bad in ["/", ":", "\\", "\0"] {
            n = n.replacingOccurrences(of: bad, with: "-")
        }
        n = n.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? slug : n
    }

    private func performUmount() {
        guard isVolumeMounted() else { return }
        Self.forceUnmount(path: mountPoint)
        appendLog("已卸载 \(mountPoint)")
    }

    private static func forceUnmount(path: String) {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return }
        _ = BoundedProcess.run(executable: "/sbin/umount", arguments: [path], timeout: 8)
        var fs2 = statfs()
        if statfs(path, &fs2) == 0 {
            _ = BoundedProcess.run(executable: "/usr/sbin/diskutil",
                                  arguments: ["unmount", "force", path], timeout: 10)
        }
    }

    private func makeDesktopAlias() {
        let link = desktopAlias
        Self.removeAlias(at: link)
        try? FileManager.default.createSymbolicLink(at: link,
                                                    withDestinationURL: URL(fileURLWithPath: mountPoint))
    }

    func removeDesktopAlias() {
        Self.removeAlias(at: desktopAlias)
    }

    private static func removeAlias(at url: URL) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            try? FileManager.default.removeItem(at: url)
        } else if FileManager.default.fileExists(atPath: url.path) {
            if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path), !dest.isEmpty {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func removeSMBHome(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 仅 SFTP：清理 ._ 垃圾文件必须有超时并回收进程，绝不留挂起的 rclone delete
    private func cleanupJunk() {
        let r = BoundedProcess.run(
            executable: rcloneURL.path,
            arguments: ["delete", remoteSpec, "--config", confURL.path,
                        "--include", "._*", "--min-age", "2m"],
            timeout: 20
        )
        if r.timedOut {
            appendLog("cleanupJunk 超时，已终止 rclone delete")
        }
    }

    // MARK: - 工具

    private static func validationIssue(for profile: ServerProfile) -> SMBShareIssue? {
        profile.protocolType == .smb ? ProtocolLogic.validateSMBShare(profile.smbShare) : nil
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    private func logState(_ key: String) {
        guard key != lastStateKey else { return }
        lastStateKey = key
        appendLog(key)
    }

    private func appendLog(_ s: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] [\(slug)] \(s)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    /// 仅用于探测服务器网络可达性，不用于判断挂载或服务健康
    private func probeServer() -> Bool {
        probeTCP(profile.host, UInt16(profile.port), timeout: 3)
    }

    private func probeTCP(_ host: String, _ port: UInt16, timeout: TimeInterval) -> Bool {
        let r = BoundedProcess.run(
            executable: "/usr/bin/nc",
            arguments: ["-z", "-G", "\(Int(timeout))", "-w", "\(Int(timeout))", host, "\(port)"],
            timeout: TimeInterval(Int(timeout) + 3)
        )
        return r.status == 0 && !r.timedOut
    }
}

// MARK: - 原子写入 0600 凭据行

private extension String {
    func appendFileIfNeeded(to url: URL, mode: Int) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try (self as String).write(to: url, atomically: true, encoding: .utf8)
        } else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data((self as String).utf8))
        }
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
