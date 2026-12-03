#!/bin/zsh
set -euo pipefail

BIN="/usr/local/bin/ryzenadj-macos"
STATE_DIR="/usr/local/var/ryzenadj"
STATE_FILE="$STATE_DIR/active-profile"
STATE_ARGS_FILE="$STATE_DIR/active-args"
MODE_FILE="$STATE_DIR/governor-mode"
LOG_DIR="${HOME}/Library/Logs"
LOG_FILE="$LOG_DIR/ryzenadj-macos-app.log"

mode="${1:-power-saving}"
mkdir -p "$LOG_DIR"

if [[ ! -d "$STATE_DIR" ]]; then
  osascript -e 'display alert "未完成初始化安装" message "请先运行迁移包根目录下的 sudo ./install.sh。" as critical' >/dev/null 2>&1 || true
  exit 1
fi

run_priv() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
    return $?
  fi
  if sudo -n "$@" 2>/dev/null; then
    return 0
  fi
  if [[ -t 0 ]]; then
    sudo "$@"
    return $?
  fi
  local cmd_q=""
  for arg in "$@"; do
    cmd_q+="$(printf '%q ' "$arg")"
  done
  osascript -e "do shell script \"${cmd_q//\"/\\\"}\" with administrator privileges"
}

if [[ "$mode" == "auto" ]]; then
  printf 'auto\n' > "$MODE_FILE"
  printf 'autoscale\n' > "$STATE_FILE"
  run_priv /usr/bin/pkill -HUP -x ryzenadj-autoscale >/dev/null 2>&1 || true
  exit 0
fi

if [[ ! -x "$BIN" ]]; then
  osascript -e 'display alert "未找到 ryzenadj-macos" message "请确认 /usr/local/bin/ryzenadj-macos 存在。" as critical' >/dev/null 2>&1 || true
  exit 1
fi

case "$mode" in
  power-saving)
    args=(--power-saving --tctl-temp=60)
    ;;
  max-performance)
    args=(--max-performance --tctl-temp=90)
    ;;
  custom)
    shift || true
    args=("$@")
    ;;
  *)
    osascript -e 'display alert "未知 RyzenAdj 模式" message "支持: power-saving / max-performance / custom" as critical' >/dev/null 2>&1 || true
    exit 1
    ;;
esac

{
  echo "[$(date '+%F %T')] mode=$mode args=${args[*]}"
  run_priv "$BIN" "${args[@]}"
} >>"$LOG_FILE" 2>&1

printf 'manual\n' > "$MODE_FILE"
printf '%s\n' "$mode" > "$STATE_FILE"
printf '%s\n' "${args[*]}" > "$STATE_ARGS_FILE"
