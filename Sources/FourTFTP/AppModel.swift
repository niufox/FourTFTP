import Foundation
import AppKit

/// 全局协调：多台服务器、配置持久化、rclone 配置生成、开机自启
final class AppModel: ObservableObject {

    static let shared = AppModel()

    /// 测试钩子：拦截真实挂载对象创建/启动，仅记录生命周期动作；生产环境为 nil。
    static var mountActivityForTesting: ((String, UUID) -> Void)?
    /// 测试专用：覆盖 rclone 可执行路径，使隔离测试可验证真实挂载对象生命周期；生产环境为 nil。
    static var rcloneURLOverrideForTesting: URL?

    @Published private(set) var mounts: [ServerMount] = []

    @Published var launchAtLogin: Bool {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    private(set) var store: AppStore
    private var timer: Timer?

    let logURL: URL

    private static func defaultLogURL() -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("4tftp-app.log")
        if !FileManager.default.fileExists(atPath: u.path) {
            FileManager.default.createFile(atPath: u.path, contents: nil)
        }
        return u
    }

    var rcloneURL: URL? {
        Self.rcloneURLOverrideForTesting ?? Bundle.main.url(forResource: "rclone", withExtension: nil)
    }

    init() {
        logURL = Self.defaultLogURL()
        store = AppStore.load()
        launchAtLogin = UserDefaults.standard.bool(forKey: "launchAtLogin")
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            AppModel.shared.terminateChildren()
        }
        cleanStaleProcesses()
        // 启动清理只读 store 与挂载状态，不得访问 AppModel.shared（dispatch_once 重入会 SIGTRAP）。
        cleanStaleSMBState()
        buildMounts()
        startTimer()
        // 孤儿挂载的 umount 可能阻塞，推迟到 shared 初始化完成后的后台队列执行。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.cleanOrphanSMBMountsAsync()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startAll()
        }
    }

    /// 测试专用初始器：配置、rclone.conf、smb-home 与日志全部指向临时目录，
    /// 不读取/写入真实 config.json，不杀真实进程，不清理真实挂载，不触碰系统钥匙串。
    init(testSupportDir: URL, testLogURL: URL) {
        AppStore.supportDirOverrideForTesting = testSupportDir
        let fm = FileManager.default
        try? fm.createDirectory(at: testSupportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: testLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        logURL = testLogURL
        store = AppStore.load()
        launchAtLogin = false
        buildMounts()
    }

    // MARK: - 派生状态

    var configured: Bool { !store.servers.isEmpty }

    var summary: String {
        if mounts.isEmpty { return L("未添加服务器") }
        let on = mounts.filter { $0.mounted }.count
        return LF("%d/%d 块盘已挂载", on, mounts.count)
    }

    var menuBarSymbol: String {
        if mounts.isEmpty { return "externaldrive.badge.questionmark" }
        if mounts.contains(where: { $0.mounted }) { return "externaldrive.connected.to.line.below" }
        if mounts.allSatisfy({ !$0.serverOK }) { return "externaldrive.badge.questionmark" }
        return "externaldrive.badge.xmark"
    }

    // MARK: - 构建实例

    private func buildMounts() {
        guard let rclone = rcloneURL else {
            mounts = []
            return
        }
        var used = Set<String>()
        var usedPorts = Set<Int>()
        var changed = false

        for i in store.servers.indices {
            var p = store.servers[i]
            let slug = uniqueSlug(p.slugBase, used: &used)
            if usedPorts.contains(p.webdavPort) || p.webdavPort < 18099 {
                p.webdavPort = nextFreePort(used: usedPorts)
                store.servers[i] = p
                changed = true
            }
            usedPorts.insert(p.webdavPort)

            let m = ServerMount(profile: p,
                                slug: slug,
                                remoteName: Self.remoteName(for: p.id),
                                confURL: AppStore.rcloneConfURL,
                                rcloneURL: rclone,
                                logURL: logURL)
            mounts.append(m)
        }
        if changed { try? store.save() }
        _ = writeRcloneConf()
    }

    func startAll() {
        for m in mounts { m.start() }
    }

    static func remoteName(for id: UUID) -> String {
        "srv_" + id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
    }

    private func uniqueSlug(_ base: String, used: inout Set<String>) -> String {
        ProtocolLogic.uniqueSlug(base, used: &used)
    }

    private func nextFreePort(used: Set<Int> = []) -> Int {
        var busy = used
        for s in store.servers { busy.insert(s.webdavPort) }
        for m in mounts { busy.insert(m.profile.webdavPort) }
        var p = 18099
        while busy.contains(p) { p += 1 }
        return p
    }

    /// 把全部服务器写进一份 rclone.conf（仅 SFTP；密码用 rclone obscure 加密）。
    /// SMB 不走 rclone，绝不把 SMB 凭据写进 rclone.conf 或 config.json。
    @discardableResult
    func writeRcloneConf() -> Bool {
        guard let rclone = rcloneURL else { return false }
        var body = ""
        for p in store.servers where p.protocolType == .sftp && p.isValid {
            guard let obscured = obscure(rclone, p.password) else { continue }
            body += ProtocolLogic.rcloneConfSection(
                remoteName: Self.remoteName(for: p.id),
                proto: .sftp,
                host: p.host,
                port: p.port,
                username: p.username,
                obscuredPassword: obscured
            )
        }
        do {
            try body.write(to: AppStore.rcloneConfURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: AppStore.rcloneConfURL.path)
            return true
        } catch {
            appendLog("写 rclone.conf 失败: \(error)")
            return false
        }
    }

    /// 保存一台服务器的凭据：SFTP 写 config.json + obscure rclone.conf（原样）；
    /// SMB 把密码存入 macOS 钥匙串并把 config.json 中该条目的 password 清空。
    /// 无密码时仅保存配置（不写钥匙串，不覆盖已有凭据）；钥匙串写入失败时只落盘配置、
    /// 不写损坏凭据，并通过 credentialStatus 告知调用方。返回 true 表示配置已保存。
    enum SMBCredentialStatus: String {
        case saved
        case notProvided
        case failed
    }

    @discardableResult
    func persistServer(_ profile: ServerProfile, isNew: Bool) -> SMBCredentialStatus {
        var p = profile
        let remoteName = Self.remoteName(for: p.id)
        var credentialStatus: SMBCredentialStatus = .saved
        if p.protocolType == .smb {
            if p.password.isEmpty {
                // 无密码：仅保存配置，不写钥匙串、不覆盖原有凭据；
                // 保留既有 smbCredentialPending：未修复的待保存条目不得因重复保存而降级为 guest
                credentialStatus = .notProvided
            } else {
                if !SMBKeychain.save(password: p.password, for: remoteName) {
                    // 钥匙串失败：不清空表单密码、不写损坏凭据，但允许仅保存配置；
                    // 持久化“凭据待保存”标记，下次启动 startAll/tick 也不会静默 guest 挂载
                    appendLog("SMB 凭据写入钥匙串失败：仅保存配置，凭据未写入")
                    credentialStatus = .failed
                    p.smbCredentialPending = true
                } else {
                    p.smbCredentialPending = false
                }
            }
            p.password = ""
        } else {
            p.smbCredentialPending = false
        }
        // 按 id 幂等更新：同一配置在钥匙串失败后重试时绝不重复追加条目
        if let idx = store.servers.firstIndex(where: { $0.id == p.id }) {
            store.servers[idx] = p
        } else {
            store.servers.append(p)
        }
        _ = isNew
        try? store.save()
        writeRcloneConf()
        return credentialStatus
    }

    /// rclone obscure -：明文密码经 stdin 传入，不出现在 argv / ps 输出中。
    private func obscure(_ rclone: URL, _ password: String) -> String? {
        let p = Process()
        p.executableURL = rclone
        p.arguments = ["obscure", "-"]
        let input = Pipe()
        let output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        BoundedProcess.register(p)
        defer { BoundedProcess.unregister(p) }
        input.fileHandleForWriting.write(Data(password.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        try? output.fileHandleForReading.close()
        p.waitUntilExit()
        let s = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return p.terminationStatus == 0 && !s.isEmpty ? s : nil
    }

    // MARK: - 增删改

    func addServer(_ profile: ServerProfile) -> SMBCredentialStatus {
        var p = profile
        if let existing = store.servers.first(where: { $0.id == p.id }) {
            p.webdavPort = existing.webdavPort
        } else {
            p.webdavPort = nextFreePort()
        }
        let status = persistServer(p, isNew: true)
        if p.protocolType == .smb { p.password = "" }
        let existingMount = mounts.first(where: { $0.id == p.id })
        // 测试钩子：不创建真实挂载即可观察失败不启动/重试不重复的生命周期
        if let activity = Self.mountActivityForTesting {
            if status != .failed {
                activity(existingMount == nil ? "start" : "apply", p.id)
            }
            appendLog("添加服务器 \(p.displayName) credential=\(status.rawValue)")
            return status
        }
        guard let rclone = rcloneURL else { return status }

        var used = Set<String>()
        for m in mounts where m.id != p.id { used.insert(m.slug.lowercased()) }
        let slug = uniqueSlug(p.slugBase, used: &used)

        if let existingMount = existingMount {
            // 同一 id 重试：只更新既有挂载，不追加重复挂载；钥匙串失败不启动 guest 挂载
            if status != .failed {
                existingMount.apply(profile: p, slug: slug)
            }
            appendLog("添加服务器（更新既有挂载） \(p.displayName) slug=\(slug) port=\(p.webdavPort) proto=\(p.protocolType.rawValue) credential=\(status.rawValue)")
            return status
        }

        // 钥匙串写入失败：只保存配置与待保存标记，不创建/追加挂载对象，避免未启动对象被 tick/startAll 驱动为 guest
        guard status != .failed else {
            appendLog("添加服务器 \(p.displayName) 凭据未写入钥匙串，不创建挂载 credential=\(status.rawValue)")
            return status
        }
        let m = ServerMount(profile: p,
                            slug: slug,
                            remoteName: Self.remoteName(for: p.id),
                            confURL: AppStore.rcloneConfURL,
                            rcloneURL: rclone,
                            logURL: logURL)
        mounts.append(m)
        m.start()
        appendLog("添加服务器 \(p.displayName) slug=\(slug) port=\(p.webdavPort) proto=\(p.protocolType.rawValue) credential=\(status.rawValue)")
        return status
    }

    func updateServer(_ profile: ServerProfile) -> SMBCredentialStatus {
        guard let idx = store.servers.firstIndex(where: { $0.id == profile.id }) else { return .failed }
        var p = profile
        p.webdavPort = store.servers[idx].webdavPort
        let status = persistServer(p, isNew: false)
        if p.protocolType == .smb { p.password = "" }
        // 钥匙串凭据写入失败：配置虽已更新，但不启动/重启挂载，避免静默 guest 挂载
        guard status != .failed else {
            appendLog("更新服务器 \(p.displayName) 凭据未写入钥匙串，保持未挂载 credential=\(status.rawValue)")
            return status
        }
        let existingMount = mounts.first(where: { $0.id == p.id })
        if let activity = Self.mountActivityForTesting {
            activity(existingMount == nil ? "start" : "apply", p.id)
            appendLog("更新服务器 \(p.displayName) credential=\(status.rawValue)")
            return status
        }
        var used = Set<String>()
        for other in mounts where other.id != p.id { used.insert(other.slug.lowercased()) }
        let slug = uniqueSlug(p.slugBase, used: &used)
        if let m = existingMount {
            m.apply(profile: p, slug: slug)
        } else if let rclone = rcloneURL {
            let m = ServerMount(profile: p,
                                slug: slug,
                                remoteName: Self.remoteName(for: p.id),
                                confURL: AppStore.rcloneConfURL,
                                rcloneURL: rclone,
                                logURL: logURL)
            mounts.append(m)
            if p.enabled { m.start() }
        }
        appendLog("更新服务器 \(p.displayName) slug=\(slug) proto=\(p.protocolType.rawValue) credential=\(status.rawValue)")
        return status
    }

    func removeServer(id: UUID) {
        let mount = mounts.first(where: { $0.id == id })
        if mount != nil {
            mounts.removeAll { $0.id == id }
        }
        let hadProfile = store.servers.contains(where: { $0.id == id })
        if hadProfile {
            store.servers.removeAll { $0.id == id }
            try? store.save()
            writeRcloneConf()
        }
        guard mount != nil || hadProfile else { return }
        if let m = mount {
            // 钥匙串与 smb-home 清理统一由 shutdownSync 末尾执行，避免重复删除与竞态
            DispatchQueue.global().async {
                m.shutdownSync()
            }
            appendLog("移除服务器 \(m.profile.displayName)")
        } else {
            // 无挂载对象（例如测试初始器或挂载尚未建立）也必须移除并落盘配置，避免幽灵条目
            appendLog("移除服务器配置 \(id.uuidString.prefix(8))")
        }
    }

    func renameServer(id: UUID, to name: String) {
        guard var p = store.servers.first(where: { $0.id == id }) else { return }
        p.name = name
        _ = updateServer(p)
    }

    func reconnectAll() {
        for m in mounts { m.reconnect() }
    }

    // MARK: - 残留进程清理

    /// 启动时清理残留：孤儿 rclone / dns-sd、smb-home-* 密码行、~/Mounts 孤儿 smbfs 挂载与桌面软链
    private func cleanStaleProcesses() {
        // 只杀本 app 自带的 rclone（路径唯一，不影响系统里的其它 rclone）
        let marker = "4T FTP.app/Contents/Resources/rclone serve webdav"
        for pid in pidsMatching(marker) {
            kill(pid, SIGKILL)
            appendLog("清理残留 rclone pid=\(pid)")
        }
        // 清理我们自己注册的 mDNS（_http._tcp + 127.0.0.1）
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        try? ps.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        ps.waitUntilExit()
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.contains("dns-sd -P"), t.contains("_http._tcp"), t.contains(" 127.0.0.1") else { continue }
            if let pidStr = t.split(separator: " ").first, let pid = Int32(pidStr) {
                kill(pid, SIGKILL)
            }
        }
    }

    private func pidsMatching(_ pattern: String) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", pattern]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// 启动时清理异常退出 / 强杀残留的隔离 HOME 密码行。
    /// 绝不在 AppModel.shared 的 dispatch_once 内访问 AppModel.shared，也不在主线程 umount。
    private func cleanStaleSMBState() {
        let template = ProtocolLogic.smbfsRcfile(host: "", port: 445)
        let n = SMBHomeFiles.cleanStaleSMBHomes(in: AppStore.supportDir, template: template)
        if n > 0 { appendLog("清理 smb-home 残留目录 \(n) 处") }
    }

    /// 在 shared 初始化完成后于后台有界清理 ~/Mounts 下孤儿 smbfs 挂载与桌面软链。
    private func cleanOrphanSMBMountsAsync() {
        let configured = Set(store.servers
            .filter { $0.protocolType == .smb }
            .map { $0.slugBase.lowercased() })
        ServerMount.cleanOrphanSMBMounts(
            configuredSlugs: configured,
            log: { [weak self] in self?.appendLog($0) }
        )
    }

    /// 退出时把子进程一起带走：先卸载已挂载卷，再一次性 killAll() 回收所有子进程
    func terminateChildren() {
        for m in mounts { m.terminateChildren() }
        BoundedProcess.killAll()
    }

    // MARK: - 周期

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            for m in self.mounts { m.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - 窗口与工具

    func openSettingsWindow(newServer: Bool = false) {
        SettingsWindowController.shared.show(model: self, startWithNew: newServer)
    }

    func openLog() { NSWorkspace.shared.open(logURL) }

    func openLocalNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    func appendLog(_ s: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(s)\n"
        let data = Data(line.utf8)
        let path = logURL.path
        // 启动清理与并发挂载线程可能同时写日志：O_APPEND 单 write 避免 seekToEndOfFile 竞态丢行
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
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
            run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist.path])
        } else {
            run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            try? FileManager.default.removeItem(at: plist)
        }
    }

    private func run(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }
}
