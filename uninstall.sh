#!/bin/zsh
set -euo pipefail

# ==============================================================================
# 小米笔记本 Pro 15 锐龙版 (R7 5800H) 系统增强套件卸载还原脚本
# ==============================================================================

KIT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ "$(id -u)" -ne 0 ]]; then
  echo "❌ 请使用 sudo ./uninstall.sh 运行卸载脚本"
  exit 1
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || true)}"
TARGET_UID="$(id -u "$TARGET_USER" 2>/dev/null || echo "")"
TARGET_HOME="$(eval echo "~${TARGET_USER}" 2>/dev/null || echo "")"

echo "正在停止并移除系统级服务..."
launchctl bootout system/com.xiaomipro15.ryzenadj.autoscale 2>/dev/null || true
launchctl bootout system/com.xiaomipro15.bt.wakerecover 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.xiaomipro15.ryzenadj.autoscale.plist
rm -f /Library/LaunchDaemons/com.xiaomipro15.bt.wakerecover.plist

if [[ -n "$TARGET_UID" && -n "$TARGET_HOME" ]]; then
  echo "正在停止并移除用户级 OLED 调光与手势服务..."
  launchctl bootout "gui/${TARGET_UID}/com.xiaomipro15.threefingertap" 2>/dev/null || true
  launchctl bootout "gui/${TARGET_UID}/com.xiaomipro15.magicgesture" 2>/dev/null || true
  rm -f "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.threefingertap.plist"
  rm -f "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.magicgesture.plist"
fi

echo "正在清理全局工具、脚本、状态与桌面 App..."
rm -f /etc/sudoers.d/xiaomipro15_ryzenadj
rm -f /usr/local/bin/ryzenadj-autoscale /usr/local/bin/ryzenadj-macos \
      /usr/local/bin/bt_usb_recover /usr/local/bin/xiaomipro15-smu-read \
      /usr/local/bin/ryzen-status /usr/local/bin/ryzen-mode
rm -f /usr/local/lib/libthree_finger_tap.dylib
rm -rf /usr/local/share/xiaomipro15 /usr/local/var/ryzenadj
rm -rf /Applications/MagicGesture.app \
       "/Applications/指纹电源助手.app" \
       "/Applications/RyzenAdj-智能自动.app" \
       "/Applications/RyzenAdj-续航55度.app" \
       "/Applications/RyzenAdj-静音60度.app" \
       "/Applications/RyzenAdj-性能85度.app" \
       "/Applications/RyzenAdj-当前状态.app"

if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  sudo -u "$TARGET_USER" osascript -e 'tell application "System Events" to delete (every login item whose name is "指纹电源助手")' >/dev/null 2>&1 || true
  pkill -x FpPowerMenu 2>/dev/null || true
  [[ -L "${TARGET_HOME}/Documents/codex/scripts" ]] && rm -f "${TARGET_HOME}/Documents/codex/scripts"
  [[ -L "${TARGET_HOME}/Library/Application Support/ryzenadj-macos" ]] && rm -f "${TARGET_HOME}/Library/Application Support/ryzenadj-macos"
fi

if [[ -x "$KIT_DIR/enhancements_fingerprint/uninstall.sh" ]] && \
   [[ -e /Library/LaunchDaemons/com.fpc.fpcd.plist || -e /usr/local/bin/fpctid ]]; then
  echo "正在清理 FPC 指纹驱动组件..."
  /bin/sh "$KIT_DIR/enhancements_fingerprint/uninstall.sh" "$@" || true
fi

echo "✅ 已卸载全部系统增强软件组件（/Library/Extensions/AMDMicrophoneContinuity.kext 与 AuxKC 未移除以防止破坏内核缓存）。"
