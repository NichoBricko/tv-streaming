#!/usr/bin/env bash
# Undo apply.sh:  sudo ./revert.sh [--dry-run]
set -euo pipefail
DRY=no; [[ ${1:-} == --dry-run ]] && DRY=yes
[[ $DRY == yes || $EUID -eq 0 ]] || { echo "run with sudo (or --dry-run)" >&2; exit 1; }
run() { if [[ $DRY == yes ]]; then echo "[dry-run] $*"; else "$@"; fi; }
CONF=/etc/bluetooth/main.conf; STATE=/var/lib/xbox-controller-bluetooth
# stopping the mode switch returns to connect mode (Wi-Fi radio + autosuspend back on)
run systemctl disable --now xbox-bt-modeswitch.service 2>/dev/null || true
run rm -f /etc/systemd/system/xbox-bt-modeswitch.service /etc/xbox-bt-modeswitch.env
run rm -rf /usr/local/lib/xbox-controller-bluetooth
run systemctl daemon-reload
if [[ -e $CONF.pre-xbox-bt ]]; then run mv "$CONF.pre-xbox-bt" "$CONF"; echo "restored $CONF"
else echo "no $CONF.pre-xbox-bt backup - $CONF left as it is"; fi
run rm -f /etc/modprobe.d/btusb-no-autosuspend.conf                       # older versions
if [[ -e $STATE/wifi-was-on ]]; then run nmcli radio wifi on; run rm -f "$STATE/wifi-was-on"; echo "Wi-Fi radio back on"; fi
# BlueZ hands [LE] values to the kernel, and a service restart doesn't reset
# them - reload the driver so the defaults really return (controller reconnects).
run modprobe -r btusb; run modprobe btusb
run systemctl restart bluetooth
echo "Reverted."
