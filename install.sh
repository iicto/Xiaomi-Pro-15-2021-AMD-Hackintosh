#!/bin/zsh
set -euo pipefail

# ==============================================================================
# 小米笔记本 Pro 15 2021 锐龙版 (R7 5800H) macOS Sequoia 全栈一键安装脚本
# 覆盖：自适应温控 v2、OLED 16格硬件调光与三指手势、零轮询蓝牙唤醒自愈、
#       S3 黄金电源参数、内建双数字麦克风 (AuxKC)、桌面便捷切换 App
# ==============================================================================

KIT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKIP_MIC=0
for arg in "$@"; do
  case "$arg" in
    --skip-mic) SKIP_MIC=1 ;;
  esac
done

if [[ "$(id -u)" -ne 0 ]]; then
  echo "❌ 请使用管理员权限运行此安装脚本："
  echo "   sudo ./install.sh"
  exit 1
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || true)}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  echo "❌ 无法识别当前桌面登录用户，请在桌面终端下运行 sudo ./install.sh"
  exit 1
fi
TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
TARGET_HOME="$(eval echo "~${TARGET_USER}")"

echo "================================================================="
echo "  小米笔记本 Pro 15 锐龙版 (R7 5800H) 系统增强套件安装器"
echo "  当前目标用户: ${TARGET_USER} (uid=${TARGET_UID})"
echo "================================================================="

# ------------------------------------------------------------------
# 1. 部署核心二进制、通用脚本与 ZenMaster 模块至 /usr/local
# ------------------------------------------------------------------
echo "📦 [1/6] 安装温控引擎、OLED 调光库、蓝牙恢复工具与通用脚本..."
mkdir -p /usr/local/bin /usr/local/lib /usr/local/var/ryzenadj \
         /usr/local/share/xiaomipro15/scripts /usr/local/share/xiaomipro15/python

install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_thermal/bin/ryzenadj-autoscale" /usr/local/bin/ryzenadj-autoscale
install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_thermal/bin/ryzenadj-macos"     /usr/local/bin/ryzenadj-macos
install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_bluetooth/bin/bt_usb_recover" /usr/local/bin/bt_usb_recover
install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_oled_gesture/bin/libthree_finger_tap.dylib" /usr/local/lib/libthree_finger_tap.dylib

for s in run_ryzenadj_profile.sh run_ryzenadj_auto.sh run_ryzenadj_endurance.sh \
         run_ryzenadj_performance60.sh run_ryzenadj_performance.sh show_ryzenadj_status.sh; do
  install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_thermal/scripts/$s" "/usr/local/share/xiaomipro15/scripts/$s"
done
install -o root -g wheel -m 0755 "$KIT_DIR/enhancements_thermal/scripts/xiaomipro15-smu-read" /usr/local/bin/xiaomipro15-smu-read

rm -rf /usr/local/share/xiaomipro15/python/zenmaster
cp -R "$KIT_DIR/enhancements_thermal/zenmaster" /usr/local/share/xiaomipro15/python/
chown -R root:wheel /usr/local/share/xiaomipro15/python/zenmaster
chmod -R a+rX /usr/local/share/xiaomipro15/python/zenmaster

ln -sf /usr/local/share/xiaomipro15/scripts/show_ryzenadj_status.sh /usr/local/bin/ryzen-status
ln -sf /usr/local/share/xiaomipro15/scripts/run_ryzenadj_profile.sh /usr/local/bin/ryzen-mode

# 初始化可读写状态目录（使切档无需写密码文件）
chmod 1777 /usr/local/var/ryzenadj
[[ -f /usr/local/var/ryzenadj/governor-mode ]] || printf 'auto\n' > /usr/local/var/ryzenadj/governor-mode
chmod 0666 /usr/local/var/ryzenadj/* 2>/dev/null || true

# ------------------------------------------------------------------
# 2. 配置精细化 sudoers 白名单（免去明文密码文件风险）
# ------------------------------------------------------------------
echo "🔐 [2/6] 配置精细化 sudoers 免密白名单..."
TMP_SUDOERS="$(mktemp /tmp/xiaomipro15_sudoers.XXXXXX)"
cat > "$TMP_SUDOERS" <<EOF
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/bin/ryzenadj-macos
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/bin/ryzenadj-autoscale --test-probe
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/bin/xiaomipro15-smu-read
${TARGET_USER} ALL=(root) NOPASSWD: /usr/bin/pkill -HUP -x ryzenadj-autoscale
${TARGET_USER} ALL=(root) NOPASSWD: /usr/bin/pkill -USR1 -x ryzenadj-autoscale
EOF
if visudo -cf "$TMP_SUDOERS" >/dev/null 2>&1; then
  install -o root -g wheel -m 0440 "$TMP_SUDOERS" /etc/sudoers.d/xiaomipro15_ryzenadj
  rm -f "$TMP_SUDOERS"
else
  rm -f "$TMP_SUDOERS"
  echo "⚠️  sudoers 语法检查未通过，已跳过（切档时将由系统弹窗询问密码）。"
fi

# ------------------------------------------------------------------
# 3. 安装系统级 Root 后台服务 (自适应温控 + 零轮询蓝牙唤醒自愈)
# ------------------------------------------------------------------
echo "⚙️  [3/6] 部署并启动系统级 LaunchDaemons..."
launchctl bootout system/com.xiaomipro15.ryzenadj.autoscale 2>/dev/null || true
launchctl bootout system/com.xiaomipro15.bt.wakerecover 2>/dev/null || true

install -o root -g wheel -m 0644 "$KIT_DIR/enhancements_thermal/com.xiaomipro15.ryzenadj.autoscale.plist" \
  /Library/LaunchDaemons/com.xiaomipro15.ryzenadj.autoscale.plist
install -o root -g wheel -m 0644 "$KIT_DIR/enhancements_bluetooth/com.xiaomipro15.bt.wakerecover.plist" \
  /Library/LaunchDaemons/com.xiaomipro15.bt.wakerecover.plist

launchctl enable system/com.xiaomipro15.ryzenadj.autoscale
launchctl enable system/com.xiaomipro15.bt.wakerecover
launchctl bootstrap system /Library/LaunchDaemons/com.xiaomipro15.ryzenadj.autoscale.plist
launchctl bootstrap system /Library/LaunchDaemons/com.xiaomipro15.bt.wakerecover.plist

# ------------------------------------------------------------------
# 4. 安装 OLED 调光、三指手势、MagicGesture 与桌面快捷控制 App
# ------------------------------------------------------------------
echo "🖥️  [4/6] 安装 OLED 原生调光引擎、手势工具与温控快捷 App..."
rm -rf /Applications/MagicGesture.app
cp -R "$KIT_DIR/enhancements_oled_gesture/MagicGesture.app" /Applications/MagicGesture.app
chown -R "$TARGET_USER:$TARGET_GROUP" /Applications/MagicGesture.app
xattr -cr /Applications/MagicGesture.app 2>/dev/null || true

mkdir -p "${TARGET_HOME}/Library/LaunchAgents"
chown "$TARGET_USER:$TARGET_GROUP" "${TARGET_HOME}/Library/LaunchAgents"

launchctl bootout "gui/${TARGET_UID}/com.xiaomipro15.threefingertap" 2>/dev/null || true
launchctl bootout "gui/${TARGET_UID}/com.xiaomipro15.magicgesture" 2>/dev/null || true

install -o "$TARGET_USER" -g "$TARGET_GROUP" -m 0644 \
  "$KIT_DIR/enhancements_oled_gesture/com.xiaomipro15.threefingertap.plist" \
  "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.threefingertap.plist"
install -o "$TARGET_USER" -g "$TARGET_GROUP" -m 0644 \
  "$KIT_DIR/enhancements_oled_gesture/com.xiaomipro15.magicgesture.plist" \
  "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.magicgesture.plist"

launchctl enable "gui/${TARGET_UID}/com.xiaomipro15.threefingertap" 2>/dev/null || true
launchctl enable "gui/${TARGET_UID}/com.xiaomipro15.magicgesture" 2>/dev/null || true
launchctl bootstrap "gui/${TARGET_UID}" "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.threefingertap.plist" || true
launchctl bootstrap "gui/${TARGET_UID}" "${TARGET_HOME}/Library/LaunchAgents/com.xiaomipro15.magicgesture.plist" || true

# 现场编译轻量级中文控制 App 到 /Applications/
build_apple_app() {
  local app_name="$1"
  local script_cmd="$2"
  local app_path="/Applications/${app_name}.app"
  rm -rf "$app_path"
  osacompile -o "$app_path" -e "$script_cmd"
  chown -R "$TARGET_USER:$TARGET_GROUP" "$app_path"
}

build_apple_app "RyzenAdj-智能自动"   'do shell script "/usr/local/share/xiaomipro15/scripts/run_ryzenadj_auto.sh"
display notification "已切回 智能自适应 温控模式 (Idle 56°C ~ Turbo 85°C)" with title "RyzenAdj"'
build_apple_app "RyzenAdj-续航55度"   'do shell script "/usr/local/share/xiaomipro15/scripts/run_ryzenadj_endurance.sh"
display notification "已锁定 55°C 最长续航档" with title "RyzenAdj"'
build_apple_app "RyzenAdj-静音60度"   'do shell script "/usr/local/share/xiaomipro15/scripts/run_ryzenadj_performance60.sh"
display notification "已锁定 60°C 静音办公档" with title "RyzenAdj"'
build_apple_app "RyzenAdj-性能85度"   'do shell script "/usr/local/share/xiaomipro15/scripts/run_ryzenadj_performance.sh"
display notification "已锁定 85°C 插电性能档" with title "RyzenAdj"'
build_apple_app "RyzenAdj-当前状态"   'set st to do shell script "/usr/local/share/xiaomipro15/scripts/show_ryzenadj_status.sh"
display dialog st with title "小米 Pro 15 SMU 实时硬件状态" buttons {"确定"} default button 1'

# ------------------------------------------------------------------
# 5. 应用 S3 休眠黄金电源参数与 OLED 显示/Chrome 蓝牙策略
# ------------------------------------------------------------------
echo "🔋 [5/6] 应用 S3 纯内存挂起与 OLED/Chrome 防冲突系统参数..."
pmset -a standby 0 hibernatemode 0 lowpowermode 1 powernap 0 \
         tcpkeepalive 0 womp 0 proximitywake 0 networkoversleep 0 \
         displaysleep 15 disksleep 10 sleep 0

sudo -u "$TARGET_USER" defaults write com.apple.universalaccess reduceTransparency -bool false
sudo -u "$TARGET_USER" defaults write com.google.Chrome DefaultBluetoothDevicesSetting -int 2 2>/dev/null || true
sudo -u "$TARGET_USER" defaults write com.google.Chrome DefaultBluetoothScanningSetting -int 2 2>/dev/null || true

# ------------------------------------------------------------------
# 6. 部署内建双数字麦克风与 AuxKC 重构
# ------------------------------------------------------------------
if [[ "$SKIP_MIC" -eq 0 ]]; then
  echo "🎙️  [6/6] 部署内建双数字麦克风 (AMDMicrophoneContinuity) 并重建 AuxKC..."
  if ! "$KIT_DIR/enhancements_microphone/install_amdmicrophone.sh"; then
    echo "⚠️  麦克风 AuxKC 安装未完成（可能尚未打开系统驱动授权或缺少内核缓存），可重启并关闭 SIP 后再单独执行："
    echo "    sudo $KIT_DIR/enhancements_microphone/install_amdmicrophone.sh"
  fi
else
  echo "⏭️  [6/6] 已根据 --skip-mic 参数跳过麦克风 AuxKC 安装。"
fi

echo "================================================================="
echo "🎉 小米笔记本 Pro 15 锐龙版全部系统增强套件安装完成！"
echo "================================================================="
echo "⚠️  最后 2 步手动必做确认："
echo "  1. 打开「系统设置 → 隐私与安全性 → 辅助功能」，"
echo "     点左下角 '+'，按 Command+Shift+G 输入 /bin/zsh 并打开开关，"
echo "     同时将 MagicGesture 也勾选授权（用于 F4/F5 OLED 调光与三指关窗）；"
echo "  2. 正常重启一次 Mac（使内建双数字麦克风 AuxKC 生效）。"
echo ""
echo "💡 日常终端实用命令："
echo "  ryzen-status                      # 查看真实 SMU 温度、功耗与频率"
echo "  /usr/local/bin/bt_usb_recover --check  # 检查 AX200 蓝牙与固件状态"
echo "================================================================="
