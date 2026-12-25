import AppKit
import SwiftUI

// MARK: - 入口

@main
struct FourTFTPMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel!
    private var status: StatusItemController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel.shared
        status = StatusItemController(model: model)
        status.install()

        let wantsSettings = CommandLine.arguments.contains("--settings")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            if !self.model.configured || wantsSettings {
                self.model.openSettingsWindow()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.terminateChildren()
    }
}

// MARK: - 菜单栏

final class StatusItemController: NSObject, NSMenuDelegate {

    private let item: NSStatusItem
    private let model: AppModel
    private var iconTimer: Timer?

    private static let actionKey = "act"
    private static let idKey = "sid"

    init(model: AppModel) {
        self.model = model
        self.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // 记住用户在菜单栏里的拖动位置（macOS 允许 Command+拖动排序）
        self.item.autosaveName = "FourTFTPStatusItem"
        super.init()
    }

    func install() {
        if let button = item.button {
            button.image = Self.symbol(model.menuBarSymbol)
            button.image?.isTemplate = true
            button.toolTip = "4T FTP · \(model.summary)"
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu

        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshIcon() }
        RunLoop.main.add(t, forMode: .common)
        iconTimer = t
        model.appendLog("状态项已创建 icon=\(model.menuBarSymbol)")
    }

    private func refreshIcon() {
        guard let button = item.button else { return }
        let want = model.menuBarSymbol
        if button.image?.accessibilityDescription != want {
            button.image = Self.symbol(want)
            button.image?.isTemplate = true
        }
        button.toolTip = "4T FTP · \(model.summary)"
    }

    private static func symbol(_ name: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: name)
        img?.isTemplate = true
        return img
    }

    // MARK: 菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "4T FTP · \(model.summary)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if model.mounts.isEmpty {
            let empty = NSMenuItem(title: L("还没有添加服务器"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for m in model.mounts {
                let parent = NSMenuItem(title: "\(m.profile.displayName) · \(m.statusShort)",
                                        action: nil, keyEquivalent: "")
                parent.image = Self.symbol(m.menuIcon)
                let sub = NSMenu()
                sub.autoenablesItems = false
                sub.addItem(disabled(m.message))
                sub.addItem(.separator())
                sub.addItem(action(L("打开磁盘"), "open", m, enabled: m.mounted))
                sub.addItem(action(m.mounted ? L("卸载") : L("挂载"), "toggle", m, enabled: m.profile.enabled))
                sub.addItem(action(L("立即重连"), "reconnect", m, enabled: m.profile.enabled))
                sub.addItem(.separator())
                sub.addItem(action(L("编辑…"), "edit", m))
                sub.addItem(action(L("移除"), "remove", m))
                parent.submenu = sub
                menu.addItem(parent)
            }
        }

        menu.addItem(.separator())
        menu.addItem(action(L("添加服务器…"), "addserver", nil))
        menu.addItem(action(L("全部重连"), "reconnectall", nil, enabled: !model.mounts.isEmpty))

        menu.addItem(.separator())
        let login = NSMenuItem(title: L("开机自启"), action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = model.launchAtLogin ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(action(L("设置…"), "settings", nil))
        menu.addItem(action(L("查看日志"), "log", nil))
        menu.addItem(action(L("退出"), "quit", nil))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func action(_ title: String, _ act: String,
                        _ mount: ServerMount?, enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
        i.target = self
        i.isEnabled = enabled
        var info: [String: Any] = [Self.actionKey: act]
        if let m = mount { info[Self.idKey] = m.id }
        i.representedObject = info
        return i
    }

    @objc private func toggleLogin() {
        model.launchAtLogin.toggle()
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let act = info[Self.actionKey] as? String else { return }
        let id = info[Self.idKey] as? UUID
        let mount = id.flatMap { mid in model.mounts.first { $0.id == mid } }

        switch act {
        case "open": mount?.openVolume()
        case "toggle": mount?.toggleMount()
        case "reconnect": mount?.reconnect()
        case "edit": model.openSettingsWindow()
        case "remove": if let id = id { model.removeServer(id: id) }
        case "addserver": model.openSettingsWindow(newServer: true)
        case "reconnectall": model.reconnectAll()
        case "settings": model.openSettingsWindow()
        case "log": model.openLog()
        case "quit": NSApp.terminate(nil)
        default: break
        }
    }
}
