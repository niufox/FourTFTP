import Foundation
import AppKit

/// 负责：rclone 守护进程、WebDAV 挂载、健康检查与自愈、日志、开机自启
final class MountManager: ObservableObject {

    static let shared = MountManager()

    // MARK: - 对外状态
    @Published var mounted: Bool = false
    @Published var serverOK: Bool = false
    @Published var localOK: Bool = false
    @Published var lastMessage: String = "启动中…"

    @Published var autoReconnect: Bool {
        didSet { UserDefaults.standard.set(autoReconnect, forKey: "autoReconnect") }
    }
    @Published var launchAtLogin: Bool {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    @Published private(set) var config: AppConfig
    @Published private(set) var configured: Bool

    // MARK: - 固定参数（与服务器无关，可安全开源）
    private let webdavPort: UInt16 = 18099
    private let mountPointPath = "/Volumes/127.0.0.1"
    private let mountURLString = "http://ftp:ftp@127.0.0.1:18099/"
    private let localUser = "ftp"
    private let localPass = "ftp"

    // MARK: - 内部
    private let queue = DispatchQueue(label: "com.fourtftp.check", qos: .utility)
    private var daemon: Process?
    private var timer: Timer?
    private var checking = false
    private var offlineTicks = 0
    private var tickCount = 0
    private var lastStateKey = ""

    let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("4tftp-app.log")
        if !FileManager.default.fileExists(atPath: u.path) {
            FileManager.default.createFile(atPath: u.path, contents: nil)
        }
        return u
    }()

    init() {
        let cfg = AppConfig.load()
        config = cfg
        configured = cfg.isValid
        autoReconnect = UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true
        launchAtLogin = UserDefaults.standard.bool(forKey: "launchAtLogin")
        lastMessage = cfg.isValid ? "启动中…" : "未配置服务器，请打开设置"
        startTimer()
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.tick() }
    }

    // MARK: - 配置应用
    func apply(config new: AppConfig) -> Bool {
        guard new.isValid else { return false }
        do { try new.save() } catch {
            lastMessage = "配置保存失败：\(error.localizedDescription)"
            return false
        }
        config = new
        configured = true
        lastMessage = "配置已保存，正在重连…"
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopDaemon()
            self.performUmount()
            Thread.sleep(forTimeInterval: 0.5)
            self.startDaemon()
            Thread.sleep(forTimeInterval: 2.5)
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.lastMessage = ok ? "配置已生效，已挂载" : "配置已生效，挂载待重试"
            }
        }
        return true
    }

    // MARK: - 定时
    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func tick() {
        guard configured else {
            publish { self.lastMessage = "未配置服务器，请打开设置" }
            return
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.checking { return }
            self.checking = true
            defer { self.checking = false }
            self.tickCount += 1

            let srv = self.probeTCP(self.config.host, UInt16(self.config.port), timeout: 3)
            self.logState("srv=\(srv) mounted=\(self.isVolumeMounted())")
            self.publish { self.serverOK = srv }

            guard srv else {
                self.offlineTicks += 1
                self.publish { self.lastMessage = "服务器不可达（第 \(self.offlineTicks) 次）" }
                if self.offlineTicks >= 6 && self.isVolumeMounted() {
                    self.performUmount()
                    self.publish { self.lastMessage = "断网超 2 分钟，已卸载避免卡死" }
                    self.offlineTicks = 0
                }
                return
            }
            self.offlineTicks = 0

            var local = self.isDaemonUp()
            if !local {
                self.startDaemon()
                Thread.sleep(forTimeInterval: 2.5)
                local = self.isDaemonUp()
            }
            self.publish { self.localOK = local }

            let nowMounted = self.isVolumeMounted()
            self.publish { self.mounted = nowMounted }

            if local && !nowMounted && self.autoReconnect {
                let ok = self.doMount()
                self.publish { self.mounted = ok }
                self.publish { self.lastMessage = ok ? "已自动挂载" : "自动挂载失败" }
            } else if nowMounted && self.autoReconnect {
                self.publish { self.lastMessage = "正常" }
            }

            if self.tickCount % 15 == 0 {
                self.cleanupJunk()
            }
        }
    }

    private func publish(_ block: @escaping () -> Void) {
        DispatchQueue.main.async(execute: block)
    }

    // MARK: - 手动操作
    func forceReconnect() {
        guard configured else { return }
        publish { self.lastMessage = "正在重连…" }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.stopDaemon()
            Thread.sleep(forTimeInterval: 0.5)
            self.performUmount()
            Thread.sleep(forTimeInterval: 0.5)
            self.startDaemon()
            Thread.sleep(forTimeInterval: 2.5)
            let ok = self.doMount()
            self.publish {
                self.mounted = ok
                self.lastMessage = ok ? "重连完成" : "重连失败"
                self.localOK = self.isDaemonUp()
                self.serverOK = self.probeTCP(self.config.host, UInt16(self.config.port), timeout: 3)
            }
        }
    }

    func toggleMount() {
        guard configured else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isVolumeMounted() {
                self.performUmount()
                self.publish { self.mounted = false; self.lastMessage = "已卸载" }
            } else {
                if !self.isDaemonUp() {
                    self.startDaemon()
                    Thread.sleep(forTimeInterval: 2.5)
                }
                let ok = self.doMount()
                self.publish { self.mounted = ok; self.lastMessage = ok ? "已挂载" : "挂载失败" }
            }
        }
    }

    func openVolume() {
        let url = URL(fileURLWithPath: mountPointPath)
        if isVolumeMounted() || FileManager.default.fileExists(atPath: mountPointPath) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    func openSettingsWindow() {
        appendLog("openSettingsWindow called, configured=\(configured)")
        SettingsWindowController.shared.show(manager: self)
    }

    func openLog() {
        NSWorkspace.shared.open(logURL)
    }

    func openLocalNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    var menuBarSymbol: String {
        if !configured { return "externaldrive.badge.questionmark" }
        if !serverOK { return "externaldrive.badge.questionmark" }
        if mounted { return "externaldrive.connected.to.line.below" }
        return "externaldrive.badge.xmark"
    }

    var summary: String {
        if !configured { return "未配置服务器" }
        if !serverOK { return "服务器离线" }
        if mounted { return "已挂载 · 正常" }
        if localOK { return "服务就绪 · 未挂载" }
        return "服务未启动"
    }

    var serverLabel: String {
        configured ? "\(config.username)@\(config.host):\(config.port)" : "未配置"
    }

    // MARK: - rclone 配置
    private var rcloneURL: URL? {
        Bundle.main.url(forResource: "rclone", withExtension: nil)
    }

    /// 把 AppConfig 写成 app 专属的 rclone.conf（每次启动重写，保证同步）
    private func ensureRcloneConfig() -> Bool {
        guard config.isValid, let rclone = rcloneURL else { return false }

        let p = Process()
        p.executableURL = rclone
        p.arguments = ["obscure", config.password]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let obscured = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !obscured.isEmpty else { return false }

        let conf = """
        [remote]
        type = sftp
        host = \(config.host)
        user = \(config.username)
        port = \(config.port)
        pass = \(obscured)
        shell_type = unix
        md5sum_command = md5sum
        sha1sum_command = sha1sum
        """
        do {
            try conf.write(to: AppConfig.rcloneConfURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: AppConfig.rcloneConfURL.path)
        } catch { return false }
        return true
    }

    private var remoteSpec: String {
        "remote:" + config.remotePath
    }

    // MARK: - 守护进程
    private func startDaemon() {
        if let d = daemon, d.isRunning { return }
        guard let rclone = rcloneURL else {
            appendLog("ERROR: rclone not found in bundle")
            publish { self.lastMessage = "缺少 rclone 组件" }
            return
        }
        guard ensureRcloneConfig() else {
            appendLog("ERROR: rclone config failed")
            publish { self.lastMessage = "配置生成失败" }
            return
        }
        let p = Process()
        p.executableURL = rclone
        p.arguments = [
            "serve", "webdav", remoteSpec,
            "--config", AppConfig.rcloneConfURL.path,
            "--addr", "127.0.0.1:\(webdavPort)",
            "--user", localUser, "--pass", localPass,
            "--vfs-cache-mode", "writes",
            "--vfs-cache-max-size", "50G",
            "--vfs-cache-max-age", "24h",
            "--dir-cache-time", "15s",
            "--sftp-concurrency", "8",
            "--transfers", "8", "--checkers", "8",
            "--exclude", "._*", "--exclude", ".DS_Store",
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
            daemon = p
            appendLog("daemon started pid=\(p.processIdentifier)")
        } catch {
            appendLog("daemon start failed: \(error)")
        }
    }

    private func stopDaemon() {
        if let d = daemon, d.isRunning {
            d.terminate()
            d.waitUntilExit()
            appendLog("daemon stopped")
        }
        daemon = nil
    }

    private func appendLog(_ s: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(s)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    private func logState(_ key: String) {
        guard key != lastStateKey else { return }
        lastStateKey = key
        appendLog(key)
    }

    private func isDaemonUp() -> Bool {
        probeTCP("127.0.0.1", webdavPort, timeout: 1.5)
    }

    // MARK: - 挂载 / 卸载
    private func isVolumeMounted() -> Bool {
        var fs = statfs()
        if statfs(mountPointPath, &fs) != 0 { return false }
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
            let rc = fn(urlPtr, nil, nil, nil, nil, nil, nil)
            if rc == 0 && isVolumeMounted() {
                makeDesktopAlias()
                appendLog("mounted via NetFS")
                return true
            }
            appendLog("NetFS mount rc=\(rc), falling back to osascript")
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
            appendLog("mounted via osascript")
        }
        return ok
    }

    private func performUmount() {
        guard isVolumeMounted() else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = [mountPointPath]
        try? p.run()
        p.waitUntilExit()
        if isVolumeMounted() {
            let p2 = Process()
            p2.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            p2.arguments = ["unmount", "force", mountPointPath]
            try? p2.run()
            p2.waitUntilExit()
        }
        appendLog("unmounted")
    }

    private func makeDesktopAlias() {
        let link = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/4T-FTP盘")
        try? FileManager.default.removeItem(at: link)
        try? FileManager.default.createSymbolicLink(at: link,
                                                    withDestinationURL: URL(fileURLWithPath: mountPointPath))
    }

    private func cleanupJunk() {
        guard config.isValid, let rclone = rcloneURL else { return }
        let p = Process()
        p.executableURL = rclone
        p.arguments = ["delete", remoteSpec,
                       "--config", AppConfig.rcloneConfURL.path,
                       "--include", "._*", "--min-age", "2m"]
        try? p.run()
        p.waitUntilExit()
    }

    // MARK: - 开机自启
    private func setLaunchAtLogin(_ on: Bool) {
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.fourtftp.app.plist")
        let label = "com.fourtftp.app"
        if on {
            let exec = Bundle.main.executablePath ?? ""
            let content = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>\(label)</string>
                <key>ProgramArguments</key><array><string>\(exec)</string></array>
                <key>RunAtLoad</key><true/>
                <key>KeepAlive</key><false/>
            </dict>
            </plist>
            """
            try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? content.write(to: plist, atomically: true, encoding: .utf8)
            runCommand("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            runCommand("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path])
        } else {
            runCommand("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            try? FileManager.default.removeItem(at: plist)
        }
    }

    private func runCommand(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    // MARK: - TCP 探测（系统 nc，直连不经过代理）
    private func probeTCP(_ host: String, _ port: UInt16, timeout: TimeInterval) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        p.arguments = ["-z", "-G", "\(Int(timeout))", "-w", "\(Int(timeout))", host, "\(port)"]
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        var env = ProcessInfo.processInfo.environment
        for k in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            env.removeValue(forKey: k)
        }
        p.environment = env
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        if p.terminationStatus != 0 {
            let msg = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            appendLog("probe fail \(host):\(port) msg=\(msg)")
        }
        return p.terminationStatus == 0
    }
}
