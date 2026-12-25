#!/bin/bash
# 一键构建 4T FTP.app
# 用法：./build.sh                 安装到 /Applications
#      INSTALL_DIR=~ ./build.sh    安装到当前用户目录
set -e
cd "$(dirname "$0")"

APP_NAME="4T FTP"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
DEST="$INSTALL_DIR/$APP_NAME.app"

# ---- 定位 rclone ----
RCLONE_SRC=""
for c in "./bin/rclone" "$(command -v rclone 2>/dev/null || true)" "$HOME/bin/rclone"; do
    if [ -n "$c" ] && [ -x "$c" ]; then RCLONE_SRC="$c"; break; fi
done
if [ -z "$RCLONE_SRC" ]; then
    echo "✗ 找不到 rclone。"
    echo "  方式一：brew install rclone"
    echo "  方式二：从 https://rclone.org/downloads/ 下载后放到 ./bin/rclone"
    exit 1
fi
echo "==> 使用 rclone: $RCLONE_SRC"

echo "==> 编译"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)"

echo "==> 组装 $APP_NAME.app"
rm -rf "$DEST"
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources"
cp "$BIN_PATH/FourTFTP" "$DEST/Contents/MacOS/FourTFTP"
cp Info.plist "$DEST/Contents/Info.plist"
cp "$RCLONE_SRC" "$DEST/Contents/Resources/rclone"
chmod +x "$DEST/Contents/MacOS/FourTFTP" "$DEST/Contents/Resources/rclone"

echo "==> ad-hoc 签名"
codesign --force --deep --sign - "$DEST" 2>&1 | tail -1 || true

echo "==> 完成：$DEST"
echo "    首次启动会要求填写服务器地址、账号、密码，保存后可随时在菜单「设置…」修改。"
