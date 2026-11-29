#!/bin/zsh
set -euo pipefail

# ==============================================================================
# 小米笔记本 Pro 15 2021 锐龙版 (5800H + ALC256) 内建双数字麦克风 AuxKC 部署脚本
# 遵循无 KDK 精确未压缩 AuxKC 重构军规（严禁 kmutil install --update-all / --compress）
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_KEXT="${SCRIPT_DIR}/AMDMicrophoneContinuity.kext"
DST_KEXT="/Library/Extensions/AMDMicrophoneContinuity.kext"
OLD_KEXT="/Library/Extensions/AMDMicrophone.kext"
SYS_BAK_DIR="/Library/Extensions.disabled/AMDMicrophone_Backup_$(date +%Y%m%d_%H%M%S)"

BOOT_KC="/System/Library/KernelCollections/BootKernelExtensions.kc"
SYS_KC="/System/Library/KernelCollections/SystemKernelExtensions.kc"
AUX_KC="/Library/KernelCollections/AuxiliaryKernelExtensions.kc"

FORCE=0
if [[ "${1:-}" == "--force" || "${1:-}" == "-f" ]]; then
  FORCE=1
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "❌ 错误：本操作涉及系统内核扩展集合重构，必须使用 sudo 执行！"
  exit 1
fi

if [[ ! -d "$SRC_KEXT" ]]; then
  echo "❌ 错误：未找到源驱动 $SRC_KEXT"
  exit 1
fi

if [[ ! -f "$BOOT_KC" || ! -f "$SYS_KC" || ! -f "$AUX_KC" ]]; then
  echo "❌ 错误：系统关键内核集合缺失（BootKC / SysKC / AuxKC），跳过麦克风 AuxKC 安装。"
  exit 1
fi

# 幂等性校验：若目标版本 1.0.0 已在 AuxKC 内且文件完好，则默认跳过重构
if [[ "$FORCE" -eq 0 && -d "$DST_KEXT" ]]; then
  already_ok=$(python3 - "$AUX_KC" << 'PYEOF' 2>/dev/null || echo 0
import plistlib, subprocess, sys
raw = subprocess.check_output(
    ["kmutil", "inspect", "--show-prelink-info", "-a", "x86_64", "-V", "release", "--no-authorization", "--boot-path", sys.argv[1]],
    text=True, stderr=subprocess.DEVNULL
)
s = raw[raw.index("<?xml"):raw.index("</plist>") + 8]
data = plistlib.loads(s.encode())
for item in data.get("_PrelinkInfoDictionary", []):
    if item.get("CFBundleIdentifier") == "com.stationk9.AMDMicrophoneContinuity" and item.get("CFBundleVersion") == "1.0.0":
        print(1)
        sys.exit(0)
print(0)
PYEOF
)
  if [[ "$already_ok" == "1" ]]; then
    echo "✅ AMDMicrophoneContinuity (1.0.0) 已存在于现役 AuxKC 中，无需重复重构。"
    exit 0
  fi
fi

EXE_FILE="$SRC_KEXT/Contents/MacOS/AMDMicrophone"
if ! strings "$EXE_FILE" | grep -q 'generic-continuity'; then
  echo "❌ 错误：源驱动校验未包含 generic-continuity，已中止。"
  exit 1
fi

echo "📦 正在备份旧扩展与现役 AuxKC 到 $SYS_BAK_DIR ..."
mkdir -p "$SYS_BAK_DIR"
[[ -d "$OLD_KEXT" ]] && cp -R "$OLD_KEXT" "$SYS_BAK_DIR/"
[[ -d "$DST_KEXT" ]] && cp -R "$DST_KEXT" "$SYS_BAK_DIR/AMDMicrophoneContinuity.prev.kext"
cp -p "$AUX_KC" "$SYS_BAK_DIR/AuxiliaryKernelExtensions.kc.bak"

TMP_DIR="$(mktemp -d /tmp/amdmicrophone_build.XXXXXX)"
TMP_KC="$TMP_DIR/AuxiliaryKernelExtensions.kc"
trap 'rm -rf "$TMP_DIR"' EXIT

typeset -a KEXT_PATHS
typeset -a EXPECTED_BIDS
while IFS=$'\t' read -r kind val; do
  if [[ "$kind" == "PATH" ]]; then
    KEXT_PATHS+=("$val")
  elif [[ "$kind" == "BID" ]]; then
    EXPECTED_BIDS+=("$val")
  fi
done < <(python3 - "$AUX_KC" "$DST_KEXT" "$OLD_KEXT" << 'PYEOF'
import os, plistlib, subprocess, sys

aux_kc, dst_kext, old_kext = sys.argv[1], sys.argv[2], sys.argv[3]
raw = subprocess.check_output(
    ["kmutil", "inspect", "--show-prelink-info", "-a", "x86_64", "-V", "release", "--no-authorization", "--boot-path", aux_kc],
    text=True, stderr=subprocess.DEVNULL,
)
s = raw[raw.index("<?xml"):raw.index("</plist>") + 8]
data = plistlib.loads(s.encode())

paths, bids = [], []
for item in data.get("_PrelinkInfoDictionary", []):
    bid = item.get("CFBundleIdentifier", "")
    bp = item.get("_PrelinkBundlePath", "")
    if not bid or not bp or bp.startswith("/System/Library/Extensions/"):
        continue
    if bp == old_kext or "AMDMicrophone" in bid or not os.path.exists(bp):
        continue
    if bp not in paths:
        paths.append(bp)
    if bid not in bids:
        bids.append(bid)

paths.append(dst_kext)
bids.append("com.stationk9.AMDMicrophoneContinuity")
for p in paths:
    print(f"PATH\t{p}")
for b in bids:
    print(f"BID\t{b}")
PYEOF
)

echo "🚚 部署 AMDMicrophoneContinuity.kext 到 /Library/Extensions/ ..."
rm -rf "$OLD_KEXT" "$DST_KEXT"
cp -R "$SRC_KEXT" "$DST_KEXT"
chown -R root:wheel "$DST_KEXT"
chmod -R 755 "$DST_KEXT"
chmod 644 "$DST_KEXT/Contents/Info.plist"
xattr -cr "$DST_KEXT" 2>/dev/null || true

typeset -a KMUTIL_P_ARGS
for p in "${KEXT_PATHS[@]}"; do
  KMUTIL_P_ARGS+=(-p "$p")
done

echo "🔨 执行无 KDK 精确未压缩 AuxKC 重构..."
kmutil create -V release -a x86_64 -n aux \
  --allow-missing-kdk --no-variant-extension \
  -B "$BOOT_KC" \
  -S "$SYS_KC" \
  -A "$TMP_KC" \
  -x "${KMUTIL_P_ARGS[@]}"

FILE_DESC="$(file "$TMP_KC")"
if [[ "$FILE_DESC" != *"Mach-O 64-bit x86_64"* ]]; then
  echo "❌ 错误：新生成的 AuxKC 不是未压缩 Mach-O 64-bit x86_64 格式 ($FILE_DESC)，已中止替换！"
  exit 2
fi

python3 - "$TMP_KC" "$AUX_KC" "${EXPECTED_BIDS[@]}" << 'PYEOF'
import plistlib, subprocess, sys

tmp_kc, orig_kc, expected_bids = sys.argv[1], sys.argv[2], sys.argv[3:]
def load_prelink(kc_path):
    raw = subprocess.check_output(
        ["kmutil", "inspect", "--show-prelink-info", "-a", "x86_64", "-V", "release", "--no-authorization", "--boot-path", kc_path],
        text=True, stderr=subprocess.DEVNULL,
    )
    s = raw[raw.index("<?xml"):raw.index("</plist>") + 8]
    return plistlib.loads(s.encode())

new_info, orig_info = load_prelink(tmp_kc), load_prelink(orig_kc)
if new_info.get("_BootKCID") != orig_info.get("_BootKCID"):
    print("❌ 错误：新 AuxKC 的 _BootKCID 与现役 BootKC 不匹配！", file=sys.stderr)
    sys.exit(2)

found = {item.get("CFBundleIdentifier"): item.get("CFBundleVersion") for item in new_info.get("_PrelinkInfoDictionary", []) if item.get("CFBundleIdentifier")}
missing = [b for b in expected_bids if b not in found]
if missing:
    print(f"❌ 错误：新 AuxKC 遗漏第三方驱动: {missing}", file=sys.stderr)
    sys.exit(2)
print(f"✅ AuxKC 完整性校验通过：收录 {len(found)} 个镜像项，AMDMicrophoneContinuity={found.get('com.stationk9.AMDMicrophoneContinuity')}")
PYEOF

chown root:wheel "$TMP_KC"
chmod 744 "$TMP_KC"
mv -f "$TMP_KC" "$AUX_KC"
echo "🎉 内建数字麦克风与 AuxKC 部署完成（下次重启生效）。"
