#!/bin/zsh
set -euo pipefail
exec /usr/local/share/xiaomipro15/scripts/run_ryzenadj_profile.sh custom --power-saving --tctl-temp=55 --stapm-limit=12000 --fast-limit=12000 --slow-limit=10000 --vrm-current=30000 --vrmmax-current=50000
