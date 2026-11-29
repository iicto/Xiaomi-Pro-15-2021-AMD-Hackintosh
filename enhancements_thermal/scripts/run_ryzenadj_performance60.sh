#!/bin/zsh
set -euo pipefail
exec /usr/local/share/xiaomipro15/scripts/run_ryzenadj_profile.sh custom --power-saving --tctl-temp=60 --stapm-limit=15000 --fast-limit=18000 --slow-limit=15000 --vrm-current=35000 --vrmmax-current=65000
