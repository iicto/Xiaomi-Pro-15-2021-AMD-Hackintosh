#!/usr/bin/env python3
import subprocess
import re
import os
import sys
import plistlib

DIR = os.path.dirname(os.path.abspath(__file__))
MACSERIAL = os.path.join(DIR, "macserial")
REPO_ROOT = os.path.dirname(DIR)
PLIST = os.path.join(REPO_ROOT, "EFI", "OC", "config.plist")

if not os.path.exists(MACSERIAL):
    print(f"Error: macserial not found at {MACSERIAL}")
    sys.exit(1)

if not os.path.exists(PLIST):
    print(f"Error: config.plist not found at {PLIST}")
    sys.exit(1)

out = subprocess.check_output([MACSERIAL, "-m", "MacBookPro16,3", "-g", "-n", "1"]).decode("utf-8")
parts = [p.strip() for p in out.strip().split("|")]
if len(parts) >= 2:
    serial = parts[0]
    mlb = parts[1]
else:
    print(f"Failed to parse macserial output: {out}")
    sys.exit(1)

uuid = subprocess.check_output(["uuidgen"]).decode("utf-8").strip()

print(f"Generated SMBIOS for MacBookPro16,3:")
print(f"  Serial: {serial}")
print(f"  MLB:    {mlb}")
print(f"  UUID:   {uuid}")

with open(PLIST, "rb") as f:
    pl = plistlib.load(f)

generic = pl.get("PlatformInfo", {}).get("Generic", {})
generic["SystemSerialNumber"] = serial
generic["MLB"] = mlb
generic["SystemUUID"] = uuid
pl["PlatformInfo"]["Generic"] = generic

with open(PLIST, "wb") as f:
    plistlib.dump(pl, f)

print(f"Successfully updated: {PLIST}")
EOF
chmod +x "$REPO_DIR/tools/regen_smbios.py"

ls -la "$REPO_DIR"
