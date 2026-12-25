# FourTFTP

A tiny macOS menu bar app that mounts a remote directory over **SFTP** as a **local disk**, and keeps it alive across network switches, sleep/wake and reconnects.

> 一个 macOS 菜单栏小工具：把任意服务器上的目录（SFTP）挂成本机磁盘，切换网络、休眠唤醒后自动重连，读写体验接近本地盘。

---

## 特性

- **菜单栏常驻**，无 Dock 图标，不占屏幕
- **挂载即磁盘**：挂载点出现在访达，任意 App 可直接打开 / 编辑 / 保存
- **自动自愈**：每 20 秒检查服务器、本地服务、挂载状态，断线自动重连、断网超过 2 分钟主动卸载避免访达卡死
- **写入不阻塞**：先落本地缓存立刻返回，后台整文件上传，断网自动续传
- **多并发传输**：内置 8 并发流，千兆内网实测 100MB 约 4 秒
- **图形化设置**：服务器地址 / 端口 / 账号 / 密码 / 远程目录，带连通性测试
- **开机自启**（可选）
- **不装内核扩展**、不改系统安全设置、不需要 root

## 界面

<img width="500" src="docs/settings.png" alt="设置窗口">

## 工作原理

```
访达 / 任意 App
      │  WebDAV（macOS 原生 webdavfs，用户态，无驱动）
      ▼
本地 rclone serve webdav（127.0.0.1）
      │  SFTP（可配置并发）
      ▼
远程服务器:22  /path/to/dir
```

macOS 自带的 WebDAV 客户端负责“文件系统”这一层，rclone 负责协议转换与缓存。因此不需要 macFUSE、不需要内核扩展、不需要降低系统安全性。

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

1. 首次启动会自动弹出设置窗口，填服务器地址、端口、账号、密码、远程绝对路径
2. 保存后自动连接并挂载，桌面会出现 `4T-FTP盘` 别名
3. 之后可在菜单栏图标里随时：
   - 打开磁盘 / 挂载 / 卸载 / 立即重连
   - 开关自动重连、开机自启
   - 修改设置、查看日志

### 菜单栏图标含义

| 图标 | 含义 |
|---|---|
| 实心硬盘 | 已挂载，正常 |
| 硬盘带叉 | 服务就绪但未挂载 |
| 硬盘带问号 | 未配置，或服务器不可达 |

## 配置文件

配置保存在本机，**不进仓库**：

```
~/Library/Application Support/4T FTP/config.json   (600)
~/Library/Application Support/4T FTP/rclone.conf   (600，运行时生成，密码以 rclone obscured 形式存放)
```

日志：`~/Library/Logs/4tftp-app.log`（只记录状态变化）

> 说明：`config.json` 中的密码为明文，仅本机用户可读。生产环境建议改用 SSH 密钥登录（rclone 支持，可在 `rclone.conf` 中改为 `key_file`）。

## 已知限制

1. 上传是异步的，落盘到服务器有秒级到十几秒延迟（大文件看体积和带宽），断网不会丢
2. macOS 会在 WebDAV 卷上生成 `._*` 资源分支文件，App 每 5 分钟自动清理
3. 挂载点固定为 `/Volumes/<回环地址>`，卷名跟随 URL 主机名，不易自定义
4. 海量小文件目录（几万个文件）的列目录速度受 WebDAV 协议限制

## 安全

- 仓库中**不含**任何服务器地址、账号、密码
- 传输走 SFTP（SSH 加密），本地 WebDAV 只监听 `127.0.0.1`
- 不收集任何遥测

## License

MIT
