# FourTFTP

A tiny macOS menu bar app that mounts **multiple remote SFTP directories as local disks**, each with its own name, and keeps them alive across network switches, sleep/wake and reconnects.

> 一个 macOS 菜单栏小工具：把任意多台服务器上的目录（SFTP）挂成本机磁盘，每块盘可以用你自己起的名字，切换网络、休眠唤醒后自动重连，读写体验接近本地盘。

---

## 特性

- **多服务器**：想加几台加几台，每台一块独立磁盘，各自独立重连、互不影响
- **盘名自定义**：设置里起的名字就是卷名，支持中文；桌面同时生成一个同名快捷方式
- **菜单栏常驻**，无 Dock 图标，不占屏幕
- **挂载即磁盘**：挂载点是真正的文件系统挂载，任意 App 可直接打开 / 编辑 / 保存
- **自动自愈**：每 20 秒检查服务器、本地服务、挂载状态；断线自动重连，断网超过 2 分钟主动卸载避免访达卡死，网络恢复后自动挂回
- **写入不阻塞**：先落本地缓存立刻返回，后台整文件上传，断网自动续传
- **多并发传输**：单盘内置 8 并发流，千兆内网实测 100MB 约 4 秒
- **图形化设置**：列表 + 表单，可增删改、改名、单独启停、测试连通性
- **开机自启**（可选）
- **不装内核扩展**、不改系统安全设置、不需要 root

## 界面

<img width="520" src="docs/settings.png" alt="设置窗口">

## 工作原理

```
访达 / 任意 App
      │  WebDAV（macOS 原生 webdavfs，用户态，无驱动）
      ▼
每台服务器一个本地 rclone serve webdav（127.0.0.1，独立端口）
      │  SFTP（可配置并发）
      ▼
远程服务器:22  /path/to/dir
```

macOS 自带的 WebDAV 客户端负责"文件系统"这一层，rclone 负责协议转换与缓存。因此不需要 macFUSE、不需要内核扩展、不需要降低系统安全性。

### 挂载是怎么做的

系统自带的 `mount_webdav` 可以把 WebDAV 挂到**任意有写权限的目录**，普通用户就能挂，不需要 root、不弹授权框：

```
mount_webdav -v "<卷名>" http://127.0.0.1:<端口>/ ~/Mounts/<卷名>
```

所以每台服务器挂到 `~/Mounts/<你起的名字>`，卷名就是你的名字（中文也没问题）；桌面再放一个同名符号链接指过去，双击即进。名字重复时目录自动加 `-2`，互不干扰。

> 为什么挂在 `~/Mounts` 而不是 `/Volumes`：`/Volumes` 只有 root 能写，普通用户挂不进去；`~/Mounts` 是等效的真实挂载，只是不在访达侧边栏的"位置"区里。想要侧边栏常驻，把桌面上的盘图标拖进侧边栏即可。

## 环境要求

- macOS 13 及以上（Apple Silicon / Intel）
- Swift 5.9+（Xcode 或 Command Line Tools）
- rclone（**不随仓库分发**，需自行安装）

## 构建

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

## 使用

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

### 如果看不到菜单栏图标

macOS 会在菜单栏空间不足时把图标收进左侧的 `≪` 折叠区。点 `≪` 能看到所有隐藏图标；**按住 Command 拖动图标**可以把它固定到常用位置，本 App 会记住这个位置。

## 配置文件

配置保存在本机，**不进仓库**：

```
~/Library/Application Support/4T FTP/config.json   (600，所有服务器；旧版单服务器配置会自动迁移)
~/Library/Application Support/4T FTP/rclone.conf   (600，运行时生成，每台服务器一段，密码以 rclone obscured 形式存放)
```

日志：`~/Library/Logs/4tftp-app.log`（只记录状态变化，带服务器名前缀）

> 说明：`config.json` 中的密码为明文，仅本机用户可读。生产环境建议改用 SSH 密钥登录（rclone 支持，可在 `rclone.conf` 中改为 `key_file`）。

## 已知限制

1. 上传是异步的，落盘到服务器有秒级到十几秒延迟（大文件看体积和带宽），断网不会丢
2. macOS 会在 WebDAV 卷上生成 `._*` 资源分支文件，App 每 5 分钟自动清理
3. 挂载点在 `~/Mounts/<名字>`，不在 `/Volumes`（详见上文）；访达侧边栏需手动拖入一次
4. 服务器离线时本地 WebDAV 服务不会监听端口，图标显示为问号，属正常
5. 海量小文件目录（几万个文件）的列目录速度受 WebDAV 协议限制

## 安全

- 仓库中**不含**任何服务器地址、账号、密码
- 传输走 SFTP（SSH 加密）；本地 WebDAV 只监听 `127.0.0.1` 且端口每台不同，本机之外无法访问
- 本地回环这一跳为便利性未设口令（`mount_webdav` 在认证互动时不可靠）；能访问它的前提是已经拿到本机同一用户的权限
- 不收集任何遥测

## License

MIT
