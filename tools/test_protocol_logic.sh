#!/bin/bash
# 纯 Foundation 逻辑测试：不依赖 SwiftUI / SwiftPM / Xcode.app
# 用法：./tools/test_protocol_logic.sh
set -e
cd "$(dirname "$0")/.."

BIN="$(mktemp -t fourfttp_protocol_logic_test)"
trap 'rm -f "$BIN"' EXIT

# 注意：Swift 多文件编译中只有 main.swift 允许顶层执行语句
swiftc \
    Sources/FourTFTP/ProtocolLogic.swift \
    Sources/FourTFTP/AppLog.swift \
    Sources/FourTFTP/AppConfig.swift \
    Sources/FourTFTP/Localization.swift \
    Sources/FourTFTP/SMBKeychain.swift \
    Sources/FourTFTP/BoundedProcess.swift \
    Sources/FourTFTP/SMBShareDiscovery.swift \
    Sources/FourTFTP/AppModel.swift \
    Sources/FourTFTP/ServerMount.swift \
    Sources/FourTFTP/SettingsView.swift \
    tools/main.swift \
    -o "$BIN"

"$BIN"
