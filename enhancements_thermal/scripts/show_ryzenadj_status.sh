#!/bin/zsh
set -euo pipefail

STATE_DIR="/usr/local/var/ryzenadj"
STATE_FILE="$STATE_DIR/active-profile"
STATE_ARGS_FILE="$STATE_DIR/active-args"
MODE_FILE="$STATE_DIR/governor-mode"
TELEMETRY_FILE="$STATE_DIR/live-telemetry"
AUTOSCALE_LOG="/var/log/ryzenadj_autoscale.log"
APP_LOG="${HOME}/Library/Logs/ryzenadj-macos-app.log"
PY_MOD_DIR="/usr/local/share/xiaomipro15/python"

# 触发按需瞬时遥测刷写（平时后台 0 轮询写盘）
if [[ "$(id -u)" -eq 0 ]]; then
  /usr/bin/pkill -USR1 -x ryzenadj-autoscale >/dev/null 2>&1 || true
else
  sudo -n /usr/bin/pkill -USR1 -x ryzenadj-autoscale >/dev/null 2>&1 || true
fi
sleep 0.08

profile="unknown"
args="unknown"
gov_mode="unknown"
telemetry="unknown"
source_log="none"
last_line="no log"

[[ -f "$STATE_FILE" ]] && profile="$(<"$STATE_FILE")"
[[ -f "$STATE_ARGS_FILE" ]] && args="$(<"$STATE_ARGS_FILE")"
[[ -f "$MODE_FILE" ]] && gov_mode="$(<"$MODE_FILE")"
[[ -f "$TELEMETRY_FILE" ]] && telemetry="$(<"$TELEMETRY_FILE")"

if [[ -f "$AUTOSCALE_LOG" ]]; then
  source_log="$AUTOSCALE_LOG"
  last_line="$(tail -n 1 "$AUTOSCALE_LOG" 2>/dev/null || echo 'no log')"
elif [[ -f "$APP_LOG" ]]; then
  source_log="$APP_LOG"
  last_line="$(tail -n 1 "$APP_LOG" 2>/dev/null || echo 'no log')"
fi

hw_status="SMU 实时硬件读取未启用（需 DirectHW.kext 就绪并配置权限）"
SMU_READER="/usr/local/bin/xiaomipro15-smu-read"
PY_BIN=""
for p in /usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3; do
  if [[ -x "$p" ]] && "$p" -V >/dev/null 2>&1; then
    PY_BIN="$p"
    break
  fi
done

if [[ -n "$PY_BIN" && -x "$SMU_READER" ]]; then
  zm_json=""
  if [[ "$(id -u)" -eq 0 ]]; then
    zm_json="$("$SMU_READER" 2>/dev/null || true)"
  else
    zm_json="$(sudo -n "$SMU_READER" 2>/dev/null || true)"
  fi
  if [[ -n "$zm_json" ]]; then
    hw_status="$(printf '%s' "$zm_json" | "$PY_BIN" -c '
import json, sys
try:
    raw = sys.stdin.read().strip()
    start = raw.find("{")
    if start < 0:
        raise ValueError("no json")
    data = json.loads(raw[start:])
    m = {item["name"]: float(item["value"]) for item in data.get("fields", [])}
    tctl_v = m.get("THM VALUE CORE", 0.0)
    tctl_l = m.get("THM LIMIT CORE", 0.0)
    sock_p = m.get("SOCKET POWER", 0.0)
    stapm_l = m.get("STAPM LIMIT", 0.0)
    fast_l = m.get("PPT LIMIT FAST", 0.0)
    slow_l = m.get("PPT LIMIT SLOW", 0.0)
    edc_v = m.get("EDC VALUE VDD", 0.0)
    edc_l = m.get("EDC LIMIT VDD", 0.0)
    stt_v = m.get("STT VALUE APU", 0.0)
    stt_l = m.get("STT LIMIT APU", 0.0)
    gfx_c = m.get("GFX CLK (MHz)", 0.0)
    mem_c = m.get("MEM CLK (MHz)", 0.0)
    busy = m.get("CCLK BUSY VALUE", 0.0)
    print(
        f"CPU 温度: {tctl_v:.1f}°C / 硬件上限 {tctl_l:.0f}°C  (负载 {busy:.0f}%)\n"
        f"CPU 功耗: {sock_p:.1f}W  (STAPM {stapm_l:.0f}W | Fast {fast_l:.0f}W | Slow {slow_l:.0f}W)\n"
        f"电流/表面温: EDC {edc_v:.1f}/{edc_l:.0f}A | 表面温 STT {stt_v:.1f}/{stt_l:.0f}°C\n"
        f"核显/内存: iGPU {gfx_c:.0f} MHz | 内存 {mem_c:.0f} MHz"
    )
except Exception:
    print("SMU 实时硬件数据解析失败")
')"
  fi
fi

# 降级方案：使用 ryzenadj-autoscale --test-probe
if [[ "$hw_status" == SMU* && -x /usr/local/bin/ryzenadj-autoscale ]]; then
  probe_line=""
  if [[ "$(id -u)" -eq 0 ]]; then
    probe_line="$(/usr/local/bin/ryzenadj-autoscale --test-probe 2>/dev/null | tail -n 1 || true)"
  else
    probe_line="$(sudo -n /usr/local/bin/ryzenadj-autoscale --test-probe 2>/dev/null | tail -n 1 || true)"
  fi
  if [[ "$probe_line" == tctl=* ]]; then
    hw_status="$probe_line"
  fi
fi

printf '温控托管模式: %s\n当前 RyzenAdj 档位: %s\n实时负载遥测: %s\n当前参数: %s\n\n--- ZenMaster SMU 硬件实测 ---\n%s\n\n最近日志: %s\n日志文件: %s\n' \
  "$gov_mode" "$profile" "$telemetry" "$args" "$hw_status" "$last_line" "$source_log"
