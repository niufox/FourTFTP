# FourTFTP

Mount remote SFTP directories as local disks on macOS — menu bar app, multiple servers, custom volume names, auto-reconnect.

**English** · [简体中文](README.md) · [Русский](README.ru.md)

---

## What it is

A tiny macOS menu bar app that mounts **multiple remote SFTP directories as local disks**, each with its own name, and keeps them alive across network switches, sleep/wake and reconnects.

## Features

- **Multiple servers** — add as many as you want; every server is an independent disk with its own reconnect loop
- **Custom volume names** — the name you type in Settings becomes the volume name (Chinese, Cyrillic and other non-ASCII names work); a matching shortcut is placed on the Desktop
- **Lives in the menu bar** — no Dock icon, no clutter
- **Real mount** — the mount point is a genuine filesystem mount, any app can open / edit / save files there
- **Self-healing** — checks server, local service and mount state every 20 s; reconnects after a drop, unmounts after 2 minutes offline to keep Finder responsive, remounts automatically when the network comes back
- **Non-blocking writes** — data is written to a local cache and returned immediately, uploaded in the background, resumed after a disconnect
- **Parallel transfers** — 8 concurrent streams per disk; ~100 MB in about 4 s on gigabit LAN
- **Graphical settings** — list + form, add/remove/edit/rename, enable each server separately, test connectivity
- **Trilingual UI** — Simplified Chinese / English / Russian, switchable in Settings, follows the system by default
- **Launch at login** (optional)
- **No kernel extension**, no security downgrade, no root required

## Screenshot

<img width="520" src="docs/settings.png" alt="Settings window">

## How it works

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

## Requirements

- macOS 13 or later (Apple Silicon / Intel)
- Swift 5.9+ (Xcode or Command Line Tools)
- rclone (**not bundled** with this repo)

## Build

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

## Usage

1. On first launch the settings window opens automatically (when no server exists); afterwards use “Settings…” in the menu
2. Press `+`: name, host, port, user, password, absolute remote path
3. Press Add & Mount — a disk named by you appears on the Desktop in a few seconds
4. To rename: select the server, change the name, save — the disk remounts under the new name
5. To pin it in the Finder sidebar: drag the Desktop disk icon into the sidebar
6. To change the UI language: use the Language menu at the bottom of the settings sidebar; the app restarts automatically

Open settings directly:

```bash
open -a "/Applications/4T FTP.app" --args --settings
```

## Menu bar icons

| Icon | Meaning |
|---|---|
| Solid drive | at least one disk is mounted |
| Drive with cross | service ready, not mounted |
| Drive with question mark | not configured, or all servers unreachable |

If the icon is hidden, macOS moved it into the `≪` overflow area on the left — hold **Command** and drag it out; the app remembers the position.

## Configuration files

```
~/Library/Application Support/4T FTP/config.json   (0600, all servers; v1 single-server config is migrated)
~/Library/Application Support/4T FTP/rclone.conf   (0600, generated at runtime, one section per server, password stored rclone-obscured)
```

Log: `~/Library/Logs/4tftp-app.log` (state changes only, prefixed with the server name).

> The password in `config.json` is plain text readable by the local user. Prefer SSH keys in production (rclone supports `key_file` in `rclone.conf`).

## Known limitations

1. Uploads are asynchronous — a few seconds to a dozen seconds to land on the server (speed and bandwidth dependent); nothing is lost on disconnect
2. macOS creates `._*` AppleDouble files on WebDAV volumes; the app cleans them up every 5 minutes
3. The mount point is `~/Mounts/<name>`, not `/Volumes` (see above); add it to the Finder sidebar once
4. When the server is offline the local WebDAV service does not listen and the icon shows a question mark — expected
5. Listing directories with tens of thousands of files is limited by the WebDAV protocol

## Security

- This repository contains **no** server addresses, accounts or passwords
- Transport is SFTP (SSH-encrypted); the local WebDAV endpoint listens on `127.0.0.1` only, on a distinct port per server — unreachable from outside the machine
- That loopback hop is unauthenticated for reliability (`mount_webdav` hangs on interactive auth); reaching it requires the same local user's privileges
- No telemetry

## License

MIT
