import Foundation
import AppKit

/// 挂载卷身份：调度后台卸载重试时用 statfs 记录，每次重试执行 umount 前校验仍为同一卷，
/// 避免误卸已恢复可读或同一路径重新挂载的新卷（含 SMB / WebDAV）。
struct MountIdentity: Equatable {
    let fsid: UInt64
    let fstype: String
    let mntfrom: String
}

/// 前景/单次强制卸载结果：区分已卸载 / 因卷恢复健康或挂载变化而取消 / 失败。
enum ForceUnmountOutcome: Equatable {
    case unmounted
    case cancelledHealthy
    case failed
}

/// 后台卸载重试的真实调度结果，供调用方按结果生成一致文案。
enum UnmountRetryScheduleResult: Equatable {
    case scheduled
    case skippedExisting
    case skippedExhausted
    case skippedInvalidated
}

/// 一台服务器对应一个实例：
/// - SFTP：rclone WebDAV 守护 + /sbin/mount_webdav 挂到 ~/Mounts/<slug>（原路径零回归）
/// - SMB：macOS 原生 /sbin/mount_smbfs 挂到 ~/Mounts/<slug>，凭据存钥匙串，隔离 HOME 的 0600 nsmb.conf 仅认证期含密码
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
    /// 隔离 HOME 根目录：只含 Library/Preferences/nsmb.conf（认证后覆写为无密码模板）
    private let smbHomeURL: URL
    private let smbRcURL: URL

    private var rcloneProc: Process?
    private var checking = false
    private var offlineTicks = 0
    private var tickCount = 0
    private var lastStateKey = ""
    private(set) var started = false
    private var daemonStdout: FileHandle?
    /// 最近一次 doMount 产生的具体失败提示（如钥匙串读取失败），避免被调用方通用文案覆盖
    private var mountFailureMessage: String?

    /// SMB 密码在 nsmb.conf 中的生命周期：进程存活期间保留，认证完成/进程退出/超时后尽早原子擦除。
    /// 由 queue 串行访问，避免固定延迟擦除过早导致认证失败或过晚导致明文残留。
    private var smbPasswordMountPID: Int32 = 0
    private var smbPasswordScrubbed = false

    init(profile: ServerProfile, slug: String, remoteName: String,
         confURL: URL, rcloneURL: URL, logURL: URL) {
        self.id = profile.id
        self.profile = profile
        self.slug = slug
        self.remoteName = remoteName
        self.confURL = confURL
        self.rcloneURL = rcloneURL
        self.logURL = logURL
        // 与 AppStore.supportDir 同源：生产环境为 ~/Library/Application Support/4T FTP，
        // 测试注入临时目录时隔离 HOME 一并落在临时目录，绝不触碰真实支持目录。
        let home = AppStore.supportDir
            .appendingPathComponent("smb-home-\(remoteName)", isDirectory: true)
        self.smbHomeURL = home
        self.smbRcURL = home.appendingPathComponent("Library/Preferences/nsmb.conf")
        self.queue = DispatchQueue(label: "com.fourtftp.\(profile.id.uuidString.prefix(8))", qos: .utility)
    }

    // MARK: - 派生属性

    /// 测试专用：覆盖挂载根目录，避免隔离测试在真实 ~/Mounts 下建目录；生产环境为 nil。
    static var mountsRootOverrideForTesting: String?
    /// 测试专用：覆盖桌面目录，避免隔离测试在真实 ~/Desktop 下建/删软链；生产环境为 nil。
    static var desktopRootOverrideForTesting: String?
    /// 测试专用：覆盖挂载状态 / 可读性 / 强制卸载探测，生产环境为 nil（不触碰真实卷）。
    static var mountProbeForTesting: ((String) -> Bool)?
    static var readableProbeForTesting: ((String) -> Bool)?
    static var forceUnmountHookForTesting: ((String) -> Bool)?

    /// 所有卷统一挂在 ~/Mounts 下（普通用户有写权限，挂载不需要 root）
    static var mountsRoot: String {
        if let override = mountsRootOverrideForTesting { return override }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Mounts").path
    }

    static var desktopRoot: URL {
        if let override = desktopRootOverrideForTesting {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
    }

    static let expectedFSTypes: Set<String> = ["webdav", "smbfs"]
    private static let smbMountTimeout: TimeInterval = 20
    /// mount_smbfs 退出码 0 后以及已挂载但暂不可读时等待卷出现且可读的有界宽限期：
    /// 刚挂载或大目录首次枚举可能超过单次检查窗口，不能立即误判失败并强制卸载。
    static var smbMountReadyTimeout: TimeInterval = 15
    private static let smbMountReadyPollInterval: TimeInterval = 0.25
    /// 凭据擦除超时兜底：认证/挂载始终未完成或 mount_smbfs 成为孤儿进程时的最长明文驻留时间
    private static let smbPasswordTimeout: TimeInterval = 10
    /// 强制卸载：前景 umount / diskutil 有界超时，超时后转后台有界重试，绝不无限阻塞。
    static let umountTimeout: TimeInterval = 8
    static let diskutilUnmountTimeout: TimeInterval = 10
    static let unmountBackgroundRetries = 2
    static let unmountRetryDelay: TimeInterval = 2.0
    /// 测试专用：覆盖挂载卷身份探测，验证后台重试在卷身份变化时必须取消。
    static var mountIdentityProviderForTesting: ((String) -> MountIdentity?)?
    /// 测试专用：覆盖 performUmount 调用的外部命令，避免隔离测试触碰真实挂载。
    static var umountExecutableOverrideForTesting: String?
    static var diskutilExecutableOverrideForTesting: String?

    private struct UnmountRetryPlan {
        let token: UUID
        let generation: Int
        let identity: MountIdentity
        let cancelIf: (() -> Bool)?
    }

    private static let unmountRetryLock = NSLock()
    /// 每路径至多一条后台重试链；token / generation 变化后已排队的 asyncAfter 任务成为 no-op。
    private static var unmountRetryScheduled: [String: UnmountRetryPlan] = [:]
    private static var unmountRetryGeneration: [String: Int] = [:]
    /// 同一挂载卷耗尽一次有界重试后记录身份，避免 tick 周期性再次排重试（一次性有界）。
    private static var unmountRetryExhausted: [String: MountIdentity] = [:]
    /// 每路径卸载串行锁：前景 umount / diskutil 与后台重试互斥，绝不并发执行。
    private static let unmountPathLockTable = NSLock()
    private static var unmountPathLocks: [String: NSLock] = [:]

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

    /// 桌面快捷方式指向挂载点；SMB 有子目录时指向挂载点下的子目录软链
    var desktopAlias: URL {
        Self.desktopRoot.appendingPathComponent(profile.displayName)
    }

    /// SMB 子目录软链的位置：位于挂载点内部，挂载/卸载与别名清理保持一致
    var smbSubAliasPath: String {
        "\(mountPoint)/.4tftp-subdir-alias"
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
        // 凭据待保存：钥匙串未写入成功，绝不启动挂载（startAll/addServer/updateServer 共用入口），
        // 否则 notFound 会被误判为无密码而静默 guest 挂载。
        if isSMB && profile.smbCredentialPending {
            started = false
            let msg = L("读取 SMB 凭据失败，请重新输入密码并保存")
            appendLog("启动跳过：SMB 凭据尚未成功保存到钥匙串，拒绝静默 guest 挂载")
            publish {
                self.mounted = false
                self.localOK = false
                self.message = msg
            }
            return
        }
        started = true
        queue.async { [weak self] in
            guard let self = self else { return }
            self.prepareTransport()
            let ok = self.doMount()
            let failure = self.mountFailureMessage
            self.publish {
                self.mounted = ok
                self.serverOK = self.probeServer()
                self.localOK = ok
                if ok {
                    self.message = L(self.isSMB ? "SMB 已挂载" : "已挂载")
                } else if let failure = failure {
                    // 保留 doSMBMount 的具体失败原因（钥匙串读取失败/认证失败/超时等），不被通用文案覆盖
                    self.message = failure
                } else if !self.serverOK {
                    self.message = L(self.isSMB ? "SMB 服务未就绪：检查 NAS 的 SMB 开关与 \(self.profile.port) 端口"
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
            Self.invalidateUnmountRetry(for: self.mountPoint, reason: "停止服务",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            if unmount { self.performUmount() }
            self.stopDaemon()
            self.removeDesktopAlias()
            self.removeSMBSubAlias()
            self.scrubSMBPassword()
            self.publish { self.mounted = false; self.localOK = false; self.message = L("已停止") }
        }
    }

    /// 退出时先卸载本机的 smbfs/webdav 卷，再交给 AppModel 一次性 BoundedProcess.killAll()
    func terminateChildren() {
        if isVolumeMounted() {
            Self.forceUnmount(path: mountPoint, backgroundRetries: 0,
                              log: { [weak self] msg in self?.appendLog(msg) },
                              isSMB: isSMB)
        }
        clearSMBPasswordNow()
        if let d = rcloneProc, d.isRunning { d.terminate() }
    }

    /// 阻塞式收尾：卸载 → 停服务 → 清别名（删除服务器时用，勿在主线程调用）
    /// 钥匙串与 smb-home 清理放在最后，保证 umount 与别名清理即便失败也不会漏删凭据。
    func shutdownSync() {
        started = false
        queue.sync {
            Self.invalidateUnmountRetry(for: self.mountPoint, reason: "关闭卸载",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            self.performUmount()
            self.stopDaemon()
            self.removeDesktopAlias()
            self.removeSMBSubAlias()
            if self.isSMB {
                SMBHomeFiles.removeSMBHome(self.smbHomeURL)
                SMBKeychain.delete(for: self.remoteName)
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
            Self.invalidateUnmountRetry(for: self.mountPoint, reason: "配置已更新",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            Self.invalidateUnmountRetry(for: "\(Self.mountsRoot)/\(newSlug)", reason: "配置已更新",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            self.performUmount()
            self.stopDaemon()
            self.publish {
                self.profile = new
                self.slug = newSlug
                self.message = L("配置已更新，正在重连…")
            }
            self.removeDesktopAlias()
            self.removeSMBSubAlias()
            if oldName != new.displayName {
                let old = Self.desktopRoot.appendingPathComponent(oldName)
                Self.removeAlias(at: old)
            }
            if oldSlug != newSlug {
                Self.forceUnmount(path: "\(Self.mountsRoot)/\(oldSlug)",
                                  log: { [weak self] msg in self?.appendLog(msg) },
                                  isSMB: isSMB)
            }
            if switchedFromSMB {
                SMBHomeFiles.removeSMBHome(self.smbHomeURL)
                SMBKeychain.delete(for: self.remoteName)
            }
            self.offlineTicks = 0
            self.lastStateKey = ""
            if new.enabled && new.protocolType == .smb && new.smbCredentialPending {
                self.started = false
                let msg = L("读取 SMB 凭据失败，请重新输入密码并保存")
                self.appendLog("配置更新跳过：SMB 凭据尚未成功保存到钥匙串，拒绝静默 guest 挂载")
                self.publish {
                    self.mounted = false
                    self.localOK = false
                    self.message = msg
                }
            } else if new.enabled {
                self.started = true
                self.prepareTransport()
                let ok = self.doMount()
                let failure = self.mountFailureMessage
                self.publish {
                    self.mounted = ok
                    self.serverOK = self.probeServer()
                    self.localOK = ok
                    self.message = ok
                        ? L(new.protocolType == .smb ? "SMB 已挂载" : "配置已生效，已挂载")
                        : (failure ?? L(new.protocolType == .smb ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                                                : "配置已生效，等待挂载"))
                }
            } else {
                self.publish { self.mounted = false; self.localOK = false; self.message = L("已停用") }
            }
        }
    }

    // MARK: - 周期检查

    func tick() {
        // 未启动/凭据待保存的挂载对象绝不参与周期检查，避免未启动对象经 remount 触发 guest 挂载
        guard started, profile.enabled, profile.isValid else { return }
        guard !(isSMB && profile.smbCredentialPending) else { return }
        queue.async { [weak self] in
            guard let self = self, self.started else { return }
            guard !(self.isSMB && self.profile.smbCredentialPending) else { return }
            if self.checking { return }
            self.checking = true
            defer { self.checking = false }
            self.tickCount += 1
            self.scrubSMBPasswordIfMountFinished()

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

            if self.isSMB {
                // SMB 传输是否就绪只看隔离 nsmb.conf，不要求卷已挂载；
                // 卸载后/断线恢复后由 smbTickDecision 驱动自动重挂。
                if !self.isSMBTransportReady() { self.startTransport() }
                let transportReady = self.isSMBTransportReady()
                let readable = isMounted ? self.isMountReadable() : false
                let decision = ProtocolLogic.smbTickDecision(
                    isMounted: isMounted,
                    isReadable: readable,
                    transportReady: transportReady
                )
                self.publish { self.localOK = transportReady }
                switch decision {
                case .healthyMounted:
                    Self.invalidateUnmountRetry(for: self.mountPoint, reason: "挂载健康可读",
                                                log: { [weak self] msg in self?.appendLog(msg) })
                    // 卷已健康挂载时兜底补建桌面软链（首次挂载检查超时 / 桌面软链被误删后由 tick 自愈）
                    self.ensureDesktopAliasIfNeeded()
                    self.publish {
                        self.mounted = true
                        self.message = L("正常")
                    }
                case .remount:
                    let ok = self.doMount()
                    let failure = self.mountFailureMessage
                    self.publish {
                        self.mounted = ok
                        self.message = ok
                            ? L("SMB 已自动挂载")
                            : (failure ?? L("SMB 未挂载，正在等待重试"))
                    }
                case .transportFailed:
                    if isMounted { self.performUmount() }
                    self.publish {
                        self.mounted = false
                        self.localOK = false
                        self.message = L("SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置")
                    }
                }
                return
            }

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
                            ? L("已自动挂载")
                            : L("自动挂载失败")
                    }
                } else {
                    Self.invalidateUnmountRetry(for: self.mountPoint, reason: "挂载健康可读",
                                                log: { [weak self] msg in self?.appendLog(msg) })
                    self.ensureDesktopAliasIfNeeded()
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
                    self.message = L("SFTP 服务未就绪：检查网络与服务器 SSH 端口")
                }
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
            Self.invalidateUnmountRetry(for: self.mountPoint, reason: "手动重连",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            self.stopDaemon()
            Thread.sleep(forTimeInterval: 0.4)
            self.performUmount()
            Thread.sleep(forTimeInterval: 0.4)
            self.prepareTransport()
            _ = self.waitForService(timeout: 6)
            let ok = self.doMount()
            let failure = self.mountFailureMessage
            self.publish {
                self.mounted = ok
                self.localOK = ok
                self.serverOK = self.probeServer()
                self.message = ok
                    ? L(self.isSMB ? "SMB 重连完成" : "重连完成")
                    : (failure ?? L(self.isSMB ? "SMB 重连失败" : "重连失败"))
            }
        }
    }

    func toggleMount() {
        queue.async { [weak self] in
            guard let self = self else { return }
            // 显式卸载/挂载：清除 exhausted 标记，确保用户手动操作失败后仍有后台重试机会。
            Self.invalidateUnmountRetry(for: self.mountPoint, reason: "手动切换挂载状态",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            if self.isVolumeMounted() {
                self.performUmount()
                self.publish {
                    self.mounted = false
                    self.localOK = false
                    self.message = L(self.isSMB ? "SMB 已卸载" : "已卸载")
                }
            } else {
                self.prepareTransport()
                let ok = self.doMount()
                let failure = self.mountFailureMessage
                self.publish {
                    self.mounted = ok
                    self.localOK = ok
                    self.message = ok
                        ? L(self.isSMB ? "SMB 已挂载" : "已挂载")
                        : (failure ?? L(self.isSMB ? "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置"
                                                   : "挂载失败"))
                }
            }
        }
    }

    func openVolume() {
        if isVolumeMounted() {
            NSWorkspace.shared.open(URL(fileURLWithPath: aliasTarget))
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

    /// 原子写无密码模板，并强校验 0600 / 0700
    @discardableResult
    private func writeSMBRcfile() -> Bool {
        let content = ProtocolLogic.smbfsRcfile(host: profile.host, port: profile.port)
        let ok = SMBHomeFiles.writeAtomic(content, to: smbRcURL)
        if !ok { appendLog("写隔离 nsmb.conf 失败") }
        return ok
    }

    /// 认证期短窗写含密码的完整 nsmb.conf：必须 0600 原子写，且旧文件非 0600 时拒绝写入
    private func writeSMBRcfileWithPassword(_ password: String) -> Bool {
        let content = ProtocolLogic.smbfsRcfileWithPassword(
            host: profile.host, port: profile.port, password: password
        )
        return SMBHomeFiles.writeAtomic(content, to: smbRcURL)
    }

    /// 按真实认证/挂载状态把 nsmb.conf 原子覆写为无密码模板（仅 queue 内调用）。
    private func scrubSMBPassword() {
        guard isSMB else { return }
        smbPasswordMountPID = 0
        smbPasswordScrubbed = true
        _ = writeSMBRcfile()
    }

    /// 确认 mount_smbfs 退出或认证成功后立即擦除，不再等待固定 0.4s 窗口。
    /// 检测到 mount_smbfs 仍在认证时启动有界超时兜底，防止孤儿进程导致密码长期落盘。
    private func scrubSMBPasswordIfMountFinished() {
        guard isSMB, smbPasswordMountPID != 0, !smbPasswordScrubbed else { return }
        if !Self.isProcessAlive(smbPasswordMountPID) || isVolumeMounted() {
            scrubSMBPassword()
            return
        }
        let pid = smbPasswordMountPID
        let deadline = Date().addingTimeInterval(Self.smbPasswordTimeout)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.smbPasswordTimeout) { [weak self] in
            self?.queue.async {
                guard self?.smbPasswordMountPID == pid, !(self?.smbPasswordScrubbed ?? true) else { return }
                if !Self.isProcessAlive(pid) || (self?.isVolumeMounted() ?? false) || Date() >= deadline {
                    self?.scrubSMBPassword()
                }
            }
        }
    }

    private func clearSMBPasswordNow() {
        guard isSMB else { return }
        if smbPasswordMountPID != 0 { kill(smbPasswordMountPID, SIGTERM) }
        scrubSMBPassword()
    }

    /// 有界探测进程是否存活（kill(pid, 0)），避免把已退出进程误判为仍在认证
    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// SMB 传输就绪：隔离 nsmb.conf 已存在且权限仍为 0700/0600。
    /// 不要求卷已挂载，确保卸载后 tick 仍能进入自动重挂分支。
    private func isSMBTransportReady() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: smbRcURL.path)
            && SMBHomeFiles.isPrivateFile(smbHomeURL, mode: 0o700)
            && SMBHomeFiles.isPrivateFile(smbRcURL, mode: 0o600)
    }

    /// SMB 真实健康检查：传输就绪且挂载存在并可读。
    /// SFTP 真实健康检查：rclone 守护进程在跑 + 回环端口可读 + 挂载点是 webdav（与 746485d 一致）。
    private func isServiceHealthy() -> Bool {
        if isSMB {
            return isSMBTransportReady() && isVolumeMounted() && isMountReadable()
        }
        return isDaemonUp() && isVolumeMounted()
    }

    private func waitForService(timeout: TimeInterval) -> Bool {
        if isSMB { return isSMBTransportReady() }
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

        // 子进程日志同样使用 O_APPEND，避免 seekToEndOfFile 产生的陈旧文件偏移覆盖 App 日志行
        var fh: FileHandle?
        let logFD = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        if logFD >= 0 {
            let handle = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
            fh = handle
            p.standardOutput = handle
            p.standardError = handle
        }
        do {
            try p.run()
            BoundedProcess.register(p)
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
        if let d = rcloneProc {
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
        if let probe = Self.mountProbeForTesting { return probe(mountPoint) }
        return Self.isPathMounted(mountPoint)
    }

    /// 判断路径当前是否挂载着本 app 支持的 smbfs/webdav 卷（普通目录不算挂载）。
    static func isPathMounted(_ path: String) -> Bool {
        var fs = statfs()
        if statfs(path, &fs) != 0 { return false }
        let type = withUnsafeBytes(of: fs.f_fstypename) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return expectedFSTypes.contains(type)
    }

    /// 真实可读性检查：仅 SMB 使用，有界超时避免卡死的目录枚举拖死主线程/队列。
    /// SFTP 保持 746485d 的判定，不要求目录非空（健康空目录不得反复卸载重挂）。
    private func isMountReadable() -> Bool {
        if let probe = Self.readableProbeForTesting { return probe(mountPoint) }
        let timeout: TimeInterval = 5.0
        let sem = DispatchSemaphore(value: 0)
        var readable = false
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            // 能列举目录即视为可读；空目录同样是健康目录
            let items = try? fm.contentsOfDirectory(atPath: self.mountPoint)
            readable = items != nil || fm.isReadableFile(atPath: self.mountPoint)
            sem.signal()
        }
        return sem.wait(timeout: .now() + timeout) == .success && readable
    }

    @discardableResult
    private func doMount() -> Bool {
        mountFailureMessage = nil
        // 已挂载时同样要求有界可读性检查，避免卡死的 smbfs 被误判为就绪
        if isVolumeMounted() {
            if isSMB && !isMountReadable() {
                // 刚挂载/大目录首次枚举可能超出单次检查窗口：先在宽限期轮询可读性，
                // 宽限期后仍不可读才强制卸载，避免误卸健康挂载点。
                appendLog("挂载点暂不可读，等待宽限期确认（\(Int(Self.smbMountReadyTimeout)) 秒）")
                if waitForSMBMountReady(timeout: Self.smbMountReadyTimeout) {
                    Self.invalidateUnmountRetry(for: mountPoint, reason: "挂载已恢复可读",
                                                log: { [weak self] msg in self?.appendLog(msg) })
                    ensureDesktopAliasIfNeeded()
                    return true
                }
                appendLog("挂载点在宽限期后仍不可读，准备强制卸载")
                let unmountResult = performUmount(cancelIfReadable: true)
                switch unmountResult.outcome {
                case .cancelledHealthy:
                    // 卸载前卷已恢复可读/挂载变化：按健康挂载处理，不得继续卸载或误报失败
                    Self.invalidateUnmountRetry(for: mountPoint, reason: "挂载已恢复可读",
                                                log: { [weak self] msg in self?.appendLog(msg) })
                    ensureDesktopAliasIfNeeded()
                    return true
                case .unmounted:
                    break
                case .failed:
                    let msg: String
                    switch unmountResult.retryResult {
                    case .scheduled?:
                        msg = L("SMB 卸载超时：已转后台重试，请检查 NAS 网络与响应")
                    case .skippedExisting?:
                        msg = L("SMB 卸载未完成：已有后台重试在进行，请稍后重试")
                    case .skippedExhausted?:
                        msg = L("SMB 卸载未完成：同一挂载已执行完有界重试，请检查 NAS 连接并手动重新卸载/重连")
                    case .skippedInvalidated?, nil:
                        msg = L("SMB 卸载失败：无法确认挂载卷身份或已取消后台重试，请检查 NAS 连接")
                    }
                    mountFailureMessage = msg
                    publish { self.message = msg }
                    return false
                }
            } else {
                Self.invalidateUnmountRetry(for: mountPoint, reason: "挂载已恢复可读",
                                            log: { [weak self] msg in self?.appendLog(msg) })
                ensureDesktopAliasIfNeeded()
                return true
            }
        }
        // SMB 不依赖本地 WebDAV 守护：直接检查隔离 HOME 的 nsmb.conf 是否已就绪。
        // 注意不能调用 waitDaemon()：它对 SMB 等价于 isServiceHealthy()，在尚未挂载时必然为 false，
        // 会把 doSMBMount() 永久挡在门外（历史缺陷：日志固定报“凭据或 nsmb.conf 未就绪”）。
        guard isSMB || waitDaemon(timeout: 10) else {
            appendLog(isSMB ? "SMB 挂载跳过：隔离 nsmb.conf 未就绪"
                            : "挂载跳过：本地 WebDAV 端口 10 秒内未就绪")
            return false
        }
        guard !isSMB || writeSMBRcfile() else {
            appendLog("SMB 挂载跳过：隔离 nsmb.conf 未就绪")
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Self.mountsRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)

        return isSMB ? doSMBMount() : doWebDAVMount()
    }

    /// 原生 smbfs 挂载：密码只从钥匙串读入，0600 原子写隔离 HOME 的 nsmb.conf；
    /// 钥匙串“未设置凭据”(notFound) 才走 guest/匿名挂载；读取失败(failed) 必须报错，绝不静默 guest。
    /// mount_smbfs 认证完成/进程退出后立即原子覆写为无密码模板，并有超时与退出兜底；
    /// 子进程 argv 与环境变量中没有任何密码，不使用未证实有效的 NSMB_CONF。
    private func doSMBMount() -> Bool {
        let keychainResult = SMBKeychain.readResult(for: remoteName)
        let decision = ProtocolLogic.credentialDecision(
            from: keychainResult,
            credentialPending: profile.smbCredentialPending
        )
        let password: String
        let hasPassword: Bool
        switch decision {
        case .readFailed:
            let msg = L("读取 SMB 凭据失败，请重新输入密码并保存")
            mountFailureMessage = msg
            appendLog("SMB 挂载：读取钥匙串凭据失败或凭据待保存，拒绝静默降级为 guest")
            publish { self.message = msg }
            return false
        case .useGuest:
            appendLog("SMB 挂载：未设置已保存凭据，尝试 guest/匿名挂载")
            password = ""
            hasPassword = false
        case .usePassword(let saved):
            password = saved
            hasPassword = true
        }
        if hasPassword {
            guard writeSMBRcfileWithPassword(password) else {
                let msg = L("读取 SMB 凭据失败，请重新输入密码并保存")
                mountFailureMessage = msg
                appendLog("SMB 凭据写入隔离 nsmb.conf 失败（权限校验未通过）")
                publish { self.message = msg }
                return false
            }
        } else {
            guard writeSMBRcfile() else {
                appendLog("SMB 无密码挂载：隔离 nsmb.conf 未就绪")
                return false
            }
        }
        // 无论成功、失败或超时，退出时必定覆写为无密码模板
        defer { scrubSMBPassword() }

        // 无密码时用 guest 作为 SMB 用户名；有密码时沿用配置中的用户名
        let mountUser = hasPassword ? profile.username : "guest"
        let source = ProtocolLogic.smbfsMountSource(
            host: profile.host,
            port: profile.port,
            username: mountUser,
            share: profile.smbShare,
            remotePath: profile.remotePath
        )
        let args = ProtocolLogic.smbfsArguments(mountSource: source, mountPoint: mountPoint)
        // getenv("HOME") 决定 macOS SMBClient 读取哪个 nsmb.conf；不修改用户真实 ~/Library/Preferences/nsmb.conf
        let env = ["HOME": smbHomeURL.path]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount_smbfs")
        p.arguments = args
        p.environment = BoundedProcess.cleanEnvironment(env)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            appendLog("mount_smbfs 启动失败: \(error)")
            return false
        }
        BoundedProcess.register(p)
        // 记录真实 mount_smbfs PID：进程退出/认证成功后立即擦除，超时兜底防止孤儿进程留密码。
        smbPasswordMountPID = p.processIdentifier
        smbPasswordScrubbed = false
        scrubSMBPasswordIfMountFinished()
        let r = BoundedProcess.waitForExit(p, timeout: Self.smbMountTimeout)
        // 进程已确认退出（或超时被终止）：此时立即擦除，不再等任何固定延迟
        scrubSMBPassword()
        if !r {
            // 超时/未能确认退出时绝不阻塞读取 pipe（子进程仍存活会无限阻塞）
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            let msg = L("SMB 挂载超时，已终止以避免 Finder 卡死")
            mountFailureMessage = msg
            appendLog("mount_smbfs 超时，已终止（避免 Finder 卡死）")
            publish { self.message = msg }
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()
        let output = String(data: data, encoding: .utf8) ?? ""
        let exitStatus = p.terminationStatus
        // mount_smbfs 退出码 0 时卷在刚挂载瞬间可能尚未出现在检查窗口内或首次目录枚举超时：
        // 有界轮询等待就绪，避免把成功命令误记为“mount_smbfs 失败，退出码 0”。
        let ready = exitStatus == 0
            ? waitForSMBMountReady(timeout: Self.smbMountReadyTimeout)
            : (isVolumeMounted() && isMountReadable())
        switch ProtocolLogic.smbPostMountOutcome(exitStatus: exitStatus, ready: ready) {
        case .mounted:
            Self.invalidateUnmountRetry(for: mountPoint, reason: "SMB 新挂载成功",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            ensureDesktopAliasIfNeeded()
            appendLog("已挂载 \(mountPoint) (smbfs) source=\(source)")
            return true
        case .pendingAfterSuccess:
            let msg = L("SMB 挂载尚未就绪，稍后自动重试")
            mountFailureMessage = msg
            appendLog("mount_smbfs 退出码 0，挂载点在 \(Int(Self.smbMountReadyTimeout)) 秒内未就绪，交由周期检查确认")
            publish { self.message = msg }
            return false
        case .failed:
            let hint = Self.smbErrorHint(from: output, status: exitStatus)
            mountFailureMessage = L(hint)
            appendLog("mount_smbfs 失败，退出码 \(exitStatus)")
            publish { self.message = L(hint) }
            return false
        }
    }

    /// mount_smbfs 成功退出后，在有界窗口内轮询 mount+readable；首次枚举超时不算失败，继续重试直到窗口结束。
    private func waitForSMBMountReady(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if isVolumeMounted() && isMountReadable() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: Self.smbMountReadyPollInterval)
        }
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
            return "SMB 连接超时：检查网络与 NAS 的 SMB 端口"
        }
        if text.contains("no route") || text.contains("connection refused") || text.contains("could not connect") {
            return "SMB 服务未就绪：检查 NAS 的 SMB 开关与端口"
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
        BoundedProcess.register(p)
        if !BoundedProcess.waitForExit(p, timeout: 12) {
            appendLog("mount_webdav 超时，已终止")
            return false
        }
        Thread.sleep(forTimeInterval: 0.6)
        let ok = isVolumeMounted() && isMountReadable()
        if ok {
            Self.invalidateUnmountRetry(for: mountPoint, reason: "WebDAV 新挂载成功",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            ensureDesktopAliasIfNeeded()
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

    private struct PerformUmountResult {
        let outcome: ForceUnmountOutcome
        let retryResult: UnmountRetryScheduleResult?
    }

    @discardableResult
    private func performUmount(cancelIfReadable: Bool = false) -> PerformUmountResult {
        guard isVolumeMounted() else {
            // umount 失败或挂载点已消失时，仍清掉可能残留的桌面软链与子目录软链
            Self.invalidateUnmountRetry(for: mountPoint, reason: "挂载点已不存在",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            removeDesktopAlias()
            removeSMBSubAlias()
            return PerformUmountResult(outcome: .unmounted, retryResult: nil)
        }
        var outcome: ForceUnmountOutcome
        var retryResult: UnmountRetryScheduleResult?
        if let hook = Self.forceUnmountHookForTesting {
            outcome = hook(mountPoint) ? .unmounted : .failed
            // 测试钩子仅模拟前景尝试失败；保持既有“已转后台”提示语义（不实际启动重试）。
            if outcome == .failed { retryResult = .scheduled }
        } else {
            let cancelIf: (() -> Bool)? = cancelIfReadable ? { [weak self] in
                guard let self = self else { return true }
                return self.isVolumeMounted() && self.isMountReadable()
            } : nil
            outcome = Self.forceUnmount(
                path: mountPoint,
                umountExecutable: Self.umountExecutableOverrideForTesting ?? "/sbin/umount",
                diskutilExecutable: Self.diskutilExecutableOverrideForTesting ?? "/usr/sbin/diskutil",
                isMounted: { [weak self] _ in self?.isVolumeMounted() ?? false },
                log: { [weak self] msg in self?.appendLog(msg) },
                isSMB: isSMB,
                cancelIf: cancelIf,
                onRetryScheduleResult: { retryResult = $0 }
            )
        }
        switch outcome {
        case .unmounted:
            Self.invalidateUnmountRetry(for: mountPoint, reason: "卸载成功",
                                        log: { [weak self] msg in self?.appendLog(msg) })
            removeSMBSubAlias()
            removeDesktopAlias()
            appendLog("已卸载 \(mountPoint)")
        case .cancelledHealthy:
            // 卷已恢复健康或挂载身份变化：禁止清理桌面/子目录软链，不记录已卸载或失败卸载。
            appendLog("卸载已取消 \(mountPoint)：卷已恢复可读/健康或挂载身份已变化，保留桌面软链")
        case .failed:
            removeSMBSubAlias()
            removeDesktopAlias()
            switch retryResult {
            case .scheduled?:
                appendLog(isSMB ? "卸载未完成 \(mountPoint)：已转后台有界重试，请检查 NAS 网络与响应"
                                : "卸载未完成 \(mountPoint)：已转后台有界重试，请稍后重试")
            case .skippedExisting?:
                appendLog("卸载未完成 \(mountPoint)：已有后台卸载重试在进行，未重复调度")
            case .skippedExhausted?:
                appendLog("卸载未完成 \(mountPoint)：同一挂载已执行完有界重试，未再排队（可手动重新卸载/重连）")
            case .skippedInvalidated?:
                appendLog("卸载未完成 \(mountPoint)：卸载已失效，未启动后台重试")
            case nil:
                appendLog("卸载未完成 \(mountPoint)：未启动后台重试（详见上方日志）")
            }
        }
        return PerformUmountResult(outcome: outcome, retryResult: retryResult)
    }

    private enum UnmountAttemptOutcome {
        case unmounted
        case timedOut
        case failed
        case cancelled(String)
    }

    /// 单次有界强制卸载尝试：umount 超时立即终止回收并返回（不再同步叠加 diskutil 阻塞）；
    /// 仅 umount 正常失败且仍挂载时才尝试 diskutil unmount force。
    /// 每次启动外部命令（umount 与 diskutil）前都在路径锁内调用 validate 重新校验；
    /// 返回非 nil 取消原因时立即返回 .cancelled，绝不启动后续子进程。
    private static func performUnmountAttempt(
        path: String,
        umountExecutable: String,
        diskutilExecutable: String,
        umountTimeout: TimeInterval,
        diskutilTimeout: TimeInterval,
        isMounted: (String) -> Bool,
        validate: () -> String?,
        log: (String) -> Void
    ) -> UnmountAttemptOutcome {
        guard isMounted(path) else { return .unmounted }
        if let reason = validate() { return .cancelled(reason) }
        let r = BoundedProcess.run(executable: umountExecutable, arguments: [path], timeout: umountTimeout)
        if r.timedOut {
            log("umount 超时（\(Int(umountTimeout)) 秒）：已终止并回收子进程 \(path)")
        }
        if !isMounted(path) { return .unmounted }
        if r.timedOut { return .timedOut }
        if let reason = validate() { return .cancelled(reason) }
        let d = BoundedProcess.run(executable: diskutilExecutable,
                                   arguments: ["unmount", "force", path],
                                   timeout: diskutilTimeout)
        if d.timedOut {
            log("diskutil unmount force 超时（\(Int(diskutilTimeout)) 秒）：已终止并回收子进程 \(path)")
        }
        if !isMounted(path) { return .unmounted }
        return d.timedOut ? .timedOut : .failed
    }

    /// 有界强制卸载：前景尝试超时/失败时，转入后台固定次数有界重试并上报可操作错误。
    /// 同一路径卸载操作由 unmountPathLock 串行化，避免前景与后台并发 umount / diskutil。
    /// 返回 .unmounted / .cancelledHealthy（卷恢复健康或挂载身份变化，需保留桌面软链）/ .failed。
    @discardableResult
    static func forceUnmount(
        path: String,
        umountExecutable: String = "/sbin/umount",
        diskutilExecutable: String = "/usr/sbin/diskutil",
        umountTimeout: TimeInterval = ServerMount.umountTimeout,
        diskutilTimeout: TimeInterval = ServerMount.diskutilUnmountTimeout,
        backgroundRetries: Int = ServerMount.unmountBackgroundRetries,
        retryDelay: TimeInterval = ServerMount.unmountRetryDelay,
        isMounted: @escaping (String) -> Bool = { ServerMount.isPathMounted($0) },
        log: @escaping (String) -> Void = { _ in },
        isSMB: Bool = true,
        cancelIf: (() -> Bool)? = nil,
        onRetryScheduleResult: ((UnmountRetryScheduleResult) -> Void)? = nil
    ) -> ForceUnmountOutcome {
        if let hook = forceUnmountHookForTesting {
            return hook(path) ? .unmounted : .failed
        }
        let lock = unmountPathLock(for: path)
        lock.lock()
        // P2-3: 在路径锁内、首次 attempt 前采样并保存目标卷身份；后续仅在仍为同一卷时调度后台重试。
        let targetIdentity = currentMountIdentity(path)
        let attemptGeneration = currentUnmountGeneration(for: path)
        let validate: () -> String? = {
            if cancelIf?() == true {
                return isSMB
                    ? "SMB 前景卸载已取消：\(path) 已恢复可读/健康，不再需要卸载"
                    : "前景卸载已取消：\(path) 已恢复可读/健康，不再需要卸载"
            }
            guard currentUnmountGeneration(for: path) == attemptGeneration else {
                return isSMB
                    ? "SMB 前景卸载已取消：\(path) 卸载已失效"
                    : "前景卸载已取消：\(path) 卸载已失效"
            }
            guard isMounted(path) else {
                return isSMB
                    ? "SMB 前景卸载已取消：\(path) 已不再挂载"
                    : "前景卸载已取消：\(path) 已不再挂载"
            }
            if let targetIdentity = targetIdentity {
                guard let current = currentMountIdentity(path), current == targetIdentity else {
                    return isSMB
                        ? "SMB 前景卸载已取消：\(path) 挂载身份已变化（可能已重新挂载或换成其它卷）"
                        : "前景卸载已取消：\(path) 挂载身份已变化（可能已重新挂载或换成其它卷）"
                }
            }
            return nil
        }
        let attempt = performUnmountAttempt(
            path: path,
            umountExecutable: umountExecutable,
            diskutilExecutable: diskutilExecutable,
            umountTimeout: umountTimeout,
            diskutilTimeout: diskutilTimeout,
            isMounted: isMounted,
            validate: validate,
            log: log
        )
        switch attempt {
        case .unmounted:
            lock.unlock()
            invalidateUnmountRetry(for: path, reason: "卸载成功", log: log)
            return .unmounted
        case .cancelled(let reason):
            lock.unlock()
            invalidateUnmountRetry(for: path, reason: "前景卸载已取消", log: log)
            log(reason)
            return .cancelledHealthy
        case .timedOut, .failed:
            // 关闭“最后一个子进程执行期间被 invalidate”的窗口：即使 attempt 已结束失败，
            // 只要取消序号已变化，前景也不得再调度新的后台重试链。
            if currentUnmountGeneration(for: path) != attemptGeneration {
                lock.unlock()
                invalidateUnmountRetry(for: path, reason: "前景卸载已取消", log: log)
                log(isSMB ? "SMB 前景卸载已取消：\(path) 卸载已失效（挂载状态已变化）"
                          : "前景卸载已取消：\(path) 卸载已失效（挂载状态已变化）")
                return .cancelledHealthy
            }
            if backgroundRetries <= 0 {
                lock.unlock()
                log(isSMB ? "SMB 卸载失败或超时：\(path) 仍被占用，请退出占用程序并检查 NAS 网络后重试"
                          : "卸载失败或超时：\(path) 仍被占用，请退出占用程序后重试")
                return .failed
            }
            // 仍在路径锁内确认目标卷身份未变化；nil / 已变化 / 已不再挂载均不调度后台重试。
            var scheduleIdentity: MountIdentity?
            var skipReason: String?
            if let targetIdentity = targetIdentity {
                let current = currentMountIdentity(path)
                if current == targetIdentity && isMounted(path) {
                    scheduleIdentity = targetIdentity
                } else {
                    skipReason = isSMB
                        ? "SMB 挂载卷身份已变化或无法确认：已取消后台卸载重试 \(path)"
                        : "挂载卷身份已变化或无法确认：已取消后台卸载重试 \(path)"
                }
            } else {
                skipReason = isSMB
                    ? "SMB 无法确认挂载卷身份：已取消后台卸载重试 \(path)"
                    : "无法确认挂载卷身份：已取消后台卸载重试 \(path)"
            }
            lock.unlock()
            guard let identity = scheduleIdentity else {
                log(skipReason ?? (isSMB ? "SMB 无法确认挂载卷身份：已取消后台卸载重试 \(path)"
                                          : "无法确认挂载卷身份：已取消后台卸载重试 \(path)"))
                return .failed
            }
            let scheduleResult = scheduleUnmountRetry(
                path: path,
                expectedGeneration: attemptGeneration,
                remaining: backgroundRetries,
                delay: retryDelay,
                identity: identity,
                cancelIf: cancelIf,
                umountExecutable: umountExecutable,
                diskutilExecutable: diskutilExecutable,
                umountTimeout: umountTimeout,
                diskutilTimeout: diskutilTimeout,
                isSMB: isSMB,
                isMounted: isMounted,
                log: log
            )
            onRetryScheduleResult?(scheduleResult)
            switch scheduleResult {
            case .scheduled:
                log(isSMB ? "SMB 卸载超时：已转后台有界重试（最多 \(backgroundRetries) 次），请检查 NAS 网络与响应"
                          : "卸载超时：已转后台有界重试（最多 \(backgroundRetries) 次），请稍后重试")
            case .skippedExisting:
                log(isSMB ? "SMB 卸载未完成：\(path) 已有后台卸载重试在进行，未重复调度"
                          : "卸载未完成：\(path) 已有后台卸载重试在进行，未重复调度")
            case .skippedExhausted:
                log(isSMB ? "SMB 卸载未完成：同一挂载 \(path) 已执行完有界重试，不再重复调度（手动重新卸载/重连可再次尝试）"
                          : "卸载未完成：同一挂载 \(path) 已执行完有界重试，不再重复调度（手动重新卸载/重连可再次尝试）")
            case .skippedInvalidated:
                invalidateUnmountRetry(for: path, reason: "前景卸载已取消", log: log)
                log(isSMB ? "SMB 前景卸载已取消：\(path) 卸载已失效（挂载状态已变化）"
                          : "前景卸载已取消：\(path) 卸载已失效（挂载状态已变化）")
                return .cancelledHealthy
            }
            return .failed
        }
    }

    /// 每路径一张卸载串行锁（懒创建）。
    private static func unmountPathLock(for path: String) -> NSLock {
        unmountPathLockTable.lock()
        defer { unmountPathLockTable.unlock() }
        if let lock = unmountPathLocks[path] { return lock }
        let lock = NSLock()
        unmountPathLocks[path] = lock
        return lock
    }

    /// 当前路径挂载卷身份：statfs 的 f_fsid + f_fstypename + f_mntfromname。
    static func currentMountIdentity(_ path: String) -> MountIdentity? {
        if let provider = mountIdentityProviderForTesting { return provider(path) }
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let fsid: UInt64 = withUnsafeBytes(of: fs.f_fsid) { raw in
            var value: UInt64 = 0
            for (idx, byte) in raw.enumerated() where idx < 8 {
                value |= UInt64(byte) << (8 * UInt64(idx))
            }
            return value
        }
        return MountIdentity(
            fsid: fsid,
            fstype: fixedCString(of: fs.f_fstypename),
            mntfrom: fixedCString(of: fs.f_mntfromname)
        )
    }

    private static func fixedCString<T>(of value: T) -> String {
        withUnsafeBytes(of: value) { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
    }

    /// 取消序号（路径锁 → retry 锁顺序内读取）：在每路径锁内用于前景 attempt 的命令前校验。
    private static func currentUnmountGeneration(for path: String) -> Int {
        unmountRetryLock.lock()
        defer { unmountRetryLock.unlock() }
        return unmountRetryGeneration[path, default: 0]
    }

    /// 测试专用：读取当前取消序号，验证 invalidate 在等待进行中 attempt 前已原子生效。
    static func unmountRetryGenerationForTesting(_ path: String) -> Int {
        currentUnmountGeneration(for: path)
    }

    /// 测试专用：查询该路径当前是否存在已排队的后台卸载重试计划。
    static func hasScheduledUnmountRetryForTesting(_ path: String) -> Bool {
        unmountRetryLock.lock()
        defer { unmountRetryLock.unlock() }
        return unmountRetryScheduled[path] != nil
    }

    /// 使该路径旧的后台重试链失效：先在 retry 锁内递增 generation / 移除计划 / 清耗尽标记，
    /// 让持路径锁的进行中 attempt 在下一次子进程校验时必然失败；再获取同一路径锁等待其退出临界区，
    /// 保证返回后不再有旧 attempt 启动新子进程。锁顺序始终为 path lock → retry lock（无反转/重入）。
    static func invalidateUnmountRetry(for path: String, reason: String, log: ((String) -> Void)? = nil) {
        unmountRetryLock.lock()
        unmountRetryGeneration[path, default: 0] += 1
        let hadPlan = unmountRetryScheduled.removeValue(forKey: path) != nil
        unmountRetryExhausted.removeValue(forKey: path)
        unmountRetryLock.unlock()
        let lock = unmountPathLock(for: path)
        lock.lock()
        lock.unlock()
        if hadPlan { log?("已取消 \(path) 的后台卸载重试：\(reason)") }
    }

    private static func isUnmountRetryPlanValid(path: String, token: UUID, generation: Int) -> Bool {
        unmountRetryLock.lock()
        defer { unmountRetryLock.unlock() }
        guard let plan = unmountRetryScheduled[path],
              plan.token == token,
              plan.generation == generation,
              unmountRetryGeneration[path, default: 0] == generation else { return false }
        return true
    }

    /// 后台重试取消（身份变化 / 已恢复可读）：只移除计划并记日志，不执行任何 umount。
    private static func cancelUnmountRetryPlan(path: String, token: UUID,
                                               log: (String) -> Void, message: String) {
        unmountRetryLock.lock()
        let owned = unmountRetryScheduled[path]?.token == token
        if owned {
            unmountRetryScheduled.removeValue(forKey: path)
        }
        unmountRetryLock.unlock()
        // 计划可能已被 invalidate 移除（owned == false）；仍要记录本次后台取消，
        // 不能静默吞掉，否则无法解释子进程为何未继续启动。
        log(owned ? message : "\(message)（计划此前已被取消）")
    }

    private static func finishUnmountRetry(path: String, token: UUID, identity: MountIdentity,
                                           succeeded: Bool, log: (String) -> Void, message: String) {
        unmountRetryLock.lock()
        var owned = false
        if let plan = unmountRetryScheduled[path], plan.token == token {
            unmountRetryScheduled.removeValue(forKey: path)
            if !succeeded { unmountRetryExhausted[path] = identity }
            owned = true
        }
        unmountRetryLock.unlock()
        if owned { log(message) }
    }

    /// 后台有界重试：同一路径只允许一条重试链，最多 remaining 次，不无限重试/不阻塞调用队列。
    /// 同一卷身份耗尽一次链后不再重复调度（tick 周期性调用也不会无限重排）。
    /// 返回真实调度结果，调用方据此记录一致文案（不先报“已转后台”再报“不再重复调度”）。
    private static func scheduleUnmountRetry(
        path: String,
        expectedGeneration: Int,
        remaining: Int,
        delay: TimeInterval,
        identity: MountIdentity,
        cancelIf: (() -> Bool)?,
        umountExecutable: String,
        diskutilExecutable: String,
        umountTimeout: TimeInterval,
        diskutilTimeout: TimeInterval,
        isSMB: Bool,
        isMounted: @escaping (String) -> Bool,
        log: @escaping (String) -> Void
    ) -> UnmountRetryScheduleResult {
        let token = UUID()
        unmountRetryLock.lock()
        guard unmountRetryGeneration[path, default: 0] == expectedGeneration else {
            unmountRetryLock.unlock()
            return .skippedInvalidated
        }
        if unmountRetryScheduled[path] != nil {
            unmountRetryLock.unlock()
            return .skippedExisting
        }
        if let exhausted = unmountRetryExhausted[path], exhausted == identity {
            unmountRetryLock.unlock()
            return .skippedExhausted
        }
        if unmountRetryExhausted[path] != nil {
            unmountRetryExhausted.removeValue(forKey: path)
        }
        let generation = unmountRetryGeneration[path, default: 0]
        unmountRetryScheduled[path] = UnmountRetryPlan(
            token: token, generation: generation, identity: identity, cancelIf: cancelIf
        )
        unmountRetryLock.unlock()
        runUnmountRetryStep(
            path: path,
            token: token,
            generation: generation,
            identity: identity,
            cancelIf: cancelIf,
            remaining: remaining,
            delay: delay,
            umountExecutable: umountExecutable,
            diskutilExecutable: diskutilExecutable,
            umountTimeout: umountTimeout,
            diskutilTimeout: diskutilTimeout,
            isSMB: isSMB,
            isMounted: isMounted,
            log: log
        )
        return .scheduled
    }

    private static func runUnmountRetryStep(
        path: String,
        token: UUID,
        generation: Int,
        identity: MountIdentity,
        cancelIf: (() -> Bool)?,
        remaining: Int,
        delay: TimeInterval,
        umountExecutable: String,
        diskutilExecutable: String,
        umountTimeout: TimeInterval,
        diskutilTimeout: TimeInterval,
        isSMB: Bool,
        isMounted: @escaping (String) -> Bool,
        log: @escaping (String) -> Void
    ) {
        let prefix = isSMB ? "SMB 后台重试" : "后台重试"
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay)) {
            guard isUnmountRetryPlanValid(path: path, token: token, generation: generation) else { return }
            let lock = unmountPathLock(for: path)
            lock.lock()
            defer { lock.unlock() }
            guard isUnmountRetryPlanValid(path: path, token: token, generation: generation) else { return }
            // 与前景 validate 一致：先执行可能阻塞数秒的 cancelIf；返回后紧邻子进程启动前
            // 立即重新校验全部快速状态（计划 token/generation、是否仍挂载、卷身份），
            // 避免慢 cancelIf 窗口内状态变化后仍启动 umount/diskutil。
            let validate: () -> String? = {
                if cancelIf?() == true {
                    return "\(prefix)已取消：\(path) 已恢复可读/健康，不再需要卸载"
                }
                guard isUnmountRetryPlanValid(path: path, token: token, generation: generation) else {
                    return "\(prefix)已取消：\(path) 的后台重试链已失效（token/generation 不匹配）"
                }
                guard isMounted(path) else {
                    return "\(prefix)已取消：\(path) 已不再挂载"
                }
                guard let current = currentMountIdentity(path), current == identity else {
                    return "\(prefix)已取消：\(path) 挂载身份已变化（可能已重新挂载或换成其它卷）"
                }
                return nil
            }
            let outcome = performUnmountAttempt(
                path: path,
                umountExecutable: umountExecutable,
                diskutilExecutable: diskutilExecutable,
                umountTimeout: umountTimeout,
                diskutilTimeout: diskutilTimeout,
                isMounted: isMounted,
                validate: validate,
                log: log
            )
            switch outcome {
            case .unmounted:
                finishUnmountRetry(path: path, token: token, identity: identity, succeeded: true,
                                   log: log, message: "\(prefix)卸载成功 \(path)")
            case .cancelled(let reason):
                cancelUnmountRetryPlan(path: path, token: token, log: log, message: reason)
            case .timedOut, .failed:
                if remaining > 1 {
                    runUnmountRetryStep(
                        path: path,
                        token: token,
                        generation: generation,
                        identity: identity,
                        cancelIf: cancelIf,
                        remaining: remaining - 1,
                        delay: delay,
                        umountExecutable: umountExecutable,
                        diskutilExecutable: diskutilExecutable,
                        umountTimeout: umountTimeout,
                        diskutilTimeout: diskutilTimeout,
                        isSMB: isSMB,
                        isMounted: isMounted,
                        log: log
                    )
                } else {
                    finishUnmountRetry(
                        path: path,
                        token: token,
                        identity: identity,
                        succeeded: false,
                        log: log,
                        message: isSMB
                            ? "SMB 卸载后台重试仍失败：挂载点 \(path) 仍被占用，请检查 NAS 连接并在访达中退出占用程序"
                            : "卸载后台重试仍失败：挂载点 \(path) 仍被占用，请退出占用程序后重试"
                    )
                }
            }
        }
    }

    /// 桌面软链目标：SMB 有子目录时先建挂载点内的软链，桌面指向该软链；
    /// 卸载时随挂载点一起消失，且 removeSMBSubAlias 幂等清理。
    private var aliasTarget: String {
        if isSMB, let target = ProtocolLogic.smbAliasTargetPath(
            mountPoint: mountPoint, remotePath: profile.remotePath
        ), FileManager.default.fileExists(atPath: target) {
            return smbSubAliasPath
        }
        return mountPoint
    }

    private func makeDesktopAlias() {
        if isSMB {
            if let target = ProtocolLogic.smbAliasTargetPath(
                mountPoint: mountPoint, remotePath: profile.remotePath
            ) {
                if ProtocolLogic.cleanSMBAliasSubpath(profile.remotePath) == nil {
                    removeSMBSubAlias()
                } else {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: target) {
                        Self.removeAlias(at: URL(fileURLWithPath: smbSubAliasPath))
                        try? fm.createSymbolicLink(atPath: smbSubAliasPath, withDestinationPath: target)
                    } else {
                        removeSMBSubAlias()
                    }
                }
            } else {
                removeSMBSubAlias()
            }
        }
        let link = desktopAlias
        Self.removeAlias(at: link)
        try? FileManager.default.createSymbolicLink(at: link,
                                                    withDestinationURL: URL(fileURLWithPath: aliasTarget))
    }

    /// 确保桌面软链存在且指向当前应有目标；仅缺失或指向错误时重建，避免健康 tick 每次抖动软链。
    /// 首次挂载检查超时、健康挂载 tick、重复挂载路径统一走这里补建桌面软链。
    func ensureDesktopAliasIfNeeded() {
        let fm = FileManager.default
        let expected = aliasTarget
        if let dest = try? fm.destinationOfSymbolicLink(atPath: desktopAlias.path), dest == expected {
            if isSMB, ProtocolLogic.cleanSMBAliasSubpath(profile.remotePath) != nil {
                if fm.fileExists(atPath: expected) { return }
                // 子目录软链缺失/悬空：重建子目录软链与桌面软链
                makeDesktopAlias()
                return
            }
            return
        }
        makeDesktopAlias()
    }

    func removeDesktopAlias() {
        Self.removeAlias(at: desktopAlias)
    }

    private func removeSMBSubAlias() {
        Self.removeAlias(at: URL(fileURLWithPath: smbSubAliasPath))
    }

    private static func removeAlias(at url: URL) {
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            try? fm.removeItem(at: url)
        } else if let attrs = try? fm.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            try? fm.removeItem(at: url)
        }
    }

    /// 启动时孤儿检查：~/Mounts 下非本 app 配置管理的 smbfs 挂载卸载，
    /// 并清理桌面上指向这些挂载点的残留软链。不触碰用户手动挂载的其它卷。
    /// 必须在后台队列调用：umount 可能阻塞，绝不在主线程或单例初始化期间执行。
    static func cleanOrphanSMBMounts(configuredSlugs: Set<String> = [],
                                     log: @escaping (String) -> Void = { _ in }) {
        let fm = FileManager.default
        let mountsRoot = Self.mountsRoot
        // 统一命名：配置里的 slugBase 与实际挂载点名（uniqueSlug 唯一化后缀）用同一判定
        let known = Set(configuredSlugs.map { $0.lowercased() })
        guard let entries = try? fm.contentsOfDirectory(atPath: mountsRoot) else { return }
        for name in entries {
            let path = "\(mountsRoot)/\(name)"
            var fs = statfs()
            guard statfs(path, &fs) == 0 else { continue }
            let type = withUnsafeBytes(of: fs.f_fstypename) { raw -> String in
                guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
                return String(cString: base)
            }
            guard type == "smbfs" else { continue }
            // 仍在当前配置中的挂载由 ServerMount 自己管理
            if ProtocolLogic.isManagedSMBMount(name: name, configuredSlugs: known) { continue }
            log("清理孤儿 smbfs 挂载 \(path)")
            forceUnmount(path: path, log: log)
            removeDesktopAliasesPointing(to: path)
        }
    }

    private static func removeDesktopAliasesPointing(to path: String) {
        let desktop = desktopRoot
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: desktop.path) else { return }
        for name in entries {
            let url = desktop.appendingPathComponent(name)
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { continue }
            if dest == path || dest.hasPrefix(path + "/") {
                removeAlias(at: url)
            }
        }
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
        // 多台 ServerMount 并发写日志：AppLog 串行队列 + flock + O_APPEND 单行原子写，不丢前缀不交错
        AppLog.append(AppLog.line(s, slug: slug), to: logURL)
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
