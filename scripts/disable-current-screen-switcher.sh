#!/bin/zsh
set -euo pipefail

timestamp=$(date +%Y%m%d-%H%M%S)

# 关闭纯原生版 CmdTab.app
osascript -e 'tell application "CmdTab" to quit' >/dev/null 2>&1 || true
pkill -x "CmdTab" >/dev/null 2>&1 || true

# 兼容清理旧版 Karabiner / Hammerspoon 配置（如存在）
if [[ -f "$HOME/.config/karabiner/karabiner.json" ]]; then
  mv "$HOME/.config/karabiner/karabiner.json" "$HOME/.config/karabiner/karabiner.json.disabled-$timestamp"
fi

if [[ -f "$HOME/.hammerspoon/init.lua" ]]; then
  mv "$HOME/.hammerspoon/init.lua" "$HOME/.hammerspoon/init.lua.disabled-$timestamp"
fi

osascript -e 'tell application "Hammerspoon" to quit' >/dev/null 2>&1 || true
osascript -e 'tell application "Karabiner-Elements" to quit' >/dev/null 2>&1 || true

print "当前屏幕切换器已停用，系统原生 Cmd+Tab 已恢复。"
