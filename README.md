# FourTFTP

Mount remote SFTP directories as local disks on macOS — menu bar app, multiple servers, custom volume names, auto-reconnect.

**Read in:** [English](#english) · [中文](#中文) · [Русский](#русский)

---

<a id="english"></a>
## English

### What it is

A tiny macOS menu bar app that mounts **multiple remote SFTP directories as local disks**, each with its own name, and keeps them alive across network switches, sleep/wake and reconnects.

### Features

- **Multiple servers** — add as many as you want; every server is an independent disk with its own reconnect loop
- **Custom volume names** — the name you type in Settings becomes the volume name (Chinese, Cyrillic and other non-ASCII names work); a matching shortcut is placed on the Desktop
- **Lives in the menu bar** — no Dock icon, no clutter
- **Real mount** — the mount point is a genuine filesystem mount, any app can open / edit / save files there
- **Self-healing** — checks server, local service and mount state every 20 s; reconnects after a drop, unmounts after 2 minutes offline to keep Finder responsive, remounts automatically when the network comes back
- **Non-blocking writes** — data is written to a local cache and returned immediately, uploaded in the background, resumed after a disconnect
- **Parallel transfers** — 8 concurrent streams per disk; ~100 MB in about 4 s on gigabit LAN
- **Graphical settings** — list + form, add/remove/edit/rename, enable each server separately, test connectivity
- **Launch at login** (optional)
- **No kernel extension**, no security downgrade, no root required

### How it works

```
Finder / any app
      │  WebDAV (macOS built-in webdavfs, user space, no driver)
      ▼
one local `rclone serve webdav` per server (127.0.0.1, dedicated port)
      │  SFTP (configurable concurrency)
      ▼
remote host:22  /path/to/dir
```

macOS' built-in WebDAV client provides the filesystem layer; rclone handles protocol translation and caching. No macFUSE, no kernel extension, no reduced system security.

### How the mount is created

The system's own `mount_webdav` can mount a WebDAV endpoint into **any directory the user can write to** — no root, no authorization dialog:

```
mount_webdav -v "<volume-name>" http://127.0.0.1:<port>/ ~/Mounts/<volume-name>
```

So each server is mounted at `~/Mounts/<your name>` and a symlink with the same name is placed on the Desktop.

> Why `~/Mounts` and not `/Volumes`: `/Volumes` is writable by root only, so a normal user cannot mount there. `~/Mounts` is an equivalent real mount; it just does not appear in Finder's sidebar "Locations" section. Drag the Desktop disk icon into the sidebar once to pin it.

### Requirements

- macOS 13 or later (Apple Silicon / Intel)
- Swift 5.9+ (Xcode or Command Line Tools)
- rclone (**not bundled** with this repo)

### Build

```bash
# 1. install rclone
brew install rclone
# or download from https://rclone.org/downloads/ and put it in ./bin/rclone

# 2. compile, package and sign
./build.sh

# install into your home directory instead of /Applications
INSTALL_DIR=~ ./build.sh
```

Output: `/Applications/4T FTP.app` (ad-hoc signed — fine locally; use a Developer ID and notarize for distribution).

### Usage

1. On first launch the settings window opens automatically (when no server exists); afterwards use 「Settings…」 in the menu
2. Press `+`: name, host, port, user, password, absolute remote path
3. Press Add & Mount — a disk named by you appears on the Desktop in a few seconds
4. To rename: select the server, change the name, save — the disk remounts under the new name
5. To pin it in the Finder sidebar: drag the Desktop disk icon into the sidebar

Open settings directly:

```bash
open -a "/Applications/4T FTP.app" --args --settings
```

### Menu bar icons

| Icon | Meaning |
|---|---|
| Solid drive | at least one disk is mounted |
| Drive with cross | service ready, not mounted |
| Drive with question mark | not configured, or all servers unreachable |

If the icon is hidden, macOS moved it into the `≪` overflow area on the left — hold **Command** and drag it out; the app remembers the position.

### Configuration files

```
~/Library/Application Support/4T FTP/config.json   (0600, all servers; v1 single-server config is migrated)
~/Library/Application Support/4T FTP/rclone.conf   (0600, generated at runtime, one section per server, password stored rclone-obscured)
```

Log: `~/Library/Logs/4tftp-app.log` (state changes only, prefixed with the server name).

> The password in `config.json` is plain text readable by the local user. Prefer SSH keys in production (rclone supports `key_file` in `rclone.conf`).

### Known limitations

1. Uploads are asynchronous — a few seconds to a dozen seconds to land on the server (speed and bandwidth dependent); nothing is lost on disconnect
2. macOS creates `._*` AppleDouble files on WebDAV volumes; the app cleans them up every 5 minutes
3. The mount point is `~/Mounts/<name>`, not `/Volumes` (see above); add it to the Finder sidebar once
4. When the server is offline the local WebDAV service does not listen and the icon shows a question mark — expected
5. Listing directories with tens of thousands of files is limited by the WebDAV protocol

### Security

- This repository contains **no** server addresses, accounts or passwords
- Transport is SFTP (SSH-encrypted); the local WebDAV endpoint listens on `127.0.0.1` only, on a distinct port per server — unreachable from outside the machine
- That loopback hop is unauthenticated for reliability (`mount_webdav` hangs on interactive auth); reaching it requires the same local user's privileges
- No telemetry

---

<a id="中文"></a>
## 中文

### 这是什么

一个 macOS 菜单栏小工具：把任意多台服务器上的目录（SFTP）挂成本机磁盘，每块盘可以用你自己起的名字，切换网络、休眠唤醒后自动重连，读写体验接近本地盘。

### 特性

- **多服务器**：想加几台加几台，每台一块独立磁盘，各自独立重连、互不影响
- **盘名自定义**：设置里起的名字就是卷名，中文、俄文等非 ASCII 名字都可以；桌面同时生成一个同名快捷方式
- **菜单栏常驻**，无 Dock 图标，不占屏幕
- **挂载即磁盘**：挂载点是真正的文件系统挂载，任意 App 可直接打开 / 编辑 / 保存
- **自动自愈**：每 20 秒检查服务器、本地服务、挂载状态；断线自动重连，断网超过 2 分钟主动卸载避免访达卡死，网络恢复后自动挂回
- **写入不阻塞**：先落本地缓存立刻返回，后台整文件上传，断网自动续传
- **多并发传输**：单盘 8 并发流，千兆内网实测 100MB 约 4 秒
- **图形化设置**：列表 + 表单，可增删改、改名、单独启停、测试连通性
- **开机自启**（可选）
- **不装内核扩展**、不改系统安全设置、不需要 root

### 工作原理

```
访达 / 任意 App
      │  WebDAV（macOS 原生 webdavfs，用户态，无驱动）
      ▼
每台服务器一个本地 rclone serve webdav（127.0.0.1，独立端口）
      │  SFTP（可配置并发）
      ▼
远程服务器:22  /path/to/dir
```

系统自带的 WebDAV 客户端负责"文件系统"这一层，rclone 负责协议转换与缓存。因此不需要 macFUSE、不需要内核扩展、不需要降低系统安全性。

### 挂载是怎么做的

系统自带的 `mount_webdav` 可以把 WebDAV 挂到**任意有写权限的目录**，普通用户就能挂，不需要 root、不弹授权框：

```
mount_webdav -v "<卷名>" http://127.0.0.1:<端口>/ ~/Mounts/<卷名>
```

所以每台服务器挂到 `~/Mounts/<你起的名字>`，卷名就是你的名字（中文也没问题）；桌面再放一个同名符号链接指过去。

> 为什么挂在 `~/Mounts` 而不是 `/Volumes`：`/Volumes` 只有 root 能写，普通用户挂不进去；`~/Mounts` 是等效的真实挂载，只是不在访达侧边栏的"位置"区里。把桌面上的盘图标拖进侧边栏即可固定。

### 环境要求

- macOS 13 及以上（Apple Silicon / Intel）
- Swift 5.9+（Xcode 或 Command Line Tools）
- rclone（**不随仓库分发**，需自行安装）

### 构建

```bash
# 1. 安装 rclone
brew install rclone
# 或从 https://rclone.org/downloads/ 下载后放到 ./bin/rclone

# 2. 编译 + 打包 + 签名
./build.sh

# 装到用户目录而不是 /Applications
INSTALL_DIR=~ ./build.sh
```

产物：`/Applications/4T FTP.app`（ad-hoc 签名，本机运行足够；如需分发请用开发者证书签名并公证）。

### 使用

1. 首次启动自动弹出设置窗口（没有服务器时）；之后随时从菜单栏「设置…」进入
2. 点左下角 `+` 添加服务器：填名称、地址、端口、账号、密码、远程绝对路径
3. 点「添加并挂载」，几秒后桌面出现一块以你命名的新盘
4. 想改名字：选中服务器 → 改名 → 保存，盘会以新名字重新挂载
5. 想让它常驻访达侧边栏：把桌面上的盘图标拖进侧边栏

也可以带参数直接打开设置：

```bash
open -a "/Applications/4T FTP.app" --args --settings
```

### 菜单栏图标含义

| 图标 | 含义 |
|---|---|
| 实心硬盘 | 至少一块盘已挂载 |
| 硬盘带叉 | 服务就绪但未挂载 |
| 硬盘带问号 | 未配置，或全部服务器都不可达 |

看不到图标时，macOS 把它收进了左侧 `≪` 折叠区：按住 **Command** 拖动即可固定，App 会记住位置。

### 配置文件

```
~/Library/Application Support/4T FTP/config.json   (0600，所有服务器；旧版单服务器配置自动迁移)
~/Library/Application Support/4T FTP/rclone.conf   (0600，运行时生成，每台一段，密码以 rclone obscured 形式存放)
```

日志：`~/Library/Logs/4tftp-app.log`（只记状态变化，带服务器名前缀）。

> `config.json` 中的密码为明文，仅本机用户可读。生产环境建议改用 SSH 密钥（rclone 支持 `key_file`）。

### 已知限制

1. 上传是异步的，落盘到服务器有秒级到十几秒延迟（看体积和带宽），断网不会丢
2. macOS 会在 WebDAV 卷上生成 `._*` 资源分支文件，App 每 5 分钟自动清理
3. 挂载点在 `~/Mounts/<名字>`，不在 `/Volumes`；访达侧边栏需手动拖入一次
4. 服务器离线时本地 WebDAV 不监听端口，图标显示问号，属正常
5. 几万个文件的目录，列目录速度受 WebDAV 协议限制

### 安全

- 仓库中**不含**任何服务器地址、账号、密码
- 传输走 SFTP（SSH 加密）；本地 WebDAV 只监听 `127.0.0.1`，每台端口不同，本机之外无法访问
- 本地回环这一段为可靠性未设口令（`mount_webdav` 遇到认证互动会卡住）；能访问它的前提是已取得本机同一用户权限
- 不收集任何遥测

---

<a id="русский"></a>
## Русский

### Что это

Небольшое приложение для строки меню macOS: монтирует **несколько удалённых каталогов по SFTP как локальные диски**. У каждого диска своё имя, он сам переподключается после смены сети, сна и пробуждения.

### Возможности

- **Несколько серверов** — сколько угодно; каждый сервер это отдельный диск со своим циклом переподключения
- **Своё имя тома** — имя из настроек становится именем тома (кириллица, китайский и другие не-ASCII символы поддерживаются); на Рабочий стол кладётся ярлык с тем же именем
- **Живёт в строке меню** — без значка в Dock
- **Настоящее монтирование** — точка монтирования является реальной файловой системой, любое приложение может открывать, изменять и сохранять файлы
- **Самовосстановление** — каждые 20 секунд проверяются сервер, локальная служба и состояние монтирования; после обрыва идёт переподключение, при отсутствии сети более 2 минут том размонтируется, чтобы Finder не зависал, и монтируется снова при восстановлении связи
- **Неблокирующая запись** — данные пишутся в локальный кэш и сразу возвращаются, выгрузка идёт в фоне и продолжается после обрыва
- **Параллельная передача** — 8 потоков на диск; около 100 МБ примерно за 4 с в гигабитной локальной сети
- **Графические настройки** — список и форма: добавить, удалить, изменить, переименовать, включить отдельно, проверить соединение
- **Автозапуск при входе** (по желанию)
- **Без расширений ядра**, без снижения безопасности системы, без root

### Как это работает

```
Finder / любое приложение
      │  WebDAV (встроенный webdavfs macOS, пользовательский режим, без драйвера)
      ▼
по одному локальному `rclone serve webdav` на сервер (127.0.0.1, отдельный порт)
      │  SFTP (настраиваемая параллельность)
      ▼
удалённый хост:22  /path/to/dir
```

Встроенный клиент WebDAV macOS отвечает за уровень файловой системы, rclone — за преобразование протокола и кэширование. Поэтому не нужны macFUSE, расширения ядра и снижение безопасности.

### Как выполняется монтирование

Системная утилита `mount_webdav` монтирует WebDAV в **любой каталог, доступный пользователю на запись** — без root и без диалога авторизации:

```
mount_webdav -v "<имя-тома>" http://127.0.0.1:<порт>/ ~/Mounts/<имя-тома>
```

Каждый сервер монтируется в `~/Mounts/<ваше имя>`, а на Рабочем столе создаётся символическая ссылка с тем же именем.

> Почему `~/Mounts`, а не `/Volumes`: в `/Volumes` может писать только root, обычный пользователь туда не смонтирует. `~/Mounts` — такое же реальное монтирование, просто его нет в разделе «Места» боковой панели Finder. Перетащите значок диска с Рабочего стола в боковую панель один раз.

### Требования

- macOS 13 или новее (Apple Silicon / Intel)
- Swift 5.9+ (Xcode или Command Line Tools)
- rclone (**не входит** в репозиторий)

### Сборка

```bash
# 1. установить rclone
brew install rclone
# или скачать с https://rclone.org/downloads/ и положить в ./bin/rclone

# 2. собрать, упаковать и подписать
./build.sh

# установить в домашний каталог вместо /Applications
INSTALL_DIR=~ ./build.sh
```

Результат: `/Applications/4T FTP.app` (подпись ad-hoc, достаточно для локального запуска; для распространения нужен Developer ID и нотаризация).

### Использование

1. При первом запуске окно настроек открывается само (если серверов нет); далее — пункт «Настройки…» в меню
2. Нажмите `+`: имя, адрес, порт, пользователь, пароль, абсолютный путь на сервере
3. Нажмите «Добавить и смонтировать» — через несколько секунд на Рабочем столе появится диск с вашим именем
4. Переименование: выберите сервер, измените имя, сохраните — диск перемонтируется под новым именем
5. Чтобы закрепить в боковой панели Finder — перетащите туда значок диска с Рабочего стола

Открыть настройки напрямую:

```bash
open -a "/Applications/4T FTP.app" --args --settings
```

### Значки в строке меню

| Значок | Значение |
|---|---|
| Залитый диск | хотя бы один диск смонтирован |
| Диск с крестом | служба готова, но не смонтировано |
| Диск с вопросом | не настроено или все серверы недоступны |

Если значка не видно, macOS убрала его в область `≪` слева — удерживайте **Command** и перетащите; приложение запомнит позицию.

### Файлы конфигурации

```
~/Library/Application Support/4T FTP/config.json   (0600, все серверы; конфиг v1 переносится автоматически)
~/Library/Application Support/4T FTP/rclone.conf   (0600, создаётся при работе, по разделу на сервер, пароль в obscured-виде rclone)
```

Журнал: `~/Library/Logs/4tftp-app.log` (только изменения состояния, с префиксом имени сервера).

> Пароль в `config.json` хранится открытым текстом и доступен локальному пользователю. В продакшене лучше использовать ключи SSH (rclone поддерживает `key_file`).

### Известные ограничения

1. Выгрузка асинхронная — от секунд до десятков секунд до попадания на сервер (зависит от размера и канала); при обрыве ничего не теряется
2. macOS создаёт на томах WebDAV файлы `._*`; приложение удаляет их каждые 5 минут
3. Точка монтирования — `~/Mounts/<имя>`, а не `/Volumes`; в боковую панель Finder нужно добавить один раз
4. Когда сервер недоступен, локальная служба WebDAV не слушает порт, значок показывает вопрос — это нормально
5. Скорость листинга каталогов с десятками тысяч файлов ограничена протоколом WebDAV

### Безопасность

- В репозитории **нет** адресов серверов, учётных данных и паролей
- Передача идёт по SFTP (шифрование SSH); локальный WebDAV слушает только `127.0.0.1`, порт у каждого сервера свой — извне машины недоступен
- Этот локальный участок петли не защищён паролем ради надёжности (`mount_webdav` зависает при интерактивной аутентификации); для доступа к нему нужны права того же локального пользователя
- Телеметрии нет

---

## License / Лицензия

MIT
