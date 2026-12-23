#!/bin/zsh
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
timestamp=$(date +%Y%m%d-%H%M%S)
target_app="/Applications/CmdTab.app"
should_open=true

for arg in "$@"; do
  case "$arg" in
    --no-open)
      should_open=false
      ;;
  esac
done

"$repo_dir/scripts/build-app.sh"

# 若旧的 CmdTab.app 正在运行，先优雅退出再替换。
osascript -e 'tell application "CmdTab" to quit' >/dev/null 2>&1 || true
sleep 0.4
pkill -x "CmdTab" >/dev/null 2>&1 || true
sleep 0.2

if [[ -d "$target_app" ]]; then
  backup_app="/tmp/CmdTab.app.backup-$timestamp"
  mv "$target_app" "$backup_app"
  print "已备份现有应用到: $backup_app"
fi

cp -R "$repo_dir/build/CmdTab.app" "$target_app"

# 检查是否残留旧版 Karabiner / Hammerspoon 切换器配置，如有则备份停用，避免快捷键冲突。
if [[ -f "$HOME/.config/karabiner/karabiner.json" ]] && grep -q "当前屏幕内应用切换" "$HOME/.config/karabiner/karabiner.json" 2>/dev/null; then
  mv "$HOME/.config/karabiner/karabiner.json" "$HOME/.config/karabiner/karabiner.json.disabled-$timestamp"
  print "已备份并停用旧版 Karabiner 冲突配置。"
fi

if [[ -f "$HOME/.hammerspoon/init.lua" ]] && grep -q "currentScreenSwitcher" "$HOME/.hammerspoon/init.lua" 2>/dev/null; then
  mv "$HOME/.hammerspoon/init.lua" "$HOME/.hammerspoon/init.lua.disabled-$timestamp"
  print "已备份并停用旧版 Hammerspoon 切换器脚本。"
fi

if [[ "$should_open" == true ]]; then
  open "$target_app"
fi

print "安装完成: $target_app"
print "请在控制面板中按提示授予「辅助功能」权限；关闭控制面板后应用会保留在菜单栏运行。"
