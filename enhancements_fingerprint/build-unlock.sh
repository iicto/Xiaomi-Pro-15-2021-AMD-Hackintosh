#!/bin/sh
# build-unlock.sh — 编译并安装 FpcUnlock.app（锁屏 / 系统认证框指纹代填）
#
#   ./build-unlock.sh   编译 → 提权安装（优先 sudo 可刷指纹；遇权限拦截自动退回图形授权框）
#                       → 生成 LaunchAgent → 自动检查并引导辅助功能授权
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HERE/build/FpcUnlock.app"
BIN="$APP/Contents/MacOS/FpcUnlock"
PLIST="$HERE/src/FpcUnlock-Info.plist"
[ -f "$PLIST" ] || PLIST="$HERE/FpcUnlock.app/Contents/Info.plist"
TARGET="/Applications/FpcUnlock.app"

# ============================ root 阶段 ============================
if [ "${1:-}" = "--root" ]; then
    UID_="${2:-}"; UNAME_="${3:-}"; HOME_="${4:-}"
    if [ -z "$UID_" ] || [ -z "$UNAME_" ] || [ -z "$HOME_" ]; then
        echo "内部参数缺失：--root <uid> <user> <home>" >&2
        exit 2
    fi
    GROUP_=$(/usr/bin/id -gn "$UNAME_" 2>/dev/null || echo staff)

    # 彻底清理早期遗留的 KeepAlive 安装任务，防止客户端反复重启
    /bin/launchctl bootout system/fpcdep 2>/dev/null || true
    /bin/launchctl remove fpcdep 2>/dev/null || true

    CDHASH=$(codesign -dvvv "$APP" 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')
    [ -n "$CDHASH" ] || { echo "取不到 cdhash，签名可能失败" >&2; exit 1; }

    # 停掉旧实例；bootout 是异步的，等它真的消失
    /bin/launchctl bootout "gui/$UID_/com.fpc.unlock" 2>/dev/null || true
    pkill -TERM -f "$TARGET/Contents/MacOS/FpcUnlock" 2>/dev/null || true
    i=0
    while pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1 && [ "$i" -lt 15 ]; do
        i=$((i + 1)); sleep 0.2
    done
    # 还在就上 KILL：留着旧进程会导致装了新包却仍跑旧二进制
    if pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1; then
        pkill -KILL -f "$TARGET/Contents/MacOS/FpcUnlock" 2>/dev/null || true
        sleep 0.5
    fi
    if pgrep -f "$TARGET/Contents/MacOS/FpcUnlock" >/dev/null 2>&1; then
        echo "错误：旧实例杀不掉，请手动结束该进程后再装" >&2
        exit 1
    fi

    /bin/rm -rf "$TARGET"
    /usr/bin/ditto "$APP" "$TARGET"
    /usr/sbin/chown -R root:wheel "$TARGET"
    /bin/chmod -R go-w "$TARGET"
    /usr/bin/xattr -cr "$TARGET" 2>/dev/null || true

    # ---- LaunchAgent：按当前用户动态生成，不再写死 gui/501 与 /Users/ht ----
    LA_DIR="$HOME_/Library/LaunchAgents"
    /bin/mkdir -p "$LA_DIR"
    cat > "$LA_DIR/com.fpc.unlock.plist" <<EOS
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.fpc.unlock</string>
    <key>ProgramArguments</key>
    <array>
        <string>$TARGET/Contents/MacOS/FpcUnlock</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardErrorPath</key>
    <string>$HOME_/Library/Logs/FpcUnlock.stderr.log</string>
    <key>StandardOutPath</key>
    <string>$HOME_/Library/Logs/FpcUnlock.stderr.log</string>
</dict>
</plist>
EOS
    /bin/chmod 644 "$LA_DIR/com.fpc.unlock.plist"
    /usr/sbin/chown "$UNAME_":"$GROUP_" "$LA_DIR/com.fpc.unlock.plist"

    i=0
    while ! /bin/launchctl bootstrap "gui/$UID_" "$LA_DIR/com.fpc.unlock.plist" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge 10 ]; then
            echo "错误：LaunchAgent 加载失败" >&2
            /bin/launchctl print "gui/$UID_/com.fpc.unlock" 2>&1 | head -6 >&2 || true
            exit 1
        fi
        sleep 0.3
    done
    /bin/launchctl enable "gui/$UID_/com.fpc.unlock" 2>/dev/null || true
    # 兜底：即使上面的 bootstrap 因为"作业已存在"被当成空操作，
    # kickstart -k 也会强制重启，确保跑的是刚装进去的二进制。
    /bin/launchctl kickstart -k "gui/$UID_/com.fpc.unlock" 2>/dev/null || true

    echo "installed $TARGET"
    echo "cdhash $CDHASH"
    echo "agent $LA_DIR/com.fpc.unlock.plist"
    exit 0
fi

# ============================ 用户阶段 ============================
# 优先从参数环境取，其次识别 SUDO_USER 与控制台桌面用户，防止误装进 /var/root
ConsoleUser=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || echo "")
UNAME_="${FPC_USER:-}"
if [ -z "$UNAME_" ]; then
    for u in "${SUDO_USER:-}" "$ConsoleUser" "$(/usr/bin/id -un)"; do
        case "$u" in ""|root|loginwindow|_mbsetupuser) continue ;; esac
        if /usr/bin/id -u "$u" >/dev/null 2>&1; then UNAME_="$u"; break; fi
    done
fi
[ -n "$UNAME_" ] || { echo "错误：无法识别目标桌面用户" >&2; exit 1; }
UID_="${FPC_UID:-$(/usr/bin/id -u "$UNAME_")}"
HOME_="${FPC_USER_HOME:-$(/usr/bin/dscl . -read "/Users/$UNAME_" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2; exit}')}"
[ -n "$HOME_" ] || HOME_="$HOME"

for a in "$@"; do
    case "$a" in
        -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
        *) echo "未知参数：${a}" >&2; exit 2 ;;
    esac
done

echo "== 1. 编译 =="
if ! /bin/rm -rf "$APP" 2>/dev/null; then
    chown -R "$(id -u):$(id -g)" "$APP" 2>/dev/null || true
    /bin/rm -rf "$APP" 2>/dev/null || true
fi
/bin/mkdir -p "$APP/Contents/MacOS"
/bin/cp "$PLIST" "$APP/Contents/Info.plist"
mkdir -p "$HERE/build"
CC_LOG="$HERE/build/.compile.log"
if ! clang -fobjc-arc -O2 -mmacosx-version-min=12.0 -arch "$(uname -m)" \
        -framework Cocoa -framework Security -framework OpenDirectory \
        -framework ApplicationServices -framework IOKit \
        -o "$BIN" "$HERE/src/FpcUnlock.m" 2>"$CC_LOG"; then
    echo "编译失败：" >&2
    grep -v "^ *[0-9]* |" "$CC_LOG" | grep -v deprecated | head -20 >&2
    exit 1
fi
grep -v deprecated "$CC_LOG" | head -5 || true
codesign --force --deep --sign - "$APP"
NEW_HASH=$(codesign -dvvv "$APP" 2>&1 | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')
echo "   cdhash=$NEW_HASH"

echo "== 2. 提权安装 =="
LOG="$HOME_/Library/Logs/FpcUnlock.log"
BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)

INSTALL_OUT=""
INSTALL_RC=1
USED_GUI=0
if [ "$(/usr/bin/id -u)" -eq 0 ]; then
    set +e
    INSTALL_OUT=$(/bin/sh "$HERE/build-unlock.sh" --root "$UID_" "$UNAME_" "$HOME_" 2>&1)
    INSTALL_RC=$?
    set -e
elif [ -t 0 ] && [ -t 1 ] && command -v sudo >/dev/null 2>&1; then
    echo "   优先尝试 sudo 提权（支持直接按指纹）…"
    if sudo -v; then
        set +e
        INSTALL_OUT=$(sudo -n /bin/sh "$HERE/build-unlock.sh" --root "$UID_" "$UNAME_" "$HOME_" 2>&1)
        INSTALL_RC=$?
        set -e
        if [ "$INSTALL_RC" -ne 0 ]; then
            case "$INSTALL_OUT" in
                *"Operation not permitted"*|*"not permitted"*)
                    echo "   终端受 App Management 拦截，改用图形授权框…"
                    USED_GUI=1
                    ;;
            esac
        fi
    else
        echo "   sudo 认证未完成，中止。" >&2
        exit 1
    fi
else
    USED_GUI=1
fi

if [ "$USED_GUI" = "1" ]; then
    case "$HERE$HOME_$UNAME_" in
        *" "*|*"'"*) echo "路径或用户名含空格/引号，无法使用图形提权，请在终端运行：sudo ./build-unlock.sh" >&2; exit 1 ;;
    esac
    set +e
    INSTALL_OUT=$(osascript -e "do shell script \"/bin/sh '$HERE/build-unlock.sh' --root $UID_ '$UNAME_' '$HOME_'\" with administrator privileges" 2>&1)
    INSTALL_RC=$?
    set -e
    INSTALL_OUT=$(printf '%s' "$INSTALL_OUT" | tr '\r' '\n')
fi

if [ "$INSTALL_RC" -ne 0 ]; then
    echo "安装失败：" >&2
    printf '%s\n' "$INSTALL_OUT" | sed 's/^/   /' >&2
    exit 1
fi
printf '%s\n' "$INSTALL_OUT" | sed 's/^/   /'
if ! printf '%s\n' "$INSTALL_OUT" | grep -q "^cdhash $NEW_HASH$"; then
    echo "错误：装上去的 cdhash 与刚编译出来的不一致" >&2
    exit 1
fi

echo "== 3. 辅助功能授权 =="
sleep 2

FRESH=$(tail -n +"$((BEFORE + 1))" "$LOG" 2>/dev/null || true)
case "$FRESH" in
    *"尚未授予辅助功能权限"*)
        echo "   检测到未授权，正在打开系统设置…"
        "$TARGET/Contents/MacOS/FpcUnlock" --request-ax >/dev/null 2>&1 || true
        open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
        echo "   请在「隐私与安全性 › 辅助功能」里重新勾选 FpcUnlock。"
        echo "   勾上后无需重启程序，2 秒内会自动生效。"
        ;;
    *"已启用"*|*"辅助功能权限已就绪"*)
        echo "   已授权，解锁引擎在跑（后台静默驻留菜单栏）"
        ;;
    *)
        echo "   请查看菜单栏指纹图标，或运行 open /Applications/FpcUnlock.app；"
        echo "   若提示“尚未授予辅助功能权限”，请前往系统设置辅助功能勾选。"
        ;;
esac

echo "== 完成 =="
echo "  修改登录密码：sudo fpctid passwd   （或打开 FpcUnlock.app 兜底保存）"
echo "  日志：$LOG"
