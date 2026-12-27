import SwiftUI
import AppKit

final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(model: AppModel, startWithNew: Bool) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(model: model, startWithNew: startWithNew) { [weak self] in self?.close() }
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.title = L("4T FTP 设置")
        w.styleMask = [.titled, .closable, .resizable]
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 820, height: 520))
        w.minSize = NSSize(width: 760, height: 480)
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() { window?.close() }
}

// MARK: - 列表行

struct ServerRow: View {
    @ObservedObject var mount: ServerMount

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: mount.menuIcon)
                .foregroundColor(mount.mounted ? .green : (mount.serverOK ? .secondary : .orange))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(mount.profile.displayName)
                    .lineLimit(1)
                Text(mount.statusShort)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 主界面

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var onClose: () -> Void

    @State private var selectedID: UUID?
    @State private var draft = ServerProfile()
    @State private var editingExisting = false
    @State private var testResult = ""
    @State private var testing = false
    @State private var didInit = false
    @State private var langChoice: AppLang = L10n.shared.setting
    /// 自动发现的共享名列表；下拉选择后仍可直接手填覆盖
    @State private var discoveredShares: [String] = []
    @State private var discoveringShares = false

    init(model: AppModel, startWithNew: Bool, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _selectedID = State(initialValue: startWithNew ? nil : model.mounts.first?.id)
        _editingExisting = State(initialValue: !startWithNew)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear {
            guard !didInit else { return }
            didInit = true
            langChoice = L10n.shared.setting
            if let id = selectedID {
                load(id)
            } else if let first = model.mounts.first {
                selectedID = first.id
                load(first.id)
            } else {
                newDraft()
            }
        }
    }

    // MARK: 左侧列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            if model.mounts.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary)
                    Text(L("还没有添加服务器"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List(selection: $selectedID) {
                    ForEach(model.mounts) { m in
                        ServerRow(mount: m)
                            .tag(m.id as UUID?)
                    }
                }
                .listStyle(.sidebar)
                .onChange(of: selectedID) { newValue in
                    if let id = newValue { load(id) }
                }
            }

            Divider()
            HStack(spacing: 6) {
                Button {
                    newDraft()
                    selectedID = nil
                } label: {
                    Image(systemName: "plus")
                }
                .help(L("添加服务器"))

                Button {
                    deleteSelected()
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selectedID == nil)
                .help(L("删除选中的服务器"))

                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(8)

            Divider()
            HStack(spacing: 6) {
                Text(L("语言"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Picker("", selection: $langChoice) {
                    ForEach(AppLang.allCases) { l in
                        Text(l.label).tag(l)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 118)
                .onChange(of: langChoice) { v in
                    if v != L10n.shared.setting {
                        L10n.shared.setting = v
                        relaunchApp()
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(width: 230)
    }

    // MARK: 右侧表单

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(editingExisting ? L("编辑服务器") : L("添加服务器"))
                    .font(.headline)
                Spacer()
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    label(L("协议"))
                    Picker("", selection: $draft.protocolType) {
                        ForEach(ServerProtocol.allCases) { proto in
                            Text(L(proto.displayKey)).tag(proto)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 320)
                    .onChange(of: draft.protocolType) { proto in
                        applyProtocolDefaults(proto)
                    }
                }
                GridRow {
                    label("")
                    Text(L("SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（默认端口 445，可自定义）。"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                GridRow {
                    label(L("名称"))
                    TextField(L("例如 4T 资料盘、办公室服务器"), text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }
                GridRow {
                    label("")
                    Text(LF("这个名字会成为访达里的卷名：%@", volumePreview))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                GridRow {
                    label(L("地址"))
                    TextField(L("服务器地址或域名"), text: $draft.host)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }
                GridRow {
                    label(L("端口"))
                    TextField("22", value: $draft.port, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                }
                if draft.protocolType == .smb {
                    GridRow {
                        label(L("共享名"))
                        HStack(spacing: 6) {
                            // 下拉选择自动发现的共享；手填内容不在列表中时保留手填值
                            Picker("", selection: $draft.smbShare) {
                                if !draft.smbShare.isEmpty && !discoveredShares.contains(draft.smbShare) {
                                    Text(draft.smbShare).tag(draft.smbShare)
                                }
                                ForEach(discoveredShares, id: \.self) { share in
                                    Text(share).tag(share)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: 180)
                            TextField(L("在 NAS 管理 App 中查看，例如 share"), text: $draft.smbShare)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 130)
                            Button(discoveringShares ? L("发现中…") : L("发现共享")) { discoverShares() }
                                .disabled(discoveringShares || draft.host.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    GridRow {
                        label("")
                        Text(shareHint)
                            .font(.caption)
                            .foregroundColor(shareIssue == nil ? .secondary : .red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                GridRow {
                    label(L("用户名"))
                    TextField(L("登录账号"), text: $draft.username)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }
                GridRow {
                    label(L("密码"))
                    VStack(alignment: .leading, spacing: 3) {
                        SecureField(L("登录密码"), text: $draft.password)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 320)
                        if draft.protocolType == .smb {
                            Text(L("密码可留空：仅保存配置，不写入钥匙串；测试时按匿名/guest 探测"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                GridRow {
                    label(draft.protocolType == .smb ? L("子目录") : L("远程目录"))
                    TextField(draft.protocolType == .smb
                              ? L("共享内子目录，可留空表示共享根目录；通过桌面软链打开")
                              : L("例如 /data/ftp（绝对路径）"),
                              text: $draft.remotePath)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }
                GridRow {
                    label("")
                    Toggle(L("启用（自动挂载这块盘）"), isOn: $draft.enabled)
                        .toggleStyle(.checkbox)
                }
            }

            Text(L("配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600）；SFTP 密码经 rclone obscure 保存，SMB 密码只存 macOS 钥匙串，不会上传到任何地方。"))
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(testing ? L("测试中…") : L("测试连接")) { testConnection() }
                    .disabled(testing || !canTest)
                Text(testResult)
                    .font(.caption)
                    .foregroundColor(testResult.hasPrefix("✓") ? .green : (testResult.hasPrefix("✗") ? .red : .secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                if editingExisting {
                    Button(L("删除这块盘…")) { deleteSelected() }
                        .foregroundColor(.red)
                }
                Spacer()
                Button(L("取消")) { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button(editingExisting ? L("保存") : L("添加并挂载")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func label(_ s: String) -> some View {
        Text(s)
            .frame(width: 64, alignment: .trailing)
            .foregroundColor(.secondary)
    }

    private var volumePreview: String {
        let n = draft.name.trimmingCharacters(in: .whitespaces)
        if n.isEmpty {
            return L("（留空则用服务器地址，建议自己起个名字）")
        }
        return LF("「%@」，挂载在 ~/Mounts 并出现在桌面", draft.displayName)
    }

    private var shareIssue: SMBShareIssue? {
        draft.protocolType == .smb ? ProtocolLogic.validateSMBShare(draft.smbShare) : nil
    }

    private var shareHint: String {
        if let issue = shareIssue { return L(issue.messageKey) }
        return L("共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。")
    }

    /// 允许保存：SMB 未手填共享名时也可保存，连接时会先自动发现
    private var canSave: Bool {
        var p = draft
        p.name = p.name.trimmingCharacters(in: .whitespaces)
        p.smbShare = p.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.protocolType == .smb && p.smbShare.isEmpty {
            return !p.host.trimmingCharacters(in: .whitespaces).isEmpty
                && p.port > 0 && p.port < 65536
                && !p.username.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return p.isValid
    }

    private var canTest: Bool {
        !draft.host.trimmingCharacters(in: .whitespaces).isEmpty
            && (draft.protocolType != .smb || shareIssue == nil)
    }

    // MARK: 动作

    private func load(_ id: UUID) {
        guard let m = model.mounts.first(where: { $0.id == id }) else { return }
        draft = m.profile
        // SMB 密码由钥匙串管理，表单留空表示沿用已保存凭据；SFTP 保持原有行为
        if draft.protocolType == .smb { draft.password = "" }
        discoveredShares = []
        editingExisting = true
        testResult = ""
    }

    private func newDraft() {
        var p = ServerProfile()
        p.protocolType = .sftp
        p.port = ProtocolLogic.defaultPort(for: .sftp)
        draft = p
        discoveredShares = []
        editingExisting = false
        testResult = ""
    }

    /// 切换协议时把端口切到该协议的默认值，方便直接填写
    private func applyProtocolDefaults(_ proto: ServerProtocol) {
        draft.port = ProtocolLogic.defaultPort(for: proto)
        discoveredShares = []
        testResult = ""
    }

    private func save() {
        var p = draft
        p.host = p.host.trimmingCharacters(in: .whitespaces)
        p.username = p.username.trimmingCharacters(in: .whitespaces)
        p.remotePath = p.remotePath.trimmingCharacters(in: .whitespaces)
        p.name = p.name.trimmingCharacters(in: .whitespaces)
        p.smbShare = p.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)
        // 编辑已有 SMB 且密码留空时，沿用钥匙串中的原凭据
        if p.protocolType == .smb && p.password.isEmpty && editingExisting {
            p.password = SMBKeychain.read(for: AppModel.remoteName(for: p.id)) ?? ""
        }
        // SMB 未填共享名时自动发现并选取第一个可用 Disk 共享；失败给出三语可操作错误
        if p.protocolType == .smb && ProtocolLogic.validateSMBShare(p.smbShare) == .empty {
            let found = SMBShareDiscovery.discover(host: p.host, port: p.port)
            if let issue = found.issue {
                testResult = "✗ " + L(issue.messageKey)
                return
            }
            discoveredShares = found.shares
            guard let first = found.shares.first else {
                testResult = "✗ " + L(SMBShareDiscoveryIssue.noDiskShares.messageKey)
                return
            }
            p.smbShare = first
            draft.smbShare = first
        }
        let ok = editingExisting ? model.updateServer(p) : model.addServer(p)
        if !editingExisting && ok == .failed {
            // 新增失败（无法把条目落盘）：保留表单密码并阻断
            testResult = L("✗ 保存 SMB 凭据到钥匙串失败：请检查钥匙串是否已解锁后重试")
            return
        }
        if !editingExisting { editingExisting = true }
        // 不在内存中保留明文密码（仅 SMB；SFTP 表单继续照常回填）
        if p.protocolType == .smb {
            // 钥匙串写入失败时保留表单密码供重试，避免静默丢凭据
            if ok != .failed { draft.password = "" }
            p.password = ""
        }
        selectedID = p.id
        switch ok {
        case .failed:
            // 仅保存配置，不写损坏凭据；表单密码保留，提示凭据未保存
            testResult = L("配置已保存，但 SMB 凭据未写入钥匙串：请检查钥匙串是否已解锁，密码仍保留在表单中")
        case .notProvided:
            testResult = L("已保存配置，未设置密码")
        case .saved:
            testResult = p.protocolType == .smb
                ? L("已保存 SMB 凭据到钥匙串")
                : L("✓ 已保存，正在连接…")
        }
    }

    private func deleteSelected() {
        guard let id = selectedID else { return }
        model.removeServer(id: id)
        selectedID = nil
        newDraft()
        if let first = model.mounts.first {
            selectedID = first.id
            load(first.id)
        }
    }

    /// 切换语言后自动重启，让菜单栏与窗口全部用新语言重建
    private func relaunchApp() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-n", Bundle.main.bundleURL.path]
            do {
                try p.run()
                p.waitUntilExit()
            } catch {}
            NSApp.terminate(nil)
        }
    }

    /// 匿名枚举 NAS 上的 Disk 共享，填充下拉列表；空共享名时自动选第一个可用项
    private func discoverShares(autoSelect: Bool = true, completion: (() -> Void)? = nil) {
        discoveringShares = true
        let h = draft.host.trimmingCharacters(in: .whitespaces)
        let p = draft.port
        let currentManualShare = draft.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.global().async {
            let result = SMBShareDiscovery.discover(host: h, port: p)
            DispatchQueue.main.async {
                self.discoveringShares = false
                if let issue = result.issue {
                    self.testResult = "✗ " + L(issue.messageKey)
                    self.testing = false
                    completion?()
                    return
                }
                self.discoveredShares = result.shares
                if autoSelect {
                    if currentManualShare.isEmpty {
                        // 未填共享名：自动选第一个可用 Disk 共享
                        if let first = result.shares.first {
                            self.draft.smbShare = first
                            self.testResult = LF("✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖",
                                                 result.shares.count, first)
                        } else {
                            self.testResult = "✗ " + L(SMBShareDiscoveryIssue.noDiskShares.messageKey)
                        }
                    } else if result.shares.contains(currentManualShare) {
                        self.testResult = LF("✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖",
                                             result.shares.count, currentManualShare)
                    } else {
                        // 手填覆盖了发现列表：保留手填，不静默改写
                        self.testResult = LF("✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖", result.shares.count)
                    }
                } else {
                    self.testResult = LF("✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖", result.shares.count)
                }
                self.testing = false
                completion?()
            }
        }
    }

    /// 在后台尝试一次认证挂载（带 8 秒有界超时），只回报认证成功/失败，不写应用配置。
    /// 凭据来自钥匙串或表单临时文件，绝不拼进 argv / 日志。
    private func probeSMBAuth(host: String, port: Int, username: String, share: String,
                              password: String, completion: @escaping (Bool) -> Void) {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("smb-probe-\(UUID().uuidString)", isDirectory: true)
        let rc = home.appendingPathComponent("Library/Preferences/nsmb.conf")
        guard SMBHomeFiles.writeAtomic(
            ProtocolLogic.smbfsRcfileWithPassword(host: host, port: port, password: password), to: rc
        ) else {
            completion(false)
            return
        }
        let mountPoint = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("smb-probe-mnt-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let source = ProtocolLogic.smbfsMountSource(
            host: host, port: port,
            username: username.trimmingCharacters(in: .whitespaces).isEmpty ? "guest" : username,
            share: share, remotePath: ""
        )
        DispatchQueue.global(qos: .utility).async {
            defer {
                _ = try? fm.removeItem(at: home)
                let um = Process()
                um.executableURL = URL(fileURLWithPath: "/sbin/umount")
                um.arguments = [mountPoint.path]
                try? um.run()
                um.waitUntilExit()
                try? fm.removeItem(at: mountPoint)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/mount_smbfs")
            p.arguments = ProtocolLogic.smbfsArguments(mountSource: source, mountPoint: mountPoint.path)
            p.environment = BoundedProcess.cleanEnvironment(["HOME": home.path])
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do { try p.run() } catch { completion(false); return }
            BoundedProcess.register(p)
            let done = BoundedProcess.waitForExit(p, timeout: 8)
            _ = pipe.fileHandleForReading.readDataToEndOfFile()
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            let mounted = done && p.terminationStatus == 0 && Self.isDirectoryMounted(mountPoint.path)
            completion(mounted)
        }
    }

    private static func isDirectoryMounted(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        return String(cString: &fs.f_fstypename.0) == "smbfs"
    }

    private func testConnection() {
        testing = true
        testResult = ""
        let h = draft.host.trimmingCharacters(in: .whitespaces)
        let p = draft.port
        let proto = draft.protocolType
        let inputPassword = draft.password
        let inputUsername = draft.username
        let remoteName = AppModel.remoteName(for: draft.id)
        DispatchQueue.global().async {
            let ok = Self.probe(h, p)
            guard ok else {
                DispatchQueue.main.async {
                    self.testing = false
                    self.testResult = L(proto == .smb
                        ? LF("✗ 连不上 SMB：检查 %d 端口、NAS 的 SMB 开关与账号密码", p)
                        : "✗ 连不上，检查地址/端口/网络")
                }
                return
            }

            // 第一层：TCP 端口已可达；SMB 继续检查共享名/匿名枚举与认证
            if proto == .smb {
                let share = draft.smbShare.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectivePassword = inputPassword.isEmpty
                    ? (SMBKeychain.read(for: remoteName) ?? "")
                    : inputPassword
                let hasPassword = !effectivePassword.isEmpty

                // 第二层：共享名可达性，复用 T3c 的 SMBShareDiscovery.discover
                let result = SMBShareDiscovery.discover(host: h, port: p)
                DispatchQueue.main.async {
                    self.discoveredShares = result.shares
                    if let issue = result.issue {
                        self.testing = false
                        self.testResult = "✗ " + L(issue.messageKey)
                        return
                    }
                    if ProtocolLogic.validateSMBShare(share) == .empty {
                        if let first = result.shares.first {
                            self.draft.smbShare = first
                            self.testResult = LF("✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖",
                                                 result.shares.count, first)
                        } else {
                            self.testing = false
                            self.testResult = "✗ " + L(SMBShareDiscoveryIssue.noDiskShares.messageKey)
                            return
                        }
                    } else {
                        self.testResult = LF("✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖", result.shares.count)
                    }
                }
                let testShare = share.isEmpty ? (result.shares.first ?? "") : share
                guard !testShare.isEmpty else { return }

                // 第三层：认证挂载探测；无密码时跳过认证，明确区分端口/共享可达与认证状态
                guard hasPassword else {
                    DispatchQueue.main.async {
                        self.testing = false
                        self.testResult = L("✓ 端口与共享可达；未提供密码，跳过认证")
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.testResult = L("✓ 端口与共享可达，正在测试认证挂载")
                }
                let useUser = inputUsername.trimmingCharacters(in: .whitespaces).isEmpty ? "guest" : inputUsername
                self.probeSMBAuth(host: h, port: p, username: useUser, share: testShare,
                                  password: effectivePassword) { mounted in
                    DispatchQueue.main.async {
                        self.testing = false
                        self.testResult = mounted
                            ? L("✓ 端口与共享可达；认证挂载成功")
                            : L("✓ 端口与共享可达；认证失败，已仅按匿名/guest 探测")
                    }
                }
                return
            }

            DispatchQueue.main.async {
                self.testing = false
                self.testResult = L("✓ 端口可达")
            }
        }
    }

    private static func probe(_ host: String, _ port: Int) -> Bool {
        let r = BoundedProcess.run(
            executable: "/usr/bin/nc",
            arguments: ["-z", "-G", "3", "-w", "3", host, "\(port)"],
            timeout: 6
        )
        return r.status == 0 && !r.timedOut
    }
}
