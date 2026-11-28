#!/usr/bin/env bash
# Make Xbox (Series / One, Bluetooth LE) controllers stay connected on Linux.
#   sudo ./apply.sh [--dry-run] [--keep-wifi]
#
# 1. BlueZ LE connection parameters in /etc/bluetooth/main.conf [LE]:
#    short connection interval + 2 s supervision timeout (Linux default ~420 ms
#    drops the link on a short radio hiccup, then takes ~1 s to reconnect).
# 2. xbox-bt-modeswitch.service: while a game controller is connected ("play
#    mode") Bluetooth USB autosuspend off and the Wi-Fi radio off (combo
#    Wi-Fi/Bluetooth chips share the radio; idle Wi-Fi scans steal airtime);
#    with no controller connected ("connect mode") both back to normal, so
#    pairing and reconnecting work. Wi-Fi is never touched with --keep-wifi or
#    while it's in use.
# Undo everything with: sudo ./revert.sh
set -euo pipefail
DRY=no; KEEP_WIFI=no
for a in "$@"; do case $a in --dry-run) DRY=yes ;; --keep-wifi) KEEP_WIFI=yes ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
[[ $DRY == yes || $EUID -eq 0 ]] || { echo "run with sudo (or --dry-run)" >&2; exit 1; }
run() { if [[ $DRY == yes ]]; then echo "[dry-run] $*"; else "$@"; fi; }
CONF=/etc/bluetooth/main.conf
STATE=/var/lib/xbox-controller-bluetooth; MODPROBE=/etc/modprobe.d/btusb-no-autosuspend.conf

echo "== BlueZ LE connection parameters ($CONF)"
if [[ ! -e $CONF.pre-xbox-bt ]]; then
  # Already tuned but the backup is gone (e.g. after revert + manual copies)? On
  # Arch, take the pristine file from the cached bluez package instead.
  pkg=""
  if grep -q '^ConnectionSupervisionTimeout=200' "$CONF" && command -v pacman >/dev/null && command -v bsdtar >/dev/null; then
    pkg=$(ls /var/cache/pacman/pkg/bluez-"$(pacman -Q bluez | awk '{print $2}')"-*.pkg.tar.zst 2>/dev/null | head -1)
  fi
  if [[ -n $pkg ]]; then
    run sh -c "bsdtar -xOf '$pkg' etc/bluetooth/main.conf > '$CONF.pre-xbox-bt'"; echo "   backup taken from $pkg"
  else
    run cp -p "$CONF" "$CONF.pre-xbox-bt"
  fi
fi
if [[ $DRY == yes ]]; then
  echo "[dry-run] set in [LE]: MinConnectionInterval=7 MaxConnectionInterval=9 ConnectionLatency=0 ConnectionSupervisionTimeout=200"
else
  python3 -I - "$CONF" <<'PY'
import re, sys
p = sys.argv[1]; lines = open(p).read().splitlines()
want = {"MinConnectionInterval": "7", "MaxConnectionInterval": "9",
        "ConnectionLatency": "0", "ConnectionSupervisionTimeout": "200"}
start = next((i for i, l in enumerate(lines) if l.strip() == "[LE]"), None)
if start is None:
    lines += ["", "[LE]"]; start = len(lines) - 1
end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("[")), len(lines))
for k, v in want.items():
    idx = [i for i in range(start + 1, end) if re.match(rf"\s*{k}\s*=", lines[i])]
    if idx:
        lines[idx[0]] = f"{k}={v}"
    else:
        lines.insert(start + 1, f"{k}={v}"); end += 1
open(p, "w").write("\n".join(lines) + "\n")
PY
  echo "   set (backup: $CONF.pre-xbox-bt)"
fi

echo "== Play/connect mode switch (xbox-bt-modeswitch.service)"
# Wi-Fi radio off + autosuspend off only WHILE a controller is connected; both
# back to normal when none is, so pairing and reconnecting keep working.
# (Kept permanently off, they eventually broke new connections on a Realtek combo chip.)
run rm -f /etc/modprobe.d/btusb-no-autosuspend.conf        # older static setting
if [[ -e $STATE/wifi-was-on ]]; then run nmcli radio wifi on; run rm -f "$STATE/wifi-was-on"; fi   # older static setting
HERE=$(cd "$(dirname "$0")" && pwd)
run install -D -m 755 "$HERE/xbox-bt-modeswitch" /usr/local/lib/xbox-controller-bluetooth/xbox-bt-modeswitch
run install -m 644 "$HERE/xbox-bt-modeswitch.service" /etc/systemd/system/xbox-bt-modeswitch.service
if [[ $DRY == yes ]]; then echo "[dry-run] write /etc/xbox-bt-modeswitch.env (KEEP_WIFI=$KEEP_WIFI)"
else printf 'KEEP_WIFI=%s\n' "$KEEP_WIFI" > /etc/xbox-bt-modeswitch.env; fi
run systemctl daemon-reload
echo "== Restart Bluetooth (the controller reconnects within a few seconds)"
run systemctl restart bluetooth
run systemctl enable --now xbox-bt-modeswitch.service
run systemctl restart xbox-bt-modeswitch.service
echo "Done. Watch it: journalctl -u xbox-bt-modeswitch -f    Undo: sudo $(dirname "$0")/revert.sh"
