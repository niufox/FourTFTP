import Foundation
import AppKit

/// 一台服务器对应一个实例：rclone WebDAV 守护 + 本地挂载点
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

    private var rcloneProc: Process?
    private var checking = false
    private var offlineTicks = 0
    private var tickCount = 0
    private var lastStateKey = ""
    private var started = false

    init(profile: ServerProfile, slug: String, remoteName: String,
         confURL: URL, rcloneURL: URL, logURL: URL) {
        self.id = profile.id
        self.profile = profile
        self.slug = slug
        self.remoteName = remoteName
        self.confURL = confURL
        self.rcloneURL = rcloneURL
        self.logURL = logURL
        self.queue = DispatchQueue(label: "com.fourtftp.\(profile.id.uuidString.prefix(8))", qos: .utility)
    }

    // MARK: - 派生属性

    /// 所有卷统一挂在 ~/Mounts 下（普通用户有写权限，挂载不需要 root）
    static var mountsRoot: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Mounts").path
    }

    var mountPoint: String { "\(Self.mountsRoot)/\(slug)" }
    /// 本机回环上的 WebDAV 地址，挂载源
    var mountURLString: String { "http://127.0.0.1:\(profile.webdavPort)/" }
    var remoteSpec: String { "\(remoteName):\(profile.remotePath)" }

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
            publish { self.message = self.profile.enabled ? L("配置不完整") : L("已停用") }
            return
        }
        started = true
        queue.async { [weak self] in
            self?.startDaemon()
            Thread.sleep(forTimeInterval: 1.5)
            let ok = self?.doMount() ?? false
            self?.publish {
                self?.mounted = ok
                self?.message = ok ? L("已挂载") : L("等待挂载")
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
            self.publish { self.mounted = false; self.message = L("已停止") }
        }
    }

    /// 退出时快速收尾
    func terminateChildren() {
        rcloneProc?.terminate()
    }

    /// 阻塞式收尾：卸载 → 停服务 → 清别名（删除服务器时用，勿在主线程调用）
    func shutdownSync() {
        started = false
        queue.sync {
            self.performUmount()
            self.stopDaemon()
            self.removeDesktopAlias()
        }
        publish { self.mounted = false; self.message = L("已停止") }
    }

    /// 配置变更后重启这一台
    func apply(profile new: ServerProfile, slug newSlug: String) {
        let oldName = profile.displayName
        let oldSlug = slug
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
            self.offlineTicks = 0
            self.lastStateKey = ""
            if new.enabled {
                self.started = true
                self.startDaemon()
                Thread.sleep(forTimeInterval: 1.5)
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.message = ok ? L("配置已生效，已挂载") : L("配置已生效，等待挂载")
                }
            } else {
                self.publish { self.mounted = false; self.message = L("已停用") }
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

            let srv = self.probeTCP(self.profile.host, UInt16(self.profile.port), timeout: 3)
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
                        self.message = L("断网超 2 分钟，已卸载避免卡死")
                    }
                    self.offlineTicks = 0
                }
                return
            }
            self.offlineTicks = 0
            self.publish { self.serverOK = true }

            var local = self.isDaemonUp()
            if !local {
                self.startDaemon()
                local = self.waitDaemon(timeout: 6)
            }
            self.publish { self.localOK = local; self.mounted = self.isVolumeMounted() }

            if local && !self.isVolumeMounted() {
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.message = ok ? L("已自动挂载") : L("自动挂载失败")
                }
            } else if self.isVolumeMounted() {
                self.publish { self.mounted = true; self.message = L("正常") }
            }

            if self.tickCount % 15 == 0 { self.cleanupJunk() }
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
            self.startDaemon()
            _ = self.waitDaemon(timeout: 6)
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.localOK = self.isDaemonUp()
                self.serverOK = self.probeTCP(self.profile.host, UInt16(self.profile.port), timeout: 3)
                self.message = ok ? L("重连完成") : L("重连失败")
            }
        }
    }

    func toggleMount() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isVolumeMounted() {
                self.performUmount()
                self.publish { self.mounted = false; self.message = L("已卸载") }
            } else {
                if !self.isDaemonUp() {
                    self.startDaemon()
                    _ = self.waitDaemon(timeout: 6)
                }
                let ok = self.doMount()
                self.publish { self.mounted = ok; self.message = ok ? L("已挂载") : L("挂载失败") }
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

    // MARK: - rclone 守护进程

    private func startDaemon() {
        if let d = rcloneProc, d.isRunning { return }
        let p = Process()
        p.executableURL = rcloneURL
        p.arguments = [
            "serve", "webdav", remoteSpec,
            "--config", confURL.path,
            "--addr", "127.0.0.1:\(profile.webdavPort)",
            "--vfs-cache-mode", "writes",
            "--vfs-cache-max-size", "50G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "15s",
            "--sftp-concurrency", "8",
            "--transfers", "8", "--checkers", "8",
            "--log-level", "INFO"
        ]
        var env = ProcessInfo.processInfo.environment
        for k in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                  "http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
            env.removeValue(forKey: k)
        }
        env["NO_PROXY"] = "*"
        env["no_proxy"] = "*"
        p.environment = env

        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            p.standardOutput = fh
            p.standardError = fh
        }
        do {
            try p.run()
            rcloneProc = p
            appendLog("rclone 启动 pid=\(p.processIdentifier) port=\(profile.webdavPort)")
        } catch {
            appendLog("rclone 启动失败: \(error)")
            publish { self.message = L("本地服务启动失败") }
        }
    }

    private func stopDaemon() {
        if let d = rcloneProc, d.isRunning {
            d.terminate()
            d.waitUntilExit()
        }
        rcloneProc = nil
    }

    private func isDaemonUp() -> Bool {
        probeTCP("127.0.0.1", UInt16(profile.webdavPort), timeout: 1.5)
    }

    /// 等本地 WebDAV 端口就绪（rclone 首次连 SFTP 需要握手时间）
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

    private func isVolumeMounted() -> Bool {
        var fs = statfs()
        if statfs(mountPoint, &fs) != 0 { return false }
        let type = withUnsafeBytes(of: fs.f_fstypename) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return type == "webdav"
    }

    /// 用系统自带的 mount_webdav 挂到 ~/Mounts/<卷名>：
    /// 普通用户即可挂载，不需要 root、不弹授权框，后台可靠。
    @discardableResult
    private func doMount() -> Bool {
        if isVolumeMounted() {
            makeDesktopAlias()
            return true
        }
        guard waitDaemon(timeout: 10) else {
            appendLog("挂载跳过：本地 WebDAV 端口 10 秒内未就绪")
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Self.mountsRoot, withIntermediateDirectories: true)
        // 挂载点目录必须已存在；若里面有残留同名文件不影响挂载
        try? fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
        p.arguments = ["-v", sanitizedVolumeName, mountURLString, mountPoint]
        var env = ProcessInfo.processInfo.environment
        for k in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
                  "http_proxy", "https_proxy", "all_proxy"] {
            env.removeValue(forKey: k)
        }
        env["NO_PROXY"] = "*"
        env["no_proxy"] = "*"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice

        do { try p.run() } catch {
            appendLog("mount_webdav 启动失败: \(error)")
            return false
        }
        // 最多等 12 秒，避免卡死线程
        var waited = 0.0
        while p.isRunning && waited < 12 {
            Thread.sleep(forTimeInterval: 0.25)
            waited += 0.25
        }
        if p.isRunning {
            p.terminate()
            appendLog("mount_webdav 超时，已终止")
            return false
        }
        Thread.sleep(forTimeInterval: 0.6)
        let ok = isVolumeMounted()
        if ok {
            makeDesktopAlias()
            appendLog("已挂载 \(mountPoint)")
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
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = [path]
        try? p.run()
        p.waitUntilExit()
        var fs2 = statfs()
        if statfs(path, &fs2) == 0 {
            let p2 = Process()
            p2.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            p2.arguments = ["unmount", "force", path]
            try? p2.run()
            p2.waitUntilExit()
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

    private func cleanupJunk() {
        let p = Process()
        p.executableURL = rcloneURL
        p.arguments = ["delete", remoteSpec, "--config", confURL.path,
                       "--include", "._*", "--min-age", "2m"]
        try? p.run()
        p.waitUntilExit()
    }

    // MARK: - 工具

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

    private func probeTCP(_ host: String, _ port: UInt16, timeout: TimeInterval) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        p.arguments = ["-z", "-G", "\(Int(timeout))", "-w", "\(Int(timeout))", host, "\(port)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        for k in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            env.removeValue(forKey: k)
        }
        p.environment = env
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
