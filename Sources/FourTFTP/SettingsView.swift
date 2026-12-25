import SwiftUI
import AppKit

final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(manager: MountManager) {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = SettingsView(manager: manager) { [weak self] in self?.close() }
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.title = "4T FTP 设置"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.setContentSize(NSSize(width: 500, height: 430))
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
    }
}

struct SettingsView: View {
    @ObservedObject var manager: MountManager
    var onClose: () -> Void

    @State private var host = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var password = ""
    @State private var remotePath = ""
    @State private var testResult: String = ""
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {

            Text("服务器连接")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("地址").frame(width: 70, alignment: .trailing)
                    TextField("服务器地址或域名", text: $host)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
                GridRow {
                    Text("端口").frame(width: 70, alignment: .trailing)
                    TextField("22", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                }
                GridRow {
                    Text("用户名").frame(width: 70, alignment: .trailing)
                    TextField("登录账号", text: $username)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
                GridRow {
                    Text("密码").frame(width: 70, alignment: .trailing)
                    SecureField("登录密码", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
                GridRow {
                    Text("远程目录").frame(width: 70, alignment: .trailing)
                    TextField("例如 /data/ftp（绝对路径）", text: $remotePath)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
            }

            Text("密码仅保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600），不会上传到任何地方。")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(testing ? "测试中…" : "测试连接") { testConnection() }
                    .disabled(testing || host.isEmpty)
                Text(testResult)
                    .font(.caption)
                    .foregroundColor(testResult.hasPrefix("✓") ? .green : .secondary)
            }

            Divider()

            HStack {
                Spacer()
                Button("取消") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("保存并重连") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 500, height: 430, alignment: .topLeading)
        .onAppear {
            let c = manager.config
            host = c.host
            port = String(c.port)
            username = c.username
            password = c.password
            remotePath = c.remotePath
        }
    }

    private var canSave: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && Int(port) != nil
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !remotePath.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func testConnection() {
        testing = true
        testResult = ""
        let h = host.trimmingCharacters(in: .whitespaces)
        let p = Int(port) ?? 22
        DispatchQueue.global().async {
            let ok = Self.probe(h, p)
            DispatchQueue.main.async {
                testing = false
                testResult = ok ? "✓ 端口可达" : "✗ 连不上，检查地址/端口/网络"
            }
        }
    }

    private static func probe(_ host: String, _ port: Int) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        p.arguments = ["-z", "-G", "3", "-w", "3", host, "\(port)"]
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

    private func save() {
        var c = AppConfig()
        c.host = host.trimmingCharacters(in: .whitespaces)
        c.port = Int(port) ?? 22
        c.username = username.trimmingCharacters(in: .whitespaces)
        c.password = password
        c.remotePath = remotePath.trimmingCharacters(in: .whitespaces)
        if manager.apply(config: c) {
            onClose()
        }
    }
}
