import Foundation
import AppKit

/// 一台服务器对应一个实例：rclone 守护进程 + mDNS 名 + WebDAV 挂载点
final class ServerMount: ObservableObject, Identifiable {

    let id: UUID

    @Published private(set) var profile: ServerProfile
    @Published private(set) var slug: String
    @Published private(set) var serverOK = false
    @Published private(set) var localOK = false
    @Published private(set) var mounted = false
    @Published private(set) var message = "待启动"

    static let localUser = "ftp"
    static let localPass = "ftp"

    private let queue: DispatchQueue
    private let remoteName: String
    private let confURL: URL
    private let rcloneURL: URL
    private let logURL: URL

    private var rcloneProc: Process?
    private var dnsProc: Process?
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

    var mountPoint: String { "/Volumes/\(slug).local" }
    var mountURLString: String { "http://ftp:ftp@\(slug).local:\(profile.webdavPort)/" }
    var remoteSpec: String { "\(remoteName):\(profile.remotePath)" }

    var menuIcon: String {
        if !profile.enabled { return "externaldrive.badge.minus" }
        if mounted { return "externaldrive.connected.to.line.below" }
        if !serverOK { return "externaldrive.badge.questionmark" }
        return "externaldrive.badge.xmark"
    }

    var statusShort: String {
        if !profile.enabled { return "已停用" }
        if mounted && serverOK { return "已挂载" }
        if !serverOK { return "离线" }
        if localOK { return "服务就绪" }
        return "未挂载"
    }

    /// 桌面别名指向挂载点，用户看到的是自己起的名字
    var desktopAlias: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/\(profile.displayName)")
    }

    // MARK: - 生命周期

    func start() {
        guard profile.enabled, profile.isValid else {
            publish { self.message = self.profile.enabled ? "配置不完整" : "已停用" }
            return
        }
        started = true
        queue.async { [weak self] in
            self?.startDNS()
            self?.startDaemon()
            Thread.sleep(forTimeInterval: 2.5)
            let ok = self?.doMount() ?? false
            self?.publish {
                self?.mounted = ok
                self?.message = ok ? "已挂载" : "等待挂载"
            }
        }
    }

    func stopEverything(unmount: Bool = true) {
        started = false
        queue.async { [weak self] in
            guard let self = self else { return }
            if unmount { self.performUmount() }
            self.stopDaemon()
            self.stopDNS()
            self.removeDesktopAlias()
            self.publish { self.mounted = false; self.message = "已停止" }
        }
    }

    /// 退出时快速收尾（不做卸载，避免卡住）
    func terminateChildren() {
        rcloneProc?.terminate()
        dnsProc?.terminate()
    }

    /// 阻塞式收尾：卸载 → 停服务 → 清别名（删除服务器时用，勿在主线程调用）
    func shutdownSync() {
        started = false
        queue.sync {
            self.performUmount()
            self.stopDaemon()
            self.stopDNS()
            self.removeDesktopAlias()
        }
        publish { self.mounted = false; self.message = "已停止" }
    }

    /// 配置变更后重启这一台
    func apply(profile new: ServerProfile, slug newSlug: String) {
        let oldName = profile.displayName
        let oldSlug = slug
        queue.async { [weak self] in
            guard let self = self else { return }
            self.performUmount()
            self.stopDaemon()
            self.stopDNS()
            self.publish {
                self.profile = new
                self.slug = newSlug
                self.message = "配置已更新，正在重连…"
            }
            if oldName != new.displayName {
                // 清掉旧桌面别名
                let old = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Desktop/\(oldName)")
                Self.removeAlias(at: old)
            }
            if oldSlug != newSlug {
                let oldMount = "/Volumes/\(oldSlug).local"
                Self.forceUnmount(path: oldMount)
            }
            self.offlineTicks = 0
            self.lastStateKey = ""
            if new.enabled {
                self.started = true
                self.startDNS()
                self.startDaemon()
                Thread.sleep(forTimeInterval: 2.5)
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.message = ok ? "配置已生效，已挂载" : "配置已生效，等待挂载"
                }
            } else {
                self.publish { self.mounted = false; self.message = "已停用" }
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
                    self.message = "服务器不可达（第 \(self.offlineTicks) 次）"
                }
                if self.offlineTicks >= 6 && isMounted {
                    self.performUmount()
                    self.publish {
                        self.mounted = false
                        self.message = "断网超 2 分钟，已卸载避免卡死"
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
                Thread.sleep(forTimeInterval: 2.5)
                local = self.isDaemonUp()
            }
            self.publish { self.localOK = local; self.mounted = self.isVolumeMounted() }

            if local && !self.isVolumeMounted() {
                let ok = self.doMount()
                self.publish {
                    self.mounted = ok
                    self.message = ok ? "已自动挂载" : "自动挂载失败"
                }
            } else if self.isVolumeMounted() {
                self.publish { self.mounted = true; self.message = "正常" }
            }

            if self.tickCount % 15 == 0 { self.cleanupJunk() }
        }
    }

    // MARK: - 手动操作

    func reconnect() {
        guard profile.enabled else { return }
        publish { self.message = "正在重连…" }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopDaemon()
            Thread.sleep(forTimeInterval: 0.4)
            self.performUmount()
            self.stopDNS()
            Thread.sleep(forTimeInterval: 0.4)
            self.startDNS()
            self.startDaemon()
            Thread.sleep(forTimeInterval: 2.5)
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.localOK = self.isDaemonUp()
                self.serverOK = self.probeTCP(self.profile.host, UInt16(self.profile.port), timeout: 3)
                self.message = ok ? "重连完成" : "重连失败"
            }
        }
    }

    func toggleMount() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isVolumeMounted() {
                self.performUmount()
                self.publish { self.mounted = false; self.message = "已卸载" }
            } else {
                if !self.isDaemonUp() {
                    self.startDNS()
                    self.startDaemon()
                    Thread.sleep(forTimeInterval: 2.5)
                }
                let ok = self.doMount()
                self.publish { self.mounted = ok; self.message = ok ? "已挂载" : "挂载失败" }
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

    // MARK: - mDNS（让卷名 = 用户起的名字）

    private func startDNS() {
        guard dnsProc?.isRunning != true else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
        p.arguments = ["-P", slug, "_http._tcp", "local",
                       "\(profile.webdavPort)", "\(slug).local", "127.0.0.1"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            dnsProc = p
            appendLog("dns-sd 注册 \(slug).local")
        } catch {
            appendLog("dns-sd 启动失败: \(error)")
        }
    }

    private func stopDNS() {
        if let d = dnsProc, d.isRunning {
            d.terminate()
            d.waitUntilExit()
        }
        dnsProc = nil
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
            "--user", Self.localUser, "--pass", Self.localPass,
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
            publish { self.message = "本地服务启动失败" }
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

    @discardableResult
    private func doMount() -> Bool {
        if isVolumeMounted() { return true }
        guard let url = URL(string: mountURLString) else { return false }

        if let handle = dlopen("/System/Library/Frameworks/NetFS.framework/NetFS", RTLD_LAZY),
           let sym = dlsym(handle, "NetFSMountURLSync") {
            typealias MountFn = @convention(c) (UnsafeRawPointer?, UnsafeRawPointer?,
                                                UnsafeRawPointer?, UnsafeRawPointer?,
                                                UnsafeRawPointer?, UnsafeRawPointer?,
                                                UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int32
            let fn = unsafeBitCast(sym, to: MountFn.self)
            let urlPtr = Unmanaged.passUnretained(url as NSURL).toOpaque()
            let userPtr = Unmanaged.passUnretained(Self.localUser as NSString).toOpaque()
            let passPtr = Unmanaged.passUnretained(Self.localPass as NSString).toOpaque()
            let rc = fn(urlPtr, nil, userPtr, passPtr, nil, nil, nil)
            if rc == 0 && isVolumeMounted() {
                makeDesktopAlias()
                appendLog("已挂载 \(mountPoint)（NetFS）")
                return true
            }
            appendLog("NetFS 挂载失败 rc=\(rc)，改用 osascript")
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "try\nmount volume \"\(mountURLString)\"\nend try"]
        try? p.run()
        p.waitUntilExit()
        Thread.sleep(forTimeInterval: 1.5)
        let ok = isVolumeMounted()
        if ok {
            makeDesktopAlias()
            appendLog("已挂载 \(mountPoint)（osascript）")
        }
        return ok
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
            // 只清我们自己建的链接；普通文件/文件夹不动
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
