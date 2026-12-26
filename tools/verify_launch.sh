#!/bin/bash
# 隔离 HOME 直接启动构建产物验证：确认无 SIGTRAP / dispatch_once 重入崩溃。
# 用法：./tools/verify_launch.sh [app-binary]
# 默认使用 INSTALL_DIR=/tmp/fourfttp-build-check 组装出的 App 二进制。
set -euo pipefail
cd "$(dirname "$0")/.."

APP_BIN="${1:-/tmp/fourfttp-build-check/4T FTP.app/Contents/MacOS/FourTFTP}"
if [ ! -x "$APP_BIN" ]; then
    echo "FAIL 找不到可执行构建产物: $APP_BIN"
    exit 1
fi

ISOLATED_HOME="$(mktemp -d /tmp/fourfttp-launch-verify-XXXXXX)"
REPORT_DIR="$ISOLATED_HOME/diagnostic-reports"
mkdir -p "$REPORT_DIR" "$ISOLATED_HOME/tmp" "$ISOLATED_HOME/Library/Logs" \
         "$ISOLATED_HOME/Desktop" "$ISOLATED_HOME/Mounts" \
         "$ISOLATED_HOME/Library/Application Support/4T FTP"
trap 'rm -rf "$ISOLATED_HOME"' EXIT

# 隔离配置含同名 SMB 条目（触发 uniqueSlug -2 分支），不含任何真实凭据。
python3 - "$ISOLATED_HOME" <<'PY'
import json, os, sys
home = sys.argv[1]
support = os.path.join(home, "Library", "Application Support", "4T FTP")
config = {"servers": [
    {"name": "NAS", "host": "127.0.0.1", "port": 445, "username": "u", "password": "",
     "protocolType": "smb", "smbShare": "S", "remotePath": "", "webdavPort": 18099, "enabled": True},
    {"name": "NAS", "host": "127.0.0.2", "port": 445, "username": "u", "password": "",
     "protocolType": "smb", "smbShare": "S", "remotePath": "", "webdavPort": 18100, "enabled": True}
]}
with open(os.path.join(support, "config.json"), "w") as f:
    json.dump(config, f)
# 构造含密码行的异常残留目录，验证启动前清理逻辑在隔离 HOME 内生效。
stale = os.path.join(support, "smb-home-srv_stale", "Library", "Preferences")
os.makedirs(stale, exist_ok=True)
with open(os.path.join(stale, "nsmb.conf"), "w") as f:
    f.write("[default]\nminauth=ntlmv2\nsoft=yes\nnotify_off=yes\n\n[srv_stale]\npassword=DUMMY_TEST_ONLY\n")
os.chmod(os.path.join(stale, "nsmb.conf"), 0o600)
PY

START_TS="$(date '+%Y-%m-%d %H:%M:%S')"

# CFFIXED_USER_HOME 让 macOS Foundation 真正重定向 HOME（仅设置 HOME 会被 pwd 数据库覆盖）；
# 重定向崩溃报告目录，确保不污染用户真实 DiagnosticReports，同时可精确检测新崩溃。
env -i \
    HOME="$ISOLATED_HOME" \
    CFFIXED_USER_HOME="$ISOLATED_HOME" \
    TMPDIR="$ISOLATED_HOME/tmp" \
    USER="$(id -un)" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    "$APP_BIN" > "$ISOLATED_HOME/launch.out" 2> "$ISOLATED_HOME/launch.err" &
PID=$!

ALIVE=1
for i in $(seq 1 8); do
    sleep 1
    if ! kill -0 "$PID" 2>/dev/null; then
        ALIVE=0
        wait "$PID" || RC=$?
        break
    fi
done

if [ "$ALIVE" -eq 1 ]; then
    echo "PASS  启动后存活 8s pid=${PID}（无 SIGTRAP / dispatch_once 重入）"
    kill "$PID" 2>/dev/null || true
    wait "$PID" || RC=$?
    echo "INFO  主动终止退出码 rc=$RC (143=SIGTERM)"
else
    echo "FAIL  启动后 ${i}s 内退出 rc=${RC:-unknown}"
fi

echo "--- stdout ---"
cat "$ISOLATED_HOME/launch.out"
echo "--- stderr ---"
cat "$ISOLATED_HOME/launch.err"
echo "--- isolated app log ---"
cat "$ISOLATED_HOME/Library/Logs/4tftp-app.log" 2>/dev/null || true
echo "--- isolated support dir ---"
ls -la "$ISOLATED_HOME/Library/Application Support/4T FTP"

FAILURES=0
if [ "$ALIVE" -ne 1 ] || [ "${RC:-0}" -eq -5 ] || [ "${RC:-0}" -eq 133 ]; then
    echo "FAIL  进程未通过存活验证（rc=${RC:-unknown}）"
    FAILURES=$((FAILURES + 1))
fi
if grep -q "BUG IN CLIENT OF LIBDISPATCH" "$ISOLATED_HOME"/launch.out "$ISOLATED_HOME"/launch.err 2>/dev/null; then
    echo "FAIL  输出包含 libdispatch 重入崩溃信息"
    FAILURES=$((FAILURES + 1))
fi
# 同时检查隔离 HOME 与用户诊断目录（按启动时间过滤），避免漏报任何新崩溃。
# 注意：CFFIXED_USER_HOME 会让崩溃报告落到隔离目录，真实用户配置与目录不会被覆盖。
USER_REPORTS="$(ls -1dt "$HOME/Library/Logs/DiagnosticReports"/FourTFTP-*.ips 2>/dev/null | head -1 || true)"
if [ -d "$ISOLATED_HOME/Library/Logs/DiagnosticReports" ] && \
   [ -n "$(find "$ISOLATED_HOME/Library/Logs/DiagnosticReports" -name 'FourTFTP-*.ips' -newermt "$START_TS" -print -quit)" ]; then
    echo "FAIL  隔离 HOME 生成了新的 FourTFTP 崩溃报告"
    FAILURES=$((FAILURES + 1))
elif [ -n "$USER_REPORTS" ] && [ "$(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$USER_REPORTS")" \> "$START_TS" ]; then
    echo "FAIL  用户诊断目录生成了新的 FourTFTP 崩溃报告: $USER_REPORTS"
    FAILURES=$((FAILURES + 1))
fi
if [ -d "$ISOLATED_HOME/Library/Application Support/4T FTP/smb-home-srv_stale" ]; then
    echo "FAIL  含密码的 smb-home 残留未被清理"
    FAILURES=$((FAILURES + 1))
fi
for f in "$ISOLATED_HOME"/Library/Application\ Support/4T\ FTP/smb-home-*/Library/Preferences/nsmb.conf; do
    [ -f "$f" ] || continue
    if grep -q "password=" "$f"; then
        echo "FAIL  隔离 nsmb.conf 存在明文密码残留"
        FAILURES=$((FAILURES + 1))
    fi
    PERM="$(stat -f '%Lp' "$f")"
    if [ "$PERM" != "600" ]; then
        echo "FAIL  隔离 nsmb.conf 权限不是 0600（实际 $PERM）"
        FAILURES=$((FAILURES + 1))
    fi
done
if grep -q '\[NAS\] SMB 挂载跳过' "$ISOLATED_HOME/Library/Logs/4tftp-app.log" 2>/dev/null && \
   grep -q '\[NAS-2\] SMB 挂载跳过' "$ISOLATED_HOME/Library/Logs/4tftp-app.log" 2>/dev/null; then
    echo "PASS  同名 SMB 配置按统一命名规则生成 NAS 与 NAS-2 挂载实例"
else
    echo "FAIL  未观察到同名 SMB 配置的唯一化挂载实例"
    FAILURES=$((FAILURES + 1))
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "RESULT: LAUNCH VERIFY FAIL ($FAILURES)"
    exit 1
fi
echo "RESULT: LAUNCH VERIFY PASS"
