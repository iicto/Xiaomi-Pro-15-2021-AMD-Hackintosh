#!/bin/zsh
set -euo pipefail
exec /usr/local/share/xiaomipro15/scripts/run_ryzenadj_profile.sh custom --max-performance --tctl-temp=85 --stapm-limit=25000 --fast-limit=30000 --slow-limit=25000 --vrm-current=45000 --vrmmax-current=75000
