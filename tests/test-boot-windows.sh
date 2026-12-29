#!/usr/bin/env bash
# Tests for "Steam on Windows" (lib/sunshine-boot-windows, bin/sunshine-boot-windows
# and the tile in apps.json). Everything that touches the PC is a fake command in a
# temporary folder: nothing is restarted, mounted or written to the firmware.
#
#   tests/test-boot-windows.sh
set -u
REPO=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
GUID=11111111-2222-3333-4444-555555555555

fake() { cat > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
reset() {
  rm -rf "${T:?}"/*; mkdir -p "$T/bin" "$T/esp" "$T/run" "$T/parts" "$T/home"
  touch "$T/parts/$GUID"; : > "$T/calls"; : > "$T/next"
  printf 'BootOrder: 0002,0000\nBoot0000* Windows Boot Manager\tHD(1,GPT,%s,0x800,0x64000)/\\EFI\\bootmgfw.efi5749\nBoot0002* Limine\tHD(1,GPT,99999999-2222-3333-4444-555555555555,0x1000,0x800000)/x\n' "$GUID" > "$T/efi"
  fake efibootmgr <<'E'
#!/bin/bash
echo "efibootmgr $*" >> "$T/calls"
case " $* " in
  *" -N "*) : > "$T/next" ;;
  *" -n "*) [[ -e $T/efi-readonly ]] || echo "BootNext: ${*: -1}" > "$T/next" ;;
esac
cat "$T/next" "$T/efi"
E
  fake mount <<'E'
#!/bin/bash
echo "mount $*" >> "$T/calls"; [[ ! -e $T/mount-fails ]] || exit 32
rmdir "${*: -1}" && ln -s "$T/esp" "${*: -1}"
E
  fake umount <<'E'
#!/bin/bash
echo "umount $*" >> "$T/calls"; rm "${*: -1}" && mkdir "${*: -1}"
E
  fake systemctl <<'E'
#!/bin/bash
echo "systemctl $*" >> "$T/calls"
[[ $* != reboot || ! -e $T/reboot-fails ]] || exit 1
[[ $* != "start sunshine-boot-windows.service" || ! -e $T/start-fails ]]
E
  fake loginctl <<'E'
#!/bin/bash
echo "loginctl $*" >> "$T/calls"
case $1 in show-user) echo 7 ;; show-session) echo yes ;; esac
E
  fake busctl <<'E'
#!/bin/bash
echo "busctl $*" >> "$T/calls"; [[ ! -e $T/kwin-timeout ]] || { echo "Call failed: Connection timed out" >&2; exit 1; }
if [[ -s $T/kwin-busy ]]; then sed -i 1d "$T/kwin-busy"; echo "Call failed: Operation already in progress" >&2; exit 1; fi
cat "$T/kwin" 2>/dev/null || echo "b true"
E
  fake xprop <<'E'
#!/bin/bash
if [[ $1 == -root ]]; then echo "_NET_CLIENT_LIST(WINDOW): window id # $(cat "$T/x11" 2>/dev/null | cut -d' ' -f1 | paste -sd,)"
else grep "^$2 " "$T/x11" | sed 's/^[^ ]* /WM_CLASS(STRING) = /'; fi
E
  for c in logger notify-send sync; do fake $c <<< $'#!/bin/bash\ntrue'; done
  fake sleep <<< $'#!/bin/bash\ntrue'
  fake steam <<< $'#!/bin/bash\necho "steam $*" >> "$T/calls"'
  fake pgrep <<'E'
#!/bin/bash
[[ -e $T/game && $* == *SteamLaunch* ]]
E
}
sys() { env -i T="$T" PATH="$T/bin:/usr/bin" SOD_ENV=/dev/null SOD_RUN="$T/run" SOD_PARTS="$T/parts" "$REPO/lib/sunshine-boot-windows" "$@" > "$T/out" 2>&1; }
usr() { env -i T="$T" PATH="$T/bin:/usr/bin" HOME="$T/home" DISPLAY=:9 XDG_RUNTIME_DIR="$T/run" SOD_CONFIG=/dev/null SOD_ENV=/dev/null CLOSE_APPS_SECONDS="${LIMIT:-2}" \
        SOD_RUN="$T/run" SOD_PARTS="$T/parts" SOD_BOOT_LIB="$REPO/lib/sunshine-boot-windows" "$REPO/bin/sunshine-boot-windows" "$@" > "$T/out" 2>&1; }
ok()  { if "${@:2}"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1"; sed 's/^/    /' "$T/out" "$T/calls"; fi; }
not() { ! "$@"; }
called() { grep -qxF -- "$1" "$T/calls"; }
note() { [[ -e $T/esp/EFI/sunshine-on-demand/tv-start ]]; }

# ---- root helper
reset; ok "check: one Windows entry" sys check
ok "check changes nothing" not grep -qE 'mount|reboot| -n ' "$T/calls"
reset; sed -i '/Windows/d' "$T/efi"; ok "check: refuses without a Windows entry" not sys check
reset; sed -i 's/^Boot0002\* Limine/Boot0002* Windows Boot Manager/' "$T/efi"; ok "check: refuses two Windows entries" not sys check
reset; rm "$T/parts/$GUID"; ok "check: refuses when the Windows disk is missing" not sys check

reset; ok "restart succeeds" sys restart
ok "restart: Windows is next" grep -qx 'BootNext: 0000' "$T/next"
ok "restart: note is a timestamp" grep -qxE '[0-9]{10}' "$T/esp/EFI/sunshine-on-demand/tv-start"
ok "restart: mounts Windows' own boot partition" grep -q "^mount .*$T/parts/$GUID" "$T/calls"
ok "restart: unmounts" grep -q '^umount' "$T/calls"
ok "restart: reboots" called "systemctl reboot"
reset; touch "$T/efi-readonly"; ok "BootNext not stored: fails" not sys restart
ok "BootNext not stored: no reboot" not called "systemctl reboot"
ok "BootNext not stored: note removed" not note
reset; touch "$T/mount-fails"; ok "mount fails: fails" not sys restart
ok "mount fails: no reboot, no BootNext" not grep -qE 'reboot| -n ' "$T/calls"
reset; touch "$T/reboot-fails"; ok "reboot refused: fails" not sys restart
ok "reboot refused: BootNext cleared" not grep -q BootNext "$T/next"
ok "reboot refused: note removed" not note

# ---- identity for the Windows Sunshine
reset; mkdir -p "$T/sun/credentials"; echo CERT > "$T/sun/credentials/cacert.pem"; echo KEY > "$T/sun/credentials/cakey.pem"
echo '{"username":"u","salt":"s","password":"p","root":{"uniqueid":"ID","named_devices":[{"name":"TV"}]}}' > "$T/sun/sunshine_state.json"
ok "identity copies" sys identity "$T/sun"
ID=$T/esp/EFI/sunshine-on-demand/identity
ok "identity: key and certificate" cmp -s "$T/sun/credentials/cakey.pem" "$ID/cakey.pem"
ok "identity: id and pairing" grep -q '"uniqueid": "ID"' "$ID/sunshine_state.json"
ok "identity: web login left out" not grep -qE 'password|salt|username' "$ID/sunshine_state.json"
reset; mkdir "$T/sun"; ok "identity: refuses an incomplete source" not sys identity "$T/sun"

# ---- the tile
reset; ok "tile check passes" usr check
reset; touch "$T/game"; ok "tile check: refused while a game runs" not usr check
reset; sed -i '/Windows/d' "$T/efi"; ok "tile check: refused without Windows" not usr check

START="systemctl start sunshine-boot-windows.service"
reset; touch "$T/run/sunshine-tv-session"; usr run
ok "TV session: restarts" called "$START"
ok "TV session: closes nothing" not grep -q '^busctl' "$T/calls"
reset; usr run; ok "desktop: restarts" called "$START"
ok "desktop: locked before apps are closed" [ "$(grep -nE 'lock-session' "$T/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n '^busctl' "$T/calls" | head -1 | cut -d: -f1)" ]
reset; echo "b false" > "$T/kwin"; ok "app cancelled: fails" not usr run
ok "app cancelled: no restart" not called "$START"
reset; touch "$T/kwin-timeout"; ok "app won't close: fails" not usr run
ok "app won't close: no restart" not called "$START"
ok "app won't close: Steam left alone" not grep -q '^steam' "$T/calls"
reset; echo '0x1 "gimp", "Gimp"' > "$T/x11"; ok "X11 app open: fails" not usr run
ok "X11 app open: no restart" not called "$START"
ok "X11 app open: named" grep -qi gimp "$T/out"
reset; echo '0x1 "steamwebhelper", "steam"' > "$T/x11"; usr run; ok "Steam's own window doesn't block" called "$START"
reset; rm "$T/bin/xprop"; printf '#!/bin/bash\nexit 127\n' > "$T/bin/xprop"; chmod +x "$T/bin/xprop"
ok "can't list X11 apps: fails" not usr run; ok "can't list X11 apps: no restart" not called "$START"
reset; touch "$T/game"; ok "game started meanwhile: fails" not usr run; ok "game started meanwhile: no restart" not called "$START"

reset; printf 'x\nx\n' > "$T/kwin-busy"; usr run
ok "KWin still busy with an earlier attempt: waits, then restarts" called "$START"
reset; yes x | head -n 200000 > "$T/kwin-busy"; ok "KWin stays busy: fails" not usr run
ok "KWin stays busy: no restart" not called "$START"
ok "KWin stays busy: says so" grep -q 'earlier attempt' "$T/out"
reset; LIMIT=600 usr run
ok "limit stays below KWin's own 2 minutes" grep -qE -- '--timeout=(10[0-9]|110) ' "$T/calls"

# ---- who is streaming? (sunshine-on-demand, used by desk-return and idle-stop)
reset
fake journalctl <<< $'#!/bin/bash\ncat "$T/journal"'
connected() { env -i T="$T" PATH="$T/bin:/usr/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" SOD_CONFIG=/dev/null "$REPO/bin/sunshine-on-demand" connected > "$T/out" 2>&1; }
printf 'CLIENT DISCONNECTED\nCLIENT CONNECTED\n' > "$T/journal"; ok "connected" connected
printf 'CLIENT CONNECTED\nCLIENT DISCONNECTED\n' > "$T/journal"; ok "disconnected" not connected
printf 'CLIENT CONNECTED\nProcess terminated\n' > "$T/journal"; ok "the app ended the stream: not connected" not connected
: > "$T/journal"; ok "nobody yet: not connected" not connected
idle() { # idle <seconds since the last event> <event>: does idle-stop stop Sunshine?
  : > "$T/calls"; printf '%s.5 host sunshine[1]: Info: %s\n' $(( $(date +%s) - 900 )) "CLIENT CONNECTED" $(( $(date +%s) - $1 )) "$2" > "$T/journal"
  mkdir -p "$T/idle"; cp "$REPO/bin/sunshine-idle-stop" "$T/idle/"
  printf '#!/bin/bash\necho "on-demand $*" >> "$T/calls"\n' > "$T/idle/sunshine-on-demand"
  cp "$T/idle/sunshine-on-demand" "$T/idle/sunshine-display-mode"; cp "$T/idle/sunshine-on-demand" "$T/idle/sunshine-cursor"; chmod +x "$T"/idle/*
  env -i T="$T" PATH="$T/bin:/usr/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" SOD_CONFIG=/dev/null IDLE_LIMIT=600 "$T/idle/sunshine-idle-stop" > "$T/out" 2>&1
  grep -q 'on-demand stop' "$T/calls"
}
fake systemctl <<< $'#!/bin/bash\n[[ $* != *ActiveEnterTimestamp* ]] || echo "2026-01-01 00:00:00"'
ok "idle-stop: stops after a disconnect" idle 700 "CLIENT DISCONNECTED"
ok "idle-stop: stops after the app ended the stream" idle 700 "Process terminated"
ok "idle-stop: not before the limit" not idle 300 "Process terminated"
ok "idle-stop: never while connected" not idle 700 "CLIENT CONNECTED"

# ---- apps.json
reset
tile() {
  ( export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config"; . "$REPO/setup.sh"; set +e
    APP_NAME="Steam Big Picture" APP_OPEN_CMD="steam steam://open/bigpicture" INHIBIT_SLEEP=yes UNLOCK_FOR_STREAM=yes
    DISPLAY_BACKEND=kscreen REMOVE_DESKTOP_APP=yes SUNSHINE_FLATPAK=no WINDOWS_APP_NAME="Steam on Windows" WINDOWS_TILE=$1
    mkdir -p "$SUN_DIR"; configure_apps_json ) > "$T/out" 2>&1
  python3 -I -c 'import json,sys; print("|".join(a["name"] for a in json.load(open(sys.argv[1]))["apps"]))' "$T/home/.config/sunshine/apps.json"
}
ok "tile added" [ "$(tile yes)" = "Steam Big Picture|Steam on Windows" ]
ok "tile not duplicated" [ "$(tile yes)" = "Steam Big Picture|Steam on Windows" ]
ok "tile removed again" [ "$(tile no)" = "Steam Big Picture" ]

echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
