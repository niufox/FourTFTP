import Foundation

/// 界面语言：跟随系统 / 简体中文 / English / Русский
enum AppLang: String, CaseIterable, Identifiable {
    case system, zh, en, ru
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return L10n.shared.t("跟随系统")
        case .zh: return "简体中文"
        case .en: return "English"
        case .ru: return "Русский"
        }
    }
}

/// 轻量本地化：字典以中文原文为键，缺翻译时回退中文
final class L10n {
    static let shared = L10n()
    static let defaultsKey = "appLanguage"

    var setting: AppLang {
        get { AppLang(rawValue: UserDefaults.standard.string(forKey: Self.defaultsKey) ?? "system") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.defaultsKey) }
    }

    var current: AppLang {
        let s = setting
        if s != .system { return s }
        let pref = Locale.preferredLanguages.first ?? "en"
        if pref.hasPrefix("zh") { return .zh }
        if pref.hasPrefix("ru") { return .ru }
        return .en
    }

    func t(_ zh: String) -> String {
        switch current {
        case .zh, .system: return zh
        case .en: return Self.en[zh] ?? zh
        case .ru: return Self.ru[zh] ?? zh
        }
    }

    // MARK: - 英文

    private static let en: [String: String] = [
        // 窗口与列表
        "4T FTP 设置": "4T FTP Settings",
        "还没有添加服务器": "No servers yet",
        "添加服务器": "Add Server",
        "删除选中的服务器": "Delete the selected server",
        "编辑服务器": "Edit Server",
        "语言": "Language",
        "跟随系统": "System",

        // 表单
        "协议": "Protocol",
        "SFTP": "SFTP (SSH)",
        "SMB（NAS 共享）": "SMB (NAS share)",
        "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（端口 445）。":
            "SFTP is for SSH servers; SMB is for NAS / home storage shares (port 445).",
        "共享名": "Share name",
        "在 NAS 管理 App 中查看，例如 share": "See your NAS management app, e.g. share",
        "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。":
            "The share name is set by your NAS; leaving it empty will fail to connect. You can add a subfolder below.",
        "子目录": "Subfolder",
        "名称": "Name",
        "例如 4T 资料盘、办公室服务器": "e.g. 4T Data, Office Server",
        "这个名字会成为访达里的卷名：%@": "This name becomes the volume name in Finder: %@",
        "地址": "Address",
        "服务器地址或域名": "Host or domain name",
        "端口": "Port",
        "用户名": "Username",
        "登录账号": "Login name",
        "密码": "Password",
        "登录密码": "Login password",
        "远程目录": "Remote path",
        "例如 /data/ftp（绝对路径）": "e.g. /data/ftp (absolute path)",
        "启用（自动挂载这块盘）": "Enabled (auto-mount this disk)",
        "共享内子目录，可留空表示共享根目录": "Subfolder inside the share (leave empty for share root)",
        "配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600），不会上传到任何地方。":
            "Settings are stored only on this Mac at ~/Library/Application Support/4T FTP/config.json (mode 600) and never uploaded anywhere.",
        "测试中…": "Testing…",
        "测试连接": "Test connection",
        "删除这块盘…": "Delete this disk…",
        "取消": "Cancel",
        "保存": "Save",
        "添加并挂载": "Add & Mount",

        // 表单提示
        "（留空则用服务器地址，建议自己起个名字）": "(leave empty to use the host address; a custom name is recommended)",
        "「%@」，挂载在 ~/Mounts 并出现在桌面": "\u{201C}%@\u{201D} — mounted at ~/Mounts and shown on the Desktop",
        "✓ 已保存，正在连接…": "✓ Saved, connecting…",
        "✓ 端口可达": "✓ Port reachable",
        "✗ 连不上，检查地址/端口/网络": "✗ Cannot connect — check host / port / network",
        "✗ 连不上 SMB：检查 445 端口、NAS 的 SMB 开关与账号密码":
            "✗ Cannot reach SMB — check port 445, the NAS SMB switch, and account password",

        // 菜单
        "打开磁盘": "Open disk",
        "卸载": "Unmount",
        "挂载": "Mount",
        "立即重连": "Reconnect now",
        "编辑…": "Edit…",
        "移除": "Remove",
        "添加服务器…": "Add Server…",
        "全部重连": "Reconnect all",
        "开机自启": "Launch at login",
        "设置…": "Settings…",
        "查看日志": "Show log",
        "退出": "Quit",

        // 状态
        "未添加服务器": "No servers",
        "%d/%d 块盘已挂载": "%d/%d disks mounted",
        "待启动": "Starting",
        "已停用": "Disabled",
        "配置不完整": "Incomplete settings",
        "已挂载": "Mounted",
        "等待挂载": "Waiting to mount",
        "已停止": "Stopped",
        "配置已更新，正在重连…": "Settings updated, reconnecting…",
        "配置已生效，已挂载": "Applied and mounted",
        "配置已生效，等待挂载": "Applied, waiting to mount",
        "服务器不可达（第 %d 次）": "Server unreachable (attempt %d)",
        "断网超 2 分钟，已卸载避免卡死": "Offline over 2 minutes — unmounted to keep Finder responsive",
        "已自动挂载": "Auto-mounted",
        "自动挂载失败": "Auto-mount failed",
        "正常": "OK",
        "正在重连…": "Reconnecting…",
        "重连完成": "Reconnected",
        "重连失败": "Reconnect failed",
        "已卸载": "Unmounted",
        "挂载失败": "Mount failed",
        "本地服务启动失败": "Local service failed to start",
        "离线": "Offline",
        "服务就绪": "Service ready",
        "未挂载": "Not mounted"
    ]

    // MARK: - 俄文

    private static let ru: [String: String] = [
        // 窗口与列表
        "4T FTP 设置": "Настройки 4T FTP",
        "还没有添加服务器": "Серверы не добавлены",
        "添加服务器": "Добавить сервер",
        "删除选中的服务器": "Удалить выбранный сервер",
        "编辑服务器": "Изменить сервер",
        "语言": "Язык",
        "跟随系统": "Системный",

        // 表单
        "协议": "Протокол",
        "SFTP": "SFTP (SSH)",
        "SMB（NAS 共享）": "SMB (общий ресурс NAS)",
        "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（端口 445）。":
            "SFTP — для SSH-серверов; SMB — для общих ресурсов NAS / домашнего хранилища (порт 445).",
        "共享名": "Имя ресурса",
        "在 NAS 管理 App 中查看，例如 share": "См. приложение управления NAS, например share",
        "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。":
            "Имя ресурса задаётся на NAS; без него подключение не удастся. Подпапку можно указать ниже.",
        "子目录": "Подпапка",
        "名称": "Имя",
        "例如 4T 资料盘、办公室服务器": "например 4T Данные, Офисный сервер",
        "这个名字会成为访达里的卷名：%@": "Это имя станет именем тома в Finder: %@",
        "地址": "Адрес",
        "服务器地址或域名": "Адрес или домен сервера",
        "端口": "Порт",
        "用户名": "Пользователь",
        "登录账号": "Логин",
        "密码": "Пароль",
        "登录密码": "Пароль",
        "远程目录": "Удалённый каталог",
        "例如 /data/ftp（绝对路径）": "например /data/ftp (абсолютный путь)",
        "启用（自动挂载这块盘）": "Включено (автомонтирование диска)",
        "共享内子目录，可留空表示共享根目录": "Подпапка внутри ресурса (пусто — корень ресурса)",
        "配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600），不会上传到任何地方。":
            "Настройки хранятся только на этом Mac: ~/Library/Application Support/4T FTP/config.json (права 600), никуда не отправляются.",
        "测试中…": "Проверка…",
        "测试连接": "Проверить соединение",
        "删除这块盘…": "Удалить этот диск…",
        "取消": "Отмена",
        "保存": "Сохранить",
        "添加并挂载": "Добавить и смонтировать",

        // 表单提示
        "（留空则用服务器地址，建议自己起个名字）": "(пусто — будет адрес сервера; лучше задать своё имя)",
        "「%@」，挂载在 ~/Mounts 并出现在桌面": "«%@» — монтируется в ~/Mounts и появляется на Рабочем столе",
        "✓ 已保存，正在连接…": "✓ Сохранено, подключение…",
        "✓ 端口可达": "✓ Порт доступен",
        "✗ 连不上，检查地址/端口/网络": "✗ Нет связи — проверьте адрес / порт / сеть",
        "✗ 连不上 SMB：检查 445 端口、NAS 的 SMB 开关与账号密码":
            "✗ Нет связи по SMB — проверьте порт 445, включённый SMB на NAS и учётные данные",

        // 菜单
        "打开磁盘": "Открыть диск",
        "卸载": "Размонтировать",
        "挂载": "Смонтировать",
        "立即重连": "Переподключить",
        "编辑…": "Изменить…",
        "移除": "Удалить",
        "添加服务器…": "Добавить сервер…",
        "全部重连": "Переподключить все",
        "开机自启": "Запускать при входе",
        "设置…": "Настройки…",
        "查看日志": "Показать журнал",
        "退出": "Выйти",

        // 状态
        "未添加服务器": "Серверов нет",
        "%d/%d 块盘已挂载": "%d/%d дисков смонтировано",
        "待启动": "Запуск",
        "已停用": "Отключено",
        "配置不完整": "Неполные настройки",
        "已挂载": "Смонтировано",
        "等待挂载": "Ожидание монтирования",
        "已停止": "Остановлено",
        "配置已更新，正在重连…": "Настройки обновлены, переподключение…",
        "配置已生效，已挂载": "Применено, смонтировано",
        "配置已生效，等待挂载": "Применено, ожидание монтирования",
        "服务器不可达（第 %d 次）": "Сервер недоступен (попытка %d)",
        "断网超 2 分钟，已卸载避免卡死": "Нет сети более 2 минут — размонтировано, чтобы Finder не зависал",
        "已自动挂载": "Смонтировано автоматически",
        "自动挂载失败": "Автомонтирование не удалось",
        "正常": "Норма",
        "正在重连…": "Переподключение…",
        "重连完成": "Переподключено",
        "重连失败": "Переподключение не удалось",
        "已卸载": "Размонтировано",
        "挂载失败": "Монтирование не удалось",
        "本地服务启动失败": "Локальная служба не запустилась",
        "离线": "Не в сети",
        "服务就绪": "Служба готова",
        "未挂载": "Не смонтировано"
    ]
}

/// 取当前语言的文案
func L(_ zh: String) -> String { L10n.shared.t(zh) }

/// 带占位符的文案，例如 LF("%d/%d 块盘已挂载", a, b)
func LF(_ zh: String, _ args: CVarArg...) -> String {
    String(format: L10n.shared.t(zh), arguments: args)
}
