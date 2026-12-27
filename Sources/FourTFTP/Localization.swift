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
        "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（默认端口 445，可自定义）。":
            "SFTP is for SSH servers; SMB is for NAS / home storage shares (port 445 by default, customizable).",
        "共享名": "Share name",
        "在 NAS 管理 App 中查看，例如 share": "Discovered automatically, or enter a share name manually",
        "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。":
            "Click Discover to list shares anonymously, or type one manually. Add a subfolder below if needed.",
        "发现共享": "Discover shares",
        "发现中…": "Discovering…",
        "自动发现共享失败：请先填写有效的 NAS 地址与端口":
            "Share discovery failed — enter a valid NAS address and port first",
        "自动发现共享超时：检查网络、NAS 的 SMB 开关与端口，或手填共享名":
            "Share discovery timed out — check the network, NAS SMB switch and port, or enter a share name manually",
        "自动发现共享被拒绝：NAS 关闭了 guest 匿名枚举，请在下方手填共享名或开启 guest 访问":
            "Share discovery was denied — guest enumeration is off on the NAS; enter a share name below or enable guest access",
        "自动发现共享：NAS 未返回可用的磁盘共享，请检查 NAS 共享设置或手填共享名":
            "Share discovery found no disk shares — check the NAS share settings or enter a share name manually",
        "自动发现共享失败：无法调用 smbutil，请检查系统工具或手填共享名":
            "Share discovery failed — smbutil could not run; check system tools or enter a share name manually",
        "✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖":
            "✓ Found %d shares, selected \u{201C}%@\u{201D}; choose another from the list or type one manually",
        "✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖":
            "✓ Found %d shares — pick one from the list, or type one manually",
        "✓ 未填共享名，已自动选择「%@」；可下拉切换或手填覆盖":
            "✓ Share name was empty — selected \u{201C}%@\u{201D} automatically; choose another or type one manually",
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
        "密码可留空：仅保存配置，不写入钥匙串；测试时按匿名/guest 探测": "Password is optional: leave empty to save configuration only without writing to Keychain; connection test uses anonymous/guest probing",
        "远程目录": "Remote path",
        "例如 /data/ftp（绝对路径）": "e.g. /data/ftp (absolute path)",
        "启用（自动挂载这块盘）": "Enabled (auto-mount this disk)",
        "共享内子目录，可留空表示共享根目录；通过桌面软链打开": "Subfolder inside the share (leave empty for share root; opened via a Desktop symlink)",
        "配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600）；SFTP 密码经 rclone obscure 保存，SMB 密码只存 macOS 钥匙串，不会上传到任何地方。":
            "Settings are stored only on this Mac at ~/Library/Application Support/4T FTP/config.json (mode 600); SFTP passwords use rclone obscure, SMB passwords are stored only in the macOS Keychain. Nothing is uploaded.",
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
        "已保存配置，未设置密码": "Configuration saved, no password set",
        "已保存配置，凭据未保存（钥匙串不可用）": "Configuration saved, credentials not saved (Keychain unavailable)",
        "✓ 端口可达": "✓ Port reachable",
        "✓ 端口与共享可达；未提供密码，跳过认证": "✓ Port and share reachable; no password provided, authentication skipped",
        "✓ 端口与共享可达，正在测试认证挂载": "✓ Port and share reachable, testing authenticated mount",
        "✓ 端口与共享可达；认证挂载成功": "✓ Port and share reachable; authenticated mount succeeded",
        "SMB 共享名不在自动发现列表中：请从下拉列表选择，或填写密码后测试":
            "SMB share is not in the discovered list — pick one from the list, or enter a password and test again",
        "✗ 连不上，检查地址/端口/网络": "✗ Cannot connect — check host / port / network",
        "✗ 连不上 SMB：检查 %d 端口、NAS 的 SMB 开关与账号密码":
            "✗ Cannot reach SMB — check port %d, the NAS SMB switch, and account password",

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
        "未挂载": "Not mounted",

        // SMB 原生挂载与错误提示
        "SMB 共享名不能为空，请点击「发现共享」自动获取，或手填 NAS 上设置的共享名（例如 NIU）":
            "SMB share name is required — click Discover shares or enter the share configured on your NAS (e.g. NIU)",
        "共享名不能是 IP 地址，请点击「发现共享」自动获取，地址请填在「地址」栏":
            "The share name cannot be an IP address — click Discover shares and put the address in the Address field",
        "共享名含非法字符（如 / \\ @ : 或 $），请只使用字母、数字、空格、._-() 或中文":
            "The share name contains invalid characters (/ \\ @ : or $) — use only letters, digits, spaces, ._-() or Chinese",
        "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置":
            "SMB mount failed — check the share name, credentials, and SMB settings on your NAS",
        "SMB 挂载超时，已终止以避免 Finder 卡死":
            "SMB mount timed out and was stopped to keep Finder responsive",
        "SMB 卸载超时：已转后台重试，请检查 NAS 网络与响应":
            "SMB unmount timed out — retrying in the background; check the NAS network and responsiveness",
        "SMB 卸载未完成：已有后台重试在进行，请稍后重试":
            "SMB unmount incomplete — a background retry is already in progress; try again shortly",
        "SMB 卸载未完成：同一挂载已执行完有界重试，请检查 NAS 连接并手动重新卸载/重连":
            "SMB unmount incomplete — bounded background retries already finished for this mount; check the NAS connection and unmount or reconnect manually",
        "SMB 卸载失败：无法确认挂载卷身份或已取消后台重试，请检查 NAS 连接":
            "SMB unmount failed — could not confirm the mounted volume identity or the background retry was canceled; check the NAS connection",
        "SMB 认证失败：检查用户名与密码（可重新编辑保存凭据）":
            "SMB authentication failed — check username and password (edit and save to update credentials)",
        "SMB 共享名或子目录不存在：检查 NAS 共享列表":
            "SMB share or subfolder not found — check the share list on your NAS",
        "SMB 连接超时：检查网络与 NAS 的 SMB 端口":
            "SMB connection timed out — check the network and the SMB port on your NAS",
        "SMB 服务未就绪：检查 NAS 的 SMB 开关与端口":
            "SMB service unavailable — check the NAS SMB switch and port",
        "SMB 未挂载，正在等待重试":
            "SMB not mounted — waiting to retry",
        "SMB 挂载尚未就绪，稍后自动重试":
            "SMB mount not ready yet — will retry automatically",
        "SMB 已挂载":
            "SMB mounted",
        "SMB 已自动挂载":
            "SMB auto-mounted",
        "SMB 已卸载":
            "SMB unmounted",
        "SMB 重连完成":
            "SMB reconnected",
        "SMB 重连失败":
            "SMB reconnect failed",
        "已保存 SMB 凭据到钥匙串":
            "SMB credentials saved to Keychain",
        "✗ 保存 SMB 凭据到钥匙串失败：请检查钥匙串是否已解锁后重试":
            "✗ Could not save SMB credentials to Keychain — unlock Keychain and try again",
        "配置已保存，但 SMB 凭据未写入钥匙串：请检查钥匙串是否已解锁，密码仍保留在表单中":
            "Configuration saved, but SMB credentials were not written to Keychain — unlock Keychain and try again; the password remains in the form",
        "读取 SMB 凭据失败，请重新输入密码并保存":
            "Could not read SMB credentials — re-enter the password and save",
        "SFTP 服务未就绪：检查网络与服务器 SSH 端口":
            "SFTP service unavailable — check the network and the server SSH port",
        "SFTP 挂载失败：检查远端目录与账号密码":
            "SFTP mount failed — check the remote path and credentials"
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
        "SFTP 用于 SSH 服务器；SMB 用于 NAS / 家庭存储共享（默认端口 445，可自定义）。":
            "SFTP — для SSH-серверов; SMB — для общих ресурсов NAS / домашнего хранилища (порт 445 по умолчанию, можно изменить).",
        "共享名": "Имя ресурса",
        "在 NAS 管理 App 中查看，例如 share": "Определяется автоматически или введите имя вручную",
        "共享名由 NAS 决定，不填会连不上；可在后面填共享内子目录。":
            "Нажмите «Найти ресурсы» для анонимного списка или введите имя вручную. Подпапку можно указать ниже.",
        "发现共享": "Найти ресурсы",
        "发现中…": "Поиск…",
        "自动发现共享失败：请先填写有效的 NAS 地址与端口":
            "Не удалось найти ресурсы — укажите корректные адрес и порт NAS",
        "自动发现共享超时：检查网络、NAS 的 SMB 开关与端口，或手填共享名":
            "Поиск ресурсов превысил время ожидания — проверьте сеть, SMB и порт NAS или введите имя вручную",
        "自动发现共享被拒绝：NAS 关闭了 guest 匿名枚举，请在下方手填共享名或开启 guest 访问":
            "Поиск ресурсов отклонён — на NAS отключён гостевой перечень; введите имя вручную или включите гостевой доступ",
        "自动发现共享：NAS 未返回可用的磁盘共享，请检查 NAS 共享设置或手填共享名":
            "Поиск не нашёл дисковых ресурсов — проверьте настройки общих папок NAS или введите имя вручную",
        "自动发现共享失败：无法调用 smbutil，请检查系统工具或手填共享名":
            "Не удалось запустить smbutil — проверьте системные утилиты или введите имя ресурса вручную",
        "✓ 发现 %d 个共享，已自动选择「%@」；可下拉切换或手填覆盖":
            "✓ Найдено %d ресурсов, выбран «%@»; можно выбрать другой или ввести имя вручную",
        "✓ 发现 %d 个共享，请从下拉列表选择；也可手填覆盖":
            "✓ Найдено %d ресурсов — выберите из списка или введите имя вручную",
        "✓ 未填共享名，已自动选择「%@」；可下拉切换或手填覆盖":
            "✓ Имя не было указано — автоматически выбран «%@»; можно выбрать другое или ввести вручную",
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
        "密码可留空：仅保存配置，不写入钥匙串；测试时按匿名/guest 探测": "Пароль можно оставить пустым: сохранятся только настройки без записи в связку ключей; проверка выполнится анонимно/guest",
        "远程目录": "Удалённый каталог",
        "例如 /data/ftp（绝对路径）": "например /data/ftp (абсолютный путь)",
        "启用（自动挂载这块盘）": "Включено (автомонтирование диска)",
        "共享内子目录，可留空表示共享根目录；通过桌面软链打开": "Подпапка внутри ресурса (пусто — корень ресурса; открывается через символическую ссылку на Рабочем столе)",
        "配置只保存在本机 ~/Library/Application Support/4T FTP/config.json（权限 600）；SFTP 密码经 rclone obscure 保存，SMB 密码只存 macOS 钥匙串，不会上传到任何地方。":
            "Настройки хранятся только на этом Mac: ~/Library/Application Support/4T FTP/config.json (права 600); пароли SFTP шифруются через rclone obscure, пароли SMB хранятся только в связке ключей macOS. Никуда не отправляются.",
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
        "已保存配置，未设置密码": "Настройки сохранены, пароль не задан",
        "已保存配置，凭据未保存（钥匙串不可用）": "Настройки сохранены, учётные данные не сохранены (связка ключей недоступна)",
        "✓ 端口可达": "✓ Порт доступен",
        "✓ 端口与共享可达；未提供密码，跳过认证": "✓ Порт и ресурс доступны; пароль не указан, проверка подлинности пропущена",
        "✓ 端口与共享可达，正在测试认证挂载": "✓ Порт и ресурс доступны, проверка монтирования с учётными данными",
        "✓ 端口与共享可达；认证挂载成功": "✓ Порт и ресурс доступны; монтирование с учётными данными выполнено",
        "SMB 共享名不在自动发现列表中：请从下拉列表选择，或填写密码后测试":
            "Ресурс SMB отсутствует в списке обнаруженных — выберите его из списка или введите пароль и повторите проверку",
        "✗ 连不上，检查地址/端口/网络": "✗ Нет связи — проверьте адрес / порт / сеть",
        "✗ 连不上 SMB：检查 %d 端口、NAS 的 SMB 开关与账号密码":
            "✗ Нет связи по SMB — проверьте порт %d, включённый SMB на NAS и учётные данные",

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
        "未挂载": "Не смонтировано",

        // SMB 原生挂载与错误提示
        "SMB 共享名不能为空，请点击「发现共享」自动获取，或手填 NAS 上设置的共享名（例如 NIU）":
            "Укажите имя общего ресурса SMB: нажмите «Найти ресурсы» или введите имя вручную (например, NIU)",
        "共享名不能是 IP 地址，请点击「发现共享」自动获取，地址请填在「地址」栏":
            "Имя ресурса не может быть IP-адресом: нажмите «Найти ресурсы», а адрес укажите в поле «Адрес»",
        "共享名含非法字符（如 / \\ @ : 或 $），请只使用字母、数字、空格、._-() 或中文":
            "Недопустимые символы в имени ресурса (/ \\ @ : или $): используйте буквы, цифры, пробелы, ._-() или кириллицу",
        "SMB 挂载失败：检查共享名、账号密码与 NAS 的 SMB 设置":
            "Не удалось смонтировать SMB — проверьте имя ресурса, учётные данные и настройки SMB на NAS",
        "SMB 挂载超时，已终止以避免 Finder 卡死":
            "Монтирование SMB превысило время ожидания и остановлено, чтобы Finder не зависал",
        "SMB 卸载超时：已转后台重试，请检查 NAS 网络与响应":
            "Размонтирование SMB превысило время ожидания — повтор выполняется в фоне; проверьте сеть и отзывчивость NAS",
        "SMB 卸载未完成：已有后台重试在进行，请稍后重试":
            "Размонтирование SMB не завершено — фоновая повторная попытка уже выполняется; повторите позже",
        "SMB 卸载未完成：同一挂载已执行完有界重试，请检查 NAS 连接并手动重新卸载/重连":
            "Размонтирование SMB не завершено — ограниченные фоновые попытки для этого монтирования уже исчерпаны; проверьте подключение к NAS и размонтируйте или переподключитесь вручную",
        "SMB 卸载失败：无法确认挂载卷身份或已取消后台重试，请检查 NAS 连接":
            "Не удалось размонтировать SMB — не удалось подтвердить идентичность тома или фоновая повторная попытка отменена; проверьте подключение к NAS",
        "SMB 认证失败：检查用户名与密码（可重新编辑保存凭据）":
            "Ошибка проверки подлинности SMB — проверьте имя пользователя и пароль (сохраните настройки заново)",
        "SMB 共享名或子目录不存在：检查 NAS 共享列表":
            "Ресурс или подпапка SMB не найдены — проверьте список общих ресурсов NAS",
        "SMB 连接超时：检查网络与 NAS 的 SMB 端口":
            "Превышено время подключения SMB — проверьте сеть и порт SMB на NAS",
        "SMB 服务未就绪：检查 NAS 的 SMB 开关与端口":
            "Служба SMB недоступна — проверьте включённый SMB на NAS и порт",
        "SMB 未挂载，正在等待重试":
            "SMB не смонтировано — ожидание повторной попытки",
        "SMB 挂载尚未就绪，稍后自动重试":
            "Ресурс SMB ещё не готов — будет выполнена автоматическая повторная попытка",
        "SMB 已挂载":
            "SMB смонтировано",
        "SMB 已自动挂载":
            "SMB смонтировано автоматически",
        "SMB 已卸载":
            "SMB размонтировано",
        "SMB 重连完成":
            "SMB переподключено",
        "SMB 重连失败":
            "Не удалось переподключить SMB",
        "已保存 SMB 凭据到钥匙串":
            "Учётные данные SMB сохранены в связке ключей",
        "✗ 保存 SMB 凭据到钥匙串失败：请检查钥匙串是否已解锁后重试":
            "✗ Не удалось сохранить учётные данные SMB в связку ключей — разблокируйте связку ключей и повторите",
        "配置已保存，但 SMB 凭据未写入钥匙串：请检查钥匙串是否已解锁，密码仍保留在表单中":
            "Настройки сохранены, но учётные данные SMB не записаны в связку ключей — разблокируйте связку ключей и повторите; пароль остался в форме",
        "读取 SMB 凭据失败，请重新输入密码并保存":
            "Не удалось прочитать учётные данные SMB — введите пароль заново и сохраните",
        "SFTP 服务未就绪：检查网络与服务器 SSH 端口":
            "Служба SFTP недоступна — проверьте сеть и SSH-порт сервера",
        "SFTP 挂载失败：检查远端目录与账号密码":
            "Не удалось смонтировать SFTP — проверьте удалённый каталог и учётные данные"
    ]
}

/// 取当前语言的文案
func L(_ zh: String) -> String { L10n.shared.t(zh) }

/// 带占位符的文案，例如 LF("%d/%d 块盘已挂载", a, b)
func LF(_ zh: String, _ args: CVarArg...) -> String {
    String(format: L10n.shared.t(zh), arguments: args)
}
