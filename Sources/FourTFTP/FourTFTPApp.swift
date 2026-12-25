import SwiftUI
import AppKit

@main
struct FourTFTPApp: App {
    @StateObject private var manager: MountManager

    init() {
        let m = MountManager.shared
        _manager = StateObject(wrappedValue: m)
        // 首次运行且未配置时，自动打开设置窗口
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if !m.configured {
                m.openSettingsWindow()
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(manager: manager)
        } label: {
            Image(systemName: manager.menuBarSymbol)
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuContent: View {
    @ObservedObject var manager: MountManager

    var body: some View {
        Text("4T FTP 盘 · \(manager.summary)")
        Text(manager.serverLabel)
            .font(.caption)
        Text(manager.lastMessage)
            .font(.caption)

        Divider()

        Button("打开磁盘") { manager.openVolume() }
            .disabled(!manager.mounted)
        Button(manager.mounted ? "卸载" : "挂载") { manager.toggleMount() }
            .disabled(!manager.configured)
        Button("立即重连") { manager.forceReconnect() }
            .disabled(!manager.configured)

        Divider()

        Toggle("自动重连", isOn: $manager.autoReconnect)
        Toggle("开机自启", isOn: $manager.launchAtLogin)

        Divider()

        Button("设置…") { manager.openSettingsWindow() }
        Button("查看日志") { manager.openLog() }
        Button("本地网络权限设置") { manager.openLocalNetworkSettings() }
        Button("退出") { NSApp.terminate(nil) }
    }
}
