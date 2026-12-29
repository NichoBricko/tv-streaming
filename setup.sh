#!/usr/bin/env bash
# sunshine-on-demand installer
#
#   ./setup.sh configure [--client-ip IP] [--force]   detect this PC, write config.env
#   ./setup.sh install   [--user|--system] [--dry-run] apply config.env
#   ./setup.sh setcap    [--dry-run]                  (re)grant Sunshine KMS capture caps
#   ./setup.sh extra <lg-webos-devmode|rdr2-epic-heroic> [--dry-run]
#   ./setup.sh windows-identity                       dual boot: let Windows' Sunshine appear as this same PC
#   ./setup.sh status                                 show what's installed / running
#   ./setup.sh report [BOOT]                          collect all logs of a boot (0 = current, -1 = previous)
#   ./setup.sh uninstall [--dry-run]                  remove everything this installed
#
# User-level parts need no root. System-level parts call sudo (run them in a real
# terminal so sudo can ask for your password).

set -euo pipefail
REPO=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
CONFIG_SRC=${SOD_SETUP_CONFIG:-$REPO/config.env}   # override to keep several configs
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/sunshine-on-demand"
SUN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/sunshine"
BIN_DIR="$HOME/.local/bin"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
SYS_LIB=/usr/local/lib/sunshine-on-demand
SYS_ENV=/etc/sunshine-on-demand.env
SYS_STATE=/var/lib/sunshine-on-demand      # learned client MACs (TV-session presence check)
PRIVATE_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
SUNSHINE_TCP="47984,47989,48010"
SUNSHINE_UDP="47998:48000"
DRY=no

c_bold=$'\e[1m'; c_dim=$'\e[2m'; c_red=$'\e[31m'; c_yel=$'\e[33m'; c_grn=$'\e[32m'; c_off=$'\e[0m'
say()  { echo "${c_bold}==${c_off} $*"; }
info() { echo "   $*"; }
warn() { echo "   ${c_yel}! $*${c_off}"; }
die()  { echo "${c_red}error:${c_off} $*" >&2; exit 1; }
run()  { if [[ $DRY == yes ]]; then echo "   ${c_dim}[dry-run]${c_off} $*"; else "$@"; fi; }
sudo_run() { run sudo "$@"; }
has()  { command -v "$1" >/dev/null 2>&1; }

load_config() {
  [[ -r $CONFIG_SRC ]] || die "no config.env - run: ./setup.sh configure --client-ip <IP>"
  # shellcheck source=/dev/null
  . "$CONFIG_SRC"
  # CLIENT_IP: one or more addresses of the client (e.g. the TV's cable and Wi-Fi IP)
  FIREWALL_SCOPE=${FIREWALL_SCOPE:-lan}
  [[ $FIREWALL_SCOPE == lan || $FIREWALL_SCOPE == client ]] || die "FIREWALL_SCOPE must be lan or client"
  local cip=${CLIENT_IP:-}; read -r -a CLIENT_IPS <<< "${cip//,/ }"
  if [[ $FIREWALL_SCOPE == client ]] && (( ${#CLIENT_IPS[@]} == 0 )); then
    die "FIREWALL_SCOPE=client needs CLIENT_IP (your TV/streaming box's IP) in config.env"
  fi
  local ip
  for ip in "${CLIENT_IPS[@]}"; do
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "CLIENT_IP: '$ip' is not an IPv4 address"
  done
  CLIENT_IP="${CLIENT_IPS[*]:-}"
  if [[ $WAKE_ON_LAN == yes && ! ${WOL_MAC:-} =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
    die "WAKE_ON_LAN=yes needs a valid WOL_MAC (aa:bb:cc:dd:ee:ff) in config.env"
  fi
  SUNSHINE_FLATPAK=${SUNSHINE_FLATPAK:-no}
  WINDOWS_TILE=${WINDOWS_TILE:-no}; WINDOWS_APP_NAME=${WINDOWS_APP_NAME:-Steam on Windows}
  WINDOWS_BOOT_LABEL=${WINDOWS_BOOT_LABEL:-Windows Boot Manager}
  TV_SESSION=${TV_SESSION:-no}; TV_AUTOLOGIN=${TV_AUTOLOGIN:-auto}
  TV_WAKE_TYPES=${TV_WAKE_TYPES:-LAN Remote,PCI PME#}; TV_CLIENT_CHECK_SECONDS=${TV_CLIENT_CHECK_SECONDS:-60}
}

# ------------------------------------------------------------------ detection
sunshine_conf_get() {  # value of a key in the existing sunshine.conf
  [[ -r $SUN_DIR/sunshine.conf ]] || return 0
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p" "$SUN_DIR/sunshine.conf" | tail -1
}

detect() {
  local d
  # Sunshine service
  D_SUNSHINE_UNIT=""
  for u in app-dev.lizardbyte.app.Sunshine.service sunshine.service; do
    if systemctl --user cat "$u" >/dev/null 2>&1; then D_SUNSHINE_UNIT=$u; break; fi
  done
  D_SUNSHINE_FLATPAK=no
  has flatpak && flatpak info dev.lizardbyte.app.Sunshine >/dev/null 2>&1 && D_SUNSHINE_FLATPAK=yes

  # Firewall
  D_FIREWALL=none
  if systemctl is-active --quiet ufw 2>/dev/null && has ufw; then D_FIREWALL=ufw
  elif systemctl is-active --quiet firewalld 2>/dev/null; then D_FIREWALL=firewalld; fi

  # Display backend + output + current mode
  d=${XDG_CURRENT_DESKTOP:-}${DESKTOP_SESSION:-}
  D_BACKEND=none; D_OUTPUT=""; D_MODE=""
  if [[ $d == *KDE* ]] && has kscreen-doctor; then
    D_BACKEND=kscreen
    read -r D_OUTPUT D_MODE < <(kscreen-doctor -j 2>/dev/null | python3 -I -c '
import json, sys
outs = [o for o in json.load(sys.stdin)["outputs"] if o.get("enabled")]
outs.sort(key=lambda o: o.get("priority", 99))
if outs:
    o = outs[0]; m = {x["id"]: x for x in o["modes"]}[o["currentModeId"]]
    print(o["name"], "%dx%d@%d" % (m["size"]["width"], m["size"]["height"], round(m["refreshRate"])))') || true
  elif [[ $d == *GNOME* ]]; then
    D_BACKEND=custom
  elif [[ ${XDG_SESSION_TYPE:-} == wayland ]] && has wlr-randr; then
    D_BACKEND=wlr-randr
    read -r D_OUTPUT D_MODE < <(wlr-randr --json 2>/dev/null | python3 -I -c '
import json, sys
for o in json.load(sys.stdin):
    if o.get("enabled"):
        for m in o["modes"]:
            if m.get("current"):
                print(o["name"], "%dx%d@%d" % (m["width"], m["height"], round(m["refresh"]))); sys.exit()') || true
  elif [[ ${XDG_SESSION_TYPE:-} == x11 ]] && has xrandr; then
    D_BACKEND=xrandr
    read -r D_OUTPUT D_MODE < <(xrandr --query | awk '
      / connected/ {o=$1; p=($3=="primary")} o && /\*/ {for(i=2;i<=NF;i++) if($i~/\*/){r=$i; gsub(/[*+]/,"",r); m=sprintf("%s@%d",$1,r+0.5)}
        if(p||!first){first=o" "m} o=""} END{print first}') || true
  fi

  # Steam
  D_STEAM=""; D_APP_OPEN=""
  if has steam; then D_STEAM="steam"
  elif has flatpak && flatpak info com.valvesoftware.Steam >/dev/null 2>&1; then D_STEAM="flatpak run com.valvesoftware.Steam"; fi
  [[ -n $D_STEAM ]] && D_APP_OPEN="$D_STEAM steam://open/bigpicture"

  # Network card for Wake-on-LAN
  D_IFACE=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
  D_MAC=""; D_NM=""; D_IFACE_WIFI=no
  if [[ -n $D_IFACE ]]; then
    D_MAC=$(cat "/sys/class/net/$D_IFACE/address" 2>/dev/null || true)
    [[ -d /sys/class/net/$D_IFACE/wireless ]] && D_IFACE_WIFI=yes
    has nmcli && D_NM=$(nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v d="$D_IFACE" '$2==d{print $1; exit}')
  fi

  # Dual boot: exactly one Windows entry in the firmware
  D_WINDOWS=no
  "$REPO/lib/sunshine-boot-windows" check >/dev/null 2>&1 && D_WINDOWS=yes

  # Keep choices already made in sunshine.conf
  D_ENCODER=$(sunshine_conf_get encoder); D_CAPTURE=$(sunshine_conf_get capture)
  D_ADAPTER=$(sunshine_conf_get adapter_name)
  D_BLOCK_CTRL=no; [[ $(sunshine_conf_get controller) == disabled ]] && D_BLOCK_CTRL=yes
  D_SETCAP=no
  local bin; bin=$(readlink -f "$(command -v sunshine 2>/dev/null || true)" 2>/dev/null || true)
  if [[ -n $bin && $D_SUNSHINE_FLATPAK == no ]] && getcap "$bin" 2>/dev/null | grep -q cap_sys_admin; then D_SETCAP=yes; fi
}

cmd_configure() {
  local client_ip="" force=no
  while (($#)); do case $1 in
    --client-ip) client_ip=${2:-}; shift; shift || true ;;
    --force) force=yes; shift ;;
    *) die "unknown option $1" ;;
  esac; done
  [[ -e $CONFIG_SRC && $force == no ]] && die "config.env exists (use --force to regenerate)"
  detect

  if [[ -z $client_ip && -t 0 ]]; then
    read -r -p "IP address of your TV / streaming box (optional, Enter to skip): " client_ip
  fi
  [[ -n $client_ip ]] || info "no client IP given: fine - the paired TV is recognised on any address (see FIREWALL_SCOPE)"

  say "Detected"
  info "Sunshine unit:    ${D_SUNSHINE_UNIT:-NOT FOUND (install Sunshine first)}  flatpak=$D_SUNSHINE_FLATPAK"
  info "Firewall:         $D_FIREWALL"
  info "Display:          backend=$D_BACKEND primary=${D_OUTPUT:-?} current=${D_MODE:-?} (stream screen: chosen per stream, DISPLAY_OUTPUT=auto)"
  info "Steam:            ${D_STEAM:-not found}"
  info "Wake-on-LAN NIC:  ${D_IFACE:-?} ${D_MAC:-?} (NetworkManager: ${D_NM:-none})"
  info "Encoder/capture:  ${D_ENCODER:-auto}/${D_CAPTURE:-auto} adapter=${D_ADAPTER:-auto} setcap=$D_SETCAP"
  info "Windows:          tile \"Steam on Windows\"=$D_WINDOWS (dual boot)"
  [[ $D_BACKEND == custom ]] && warn "GNOME: set DISPLAY_SET_CMD/DISPLAY_RESTORE_CMD in config.env (see README) or DISPLAY_BACKEND=none"
  [[ $D_IFACE_WIFI == yes ]] && warn "$D_IFACE is Wi-Fi - Wake-on-LAN over Wi-Fi rarely works; use Ethernet or set WAKE_ON_LAN=no"
  [[ -z $D_STEAM ]] && warn "Steam not found - set APP_NAME/APP_OPEN_CMD for the app you want to stream"

  local wol=yes; [[ -z $D_MAC || $D_IFACE_WIFI == yes ]] && wol=no
  CFG_CLIENT_IP=$client_ip CFG_UNIT=${D_SUNSHINE_UNIT:-app-dev.lizardbyte.app.Sunshine.service} \
  CFG_FIREWALL=$D_FIREWALL CFG_BACKEND=$D_BACKEND CFG_OUTPUT=auto CFG_MODE=$D_MODE \
  CFG_STEAM=${D_STEAM:-steam} CFG_APP_OPEN=${D_APP_OPEN:-steam steam://open/bigpicture} \
  CFG_IFACE=$D_IFACE CFG_MAC=$D_MAC CFG_NM=$D_NM CFG_WOL=$wol CFG_BLOCK_CTRL=$D_BLOCK_CTRL \
  CFG_ENCODER=$D_ENCODER CFG_CAPTURE=$D_CAPTURE CFG_ADAPTER=$D_ADAPTER CFG_SETCAP=$D_SETCAP \
  CFG_FLATPAK=$D_SUNSHINE_FLATPAK CFG_WINDOWS=$D_WINDOWS \
  python3 -I - "$REPO/config.env.example" "$CONFIG_SRC" <<'EOF'
import os, re, shlex, sys
src, dst = sys.argv[1:3]
e = os.environ
values = {
    "SUNSHINE_UNIT": e["CFG_UNIT"], "CLIENT_IP": e["CFG_CLIENT_IP"],
    "BLOCK_CLIENT_CONTROLLER": e["CFG_BLOCK_CTRL"], "FIREWALL": e["CFG_FIREWALL"],
    "APP_OPEN_CMD": e["CFG_APP_OPEN"], "STEAM_CMD": e["CFG_STEAM"],
    "DISPLAY_BACKEND": e["CFG_BACKEND"],
    "WAKE_ON_LAN": e["CFG_WOL"], "NM_CONNECTION": e["CFG_NM"],
    "SUNSHINE_ENCODER": e["CFG_ENCODER"], "SUNSHINE_CAPTURE": e["CFG_CAPTURE"],
    "SUNSHINE_ADAPTER": e["CFG_ADAPTER"], "SETCAP": e["CFG_SETCAP"],
    "SUNSHINE_FLATPAK": e["CFG_FLATPAK"], "WINDOWS_TILE": e["CFG_WINDOWS"],
}
for k, env in (("DISPLAY_OUTPUT", "CFG_OUTPUT"), ("RESTORE_MODE", "CFG_MODE"),
               ("WOL_IFACE", "CFG_IFACE"), ("WOL_MAC", "CFG_MAC")):
    if e[env]:
        values[k] = e[env]
out = []
for line in open(src):
    m = re.match(r"^([A-Z_]+)=", line)
    if m and m.group(1) in values:
        v = values[m.group(1)]
        line = f"{m.group(1)}={v if re.fullmatch(r'[0-9]+', v) else shlex.quote(v) if v else chr(34)*2}\n"
    out.append(line)
open(dst, "w").writelines(out)
EOF
  say "Wrote $CONFIG_SRC - review it, then run: ./setup.sh install"
}

# ------------------------------------------------------------------ install: user
link() {  # link <src in repo> <dst>
  local src=$1 dst=$2
  run mkdir -p "$(dirname "$dst")"
  if [[ -e $dst && ! -L $dst ]]; then run mv "$dst" "$dst.pre-sunshine-on-demand"; warn "backed up existing $dst"; fi
  run ln -sfn "$src" "$dst"
  info "linked $dst"
}

BACKUP=""
backup() {  # copy $1 aside; drop_unchanged_backup removes the copy again if nothing changed
  BACKUP=""
  [[ -e $1 ]] || return 0
  BACKUP="$1.bak-$(date +%Y%m%d-%H%M%S)"
  run cp -p "$1" "$BACKUP"
}
drop_unchanged_backup() {
  if [[ $DRY == no && -n $BACKUP ]] && cmp -s "$1" "$BACKUP"; then rm -f "$BACKUP"; info "$(basename "$1") unchanged"
  elif [[ -n $BACKUP ]]; then info "backup: $BACKUP"; fi
}

configure_sunshine_conf() {
  local f=$SUN_DIR/sunshine.conf
  run mkdir -p "$SUN_DIR"; [[ -e $f ]] || run touch "$f"
  backup "$f"
  local kbm=enabled ctrl=enabled; [[ $BLOCK_CLIENT_KEYBOARD_MOUSE == yes ]] && kbm=disabled
  [[ $BLOCK_CLIENT_CONTROLLER == yes ]] && ctrl=disabled
  local enc=""; [[ $REQUIRE_ENCRYPTION == yes ]] && enc=2
  local web=""; [[ $WEB_UI_LOCAL_ONLY == yes ]] && web=pc
  if [[ $DRY == yes ]]; then
    info "[dry-run] sunshine.conf: keyboard=$kbm mouse=$kbm controller=$ctrl lan_encryption_mode=${enc:-default} wan_encryption_mode=${enc:-default} origin_web_ui_allowed=${web:-default} encoder=${SUNSHINE_ENCODER:-auto} capture=${SUNSHINE_CAPTURE:-auto} adapter_name=${SUNSHINE_ADAPTER:-auto} min_log_level=${SUNSHINE_LOG_LEVEL:-default} vaapi_strict_rc_buffer=${SUNSHINE_STRICT_RC:-no}"
    return
  fi
  python3 -I - "$f" keyboard="$kbm" mouse="$kbm" controller="$ctrl" lan_encryption_mode="$enc" wan_encryption_mode="$enc" \
    origin_web_ui_allowed="$web" encoder="${SUNSHINE_ENCODER:-}" capture="${SUNSHINE_CAPTURE:-}" \
    adapter_name="${SUNSHINE_ADAPTER:-}" min_log_level="${SUNSHINE_LOG_LEVEL:-}" \
    vaapi_strict_rc_buffer="$([[ ${SUNSHINE_STRICT_RC:-no} == yes ]] && echo enabled)" <<'EOF'
import re, sys
path, pairs = sys.argv[1], [a.split("=", 1) for a in sys.argv[2:]]
lines = open(path).read().splitlines()
for key, val in pairs:
    pat = re.compile(rf"^\s*{key}\s*=")
    idx = [i for i, l in enumerate(lines) if pat.match(l)]
    for i in reversed(idx[1:]):
        del lines[i]
    if val == "":                       # empty = let Sunshine use its default
        if idx: del lines[idx[0]]
    elif idx:
        lines[idx[0]] = f"{key} = {val}"
    else:
        lines.append(f"{key} = {val}")
open(path, "w").write("\n".join(lines) + "\n")
EOF
  drop_unchanged_backup "$f"
}

configure_apps_json() {
  local f=$SUN_DIR/apps.json
  backup "$f"
  if [[ $DRY == yes ]]; then info "[dry-run] apps.json: app '$APP_NAME'$( [[ $WINDOWS_TILE == yes ]] && echo ", '$WINDOWS_APP_NAME'")$( [[ $REMOVE_DESKTOP_APP == yes ]] && echo ', remove Desktop')"; return; fi
  APP_NAME=$APP_NAME APP_OPEN_CMD=$APP_OPEN_CMD BIN=$BIN_DIR INHIBIT=$INHIBIT_SLEEP UNLOCK=$UNLOCK_FOR_STREAM \
  BACKEND=$DISPLAY_BACKEND REMOVE_DESKTOP=$REMOVE_DESKTOP_APP FLATPAK=$SUNSHINE_FLATPAK HIDE_CURSOR=${HIDE_CURSOR:-yes} \
  WINDOWS_TILE=$WINDOWS_TILE WINDOWS_APP_NAME=$WINDOWS_APP_NAME \
  python3 -I - "$f" <<'EOF'
import json, os, sys
path = sys.argv[1]; e = os.environ; b = e["BIN"]
try:
    data = json.load(open(path))
except (FileNotFoundError, json.JSONDecodeError):
    data = {"env": {}, "apps": []}
# Sunshine runs "do" top-to-bottom and "undo" bottom-to-top.
prep = []
# first: remember the paired client's MAC (its HTTPS launch request is still open)
prep.append({"do": f"{b}/sunshine-on-demand learn-client", "undo": ""})
if e["INHIBIT"] == "yes":
    prep.append({"do": "systemctl --user start sunshine-stream-inhibit.service",
                 "undo": "systemctl --user stop sunshine-stream-inhibit.service"})
if e["UNLOCK"] == "yes":
    prep.append({"do": f"{b}/sunshine-session-lock unlock", "undo": f"{b}/sunshine-session-lock relock"})
if "bigpicture" in e["APP_OPEN_CMD"]:
    # undo runs after the display is restored, so Steam re-lays out for the normal mode
    prep.append({"do": "", "undo": f"{b}/sunshine-steam-reset"})
if e["HIDE_CURSOR"] == "yes":
    # KDE: pointer hidden after 1 s without mouse movement while streaming
    prep.append({"do": f"{b}/sunshine-cursor hide", "undo": f"{b}/sunshine-cursor restore"})
if e["BACKEND"] != "none":
    prep.append({"do": f"{b}/sunshine-display-mode stream", "undo": f"{b}/sunshine-display-mode restore"})
detached = [f"setsid {b}/sunshine-open-app"]
# Dual boot: "check" refuses the launch, "run" restarts into Windows (or gives up,
# which ends the stream)
win_prep = [{"do": f"{b}/sunshine-boot-windows check", "undo": ""}]
if e["BACKEND"] != "none":
    win_prep.append({"do": f"{b}/sunshine-display-mode wake", "undo": ""})
win_cmd = f"{b}/sunshine-boot-windows run"
if e["FLATPAK"] == "yes":
    # Flatpak Sunshine runs commands inside its sandbox; run them on the host instead
    host = lambda c: f"flatpak-spawn --host {c}" if c else c
    prep = [{"do": host(x["do"]), "undo": host(x["undo"])} for x in prep]
    detached = [host(c) for c in detached]
    win_prep = [{"do": host(x["do"]), "undo": ""} for x in win_prep]
    win_cmd = host(win_cmd)
app = {"name": e["APP_NAME"], "prep-cmd": prep, "detached": detached}
if "bigpicture" in e["APP_OPEN_CMD"]:
    app["image-path"] = "steam.png"
apps = [a for a in data.get("apps", []) if a.get("name") != e["APP_NAME"]]
if e["REMOVE_DESKTOP"] == "yes":
    apps = [a for a in apps if a.get("name") != "Desktop"]
apps = [a for a in apps if "sunshine-boot-windows run" not in a.get("cmd", "")]
windows = {"name": e["WINDOWS_APP_NAME"], "prep-cmd": win_prep, "cmd": win_cmd, "auto-detach": False}
data["apps"] = [app] + ([windows] if e["WINDOWS_TILE"] == "yes" else []) + apps
json.dump(data, open(path, "w"), indent=2)
open(path, "a").write("\n")
EOF
  drop_unchanged_backup "$f"
}

install_user() {
  say "User files"
  run mkdir -p "$CONF_DIR"; run install -m 600 "$CONFIG_SRC" "$CONF_DIR/config.env"; info "copied config to $CONF_DIR/config.env"
  for s in "$REPO"/bin/*; do link "$s" "$BIN_DIR/$(basename "$s")"; done
  for u in "$REPO"/systemd/user/*; do link "$u" "$UNIT_DIR/$(basename "$u")"; done
  run mkdir -p "$APP_DIR"
  for a in "$REPO"/share/applications/*.desktop; do
    [[ -L $APP_DIR/$(basename "$a") ]] && run rm "$APP_DIR/$(basename "$a")"
    if [[ $DRY == yes ]]; then info "[dry-run] render $APP_DIR/$(basename "$a")"
    else sed "s#@BIN@#$BIN_DIR#g" "$a" > "$APP_DIR/$(basename "$a")"; info "wrote $APP_DIR/$(basename "$a")"; fi
  done

  say "Sunshine configuration"
  configure_sunshine_conf
  configure_apps_json

  say "User services"
  # Every Sunshine start also runs the health check (restarts it if it found no
  # display/encoder, e.g. right after resume from sleep).
  local dropin="$UNIT_DIR/$SUNSHINE_UNIT.d/sunshine-on-demand.conf"
  if [[ $DRY == yes ]]; then info "[dry-run] write $dropin (Wants=sunshine-healthcheck.service, ExecStartPre=display wake + layout restore)"
  else
    mkdir -p "${dropin%/*}"
    # ExecStartPre: wake the display first - with the screen asleep (locked
    # desktop), Sunshine's capture finds no output and fails. Then put back a
    # multi-monitor layout a crashed/killed stream left behind (no-op otherwise).
    printf '# written by sunshine-on-demand setup.sh\n[Unit]\nWants=sunshine-healthcheck.service\n[Service]\nExecStartPre=-%s/sunshine-display-mode wake\nExecStartPre=-%s/sunshine-display-layout restore\n' "$BIN_DIR" "$BIN_DIR" > "$dropin"
    info "wrote $dropin"
  fi
  run systemctl --user daemon-reload
  run systemctl --user enable sunshine-login.service
  if (( IDLE_LIMIT > 0 )); then run systemctl --user enable --now sunshine-idle-stop.timer
  else run systemctl --user disable --now sunshine-idle-stop.timer 2>/dev/null || true; fi
  if [[ $ON_DEMAND == yes ]]; then run systemctl --user disable "$SUNSHINE_UNIT" 2>/dev/null || true; info "Sunshine no longer starts at login"; fi
  if systemctl --user is-active --quiet "$SUNSHINE_UNIT"; then warn "Sunshine is running - restart it to load the new config: sunshine-on-demand stop; sunshine-on-demand start"; fi
}

# ------------------------------------------------------------------ install: system
render_unit() {  # render_unit <template> <dest>
  local tmp; tmp=$(mktemp)
  sed -e "s/@USER@/$(id -un)/g" -e "s/@UID@/$(id -u)/g" "$1" > "$tmp"
  sudo_run install -m 644 "$tmp" "$2"; rm -f "$tmp"
}

# Physical Ethernet/Wi-Fi interfaces (no VPN/tun, docker, veth, bridges): the LAN side.
lan_ifaces() {
  if [[ -n ${LAN_IFACES:-} ]]; then echo "$LAN_IFACES"; return; fi
  local d out=()
  for d in /sys/class/net/*; do
    [[ -e $d/device && $(cat "$d/type" 2>/dev/null) == 1 ]] && out+=("${d##*/}")
  done
  (( ${#out[@]} )) || out=("$(ip route show default 2>/dev/null | awk '{print $5; exit}')")
  echo "${out[*]}"
}

# Remove every rule this project added (also older single-IP rules), so a
# re-install never leaves stale ones behind.
firewall_remove_ours() {
  if [[ $DRY == yes ]]; then info "[dry-run] remove existing sunshine-on-demand firewall rules"; return; fi
  case $FIREWALL in
    ufw)
      local n
      for n in $(sudo ufw status numbered | sed -n 's/^\[ *\([0-9]\+\)\].*sunshine-on-demand:.*/\1/p' | sort -rn); do
        sudo ufw --force delete "$n" >/dev/null && info "removed ufw rule #$n"
      done ;;
    firewalld)
      local z r
      for z in $(sudo firewall-cmd --permanent --get-zones); do
        sudo firewall-cmd --permanent --zone="$z" --list-rich-rules \
          | grep -E 'source address="[^"]+" port port="(47984|47989|48010|47998-48000|9)" protocol="(tcp|udp)" accept' \
          | while IFS= read -r r; do
              sudo firewall-cmd --permanent --zone="$z" --remove-rich-rule="$r" >/dev/null && info "removed ($z): $r"
            done
      done ;;
  esac
}

firewall_rules() {  # firewall_rules add|delete
  local action=$1
  [[ $FIREWALL == none ]] && { info "no firewall configured (FIREWALL=none)"; return 0; }
  [[ $FIREWALL == ufw || $FIREWALL == firewalld ]] || { warn "unknown FIREWALL '$FIREWALL'"; return 0; }
  firewall_remove_ours
  [[ $action == add ]] || return 0

  # Sources: "lan" = private addresses arriving on the PC's Ethernet/Wi-Fi
  # interfaces (the paired TV works on any address); "client" = only CLIENT_IP.
  local srcs ifaces ip ifc
  if [[ $FIREWALL_SCOPE == client ]]; then srcs="${CLIENT_IPS[*]}"; ifaces=""
  else srcs=$PRIVATE_NETS; ifaces=$(lan_ifaces); fi

  case $FIREWALL in
    ufw)
      ufw_rule() {  # ufw_rule <ports> <proto> <comment>
        for ip in $srcs; do
          if [[ -n $ifaces ]]; then
            for ifc in $ifaces; do
              sudo_run ufw allow in on "$ifc" from "$ip" to any port "$1" proto "$2" comment "sunshine-on-demand: $3"
            done
          else
            sudo_run ufw allow from "$ip" to any port "$1" proto "$2" comment "sunshine-on-demand: $3"
          fi
        done
      }
      ufw_rule "$SUNSHINE_TCP" tcp "Sunshine"
      ufw_rule "$SUNSHINE_UDP" udp "Sunshine stream"
      if [[ $WAKE_ON_LAN == yes ]]; then ufw_rule 9 udp "Wake-on-LAN"; fi ;;
    firewalld)
      # firewalld has zones: add the rules to the zone(s) of the LAN interfaces
      # (a cafe Wi-Fi in the "public" zone stays closed).
      local zones="" z p
      if [[ -n $ifaces ]]; then
        for ifc in $ifaces; do
          z=$(firewall-cmd --get-zone-of-interface="$ifc" 2>/dev/null) || z=$(firewall-cmd --get-default-zone)
          [[ " $zones " == *" $z "* ]] || zones+=" $z"
        done
      else zones=$(firewall-cmd --get-default-zone); fi
      for z in $zones; do
        for ip in $srcs; do
          for p in "47984 tcp" "47989 tcp" "48010 tcp" "47998-48000 udp" "9 udp"; do
            [[ $p == "9 udp" && $WAKE_ON_LAN != yes ]] && continue
            sudo_run firewall-cmd --permanent --zone="$z" --add-rich-rule="rule family=\"ipv4\" source address=\"$ip\" port port=\"${p% *}\" protocol=\"${p#* }\" accept"
          done
        done
      done
      sudo_run firewall-cmd --reload ;;
  esac
}

# Pointer follows the input device: controller -> hidden, keyboard/mouse -> shown.
install_input_watch() {
  local u=/etc/systemd/system/sunshine-input-watch.service
  if [[ ${HIDE_CURSOR:-yes} == yes && ${HIDE_CURSOR_ON_CONTROLLER:-yes} == yes ]]; then
    say "Pointer: hidden on controller input, shown on keyboard/mouse (sunshine-input-watch)"
    sudo_run install -D -m 755 "$REPO/lib/sunshine-input-watch.py" "$SYS_LIB/sunshine-input-watch.py"
    sudo_run install -m 644 "$REPO/systemd/system/sunshine-input-watch.service" "$u"
    sudo_run systemctl daemon-reload
    sudo_run systemctl enable --now sunshine-input-watch.service
    sudo_run systemctl restart sunshine-input-watch.service
  elif [[ -e $u ]]; then
    sudo_run systemctl disable --now sunshine-input-watch.service 2>/dev/null || true
    sudo_run rm -f "$u"; sudo_run systemctl daemon-reload
  fi
}

# Dual boot: the service behind the "Steam on Windows" tile, and permission for you to start it.
POLKIT_RULE=/etc/polkit-1/rules.d/49-sunshine-boot-windows.rules
install_windows_tile() {
  if [[ $WINDOWS_TILE != yes ]]; then
    [[ -e /etc/systemd/system/sunshine-boot-windows.service ]] && remove_windows_tile
    return 0
  fi
  say "Tile '$WINDOWS_APP_NAME': restart into Windows once"
  "$REPO/lib/sunshine-boot-windows" check | sed 's/^/   /' || warn "Windows not found - the tile will refuse to start"
  sudo_run install -D -m 755 "$REPO/lib/sunshine-boot-windows" "$SYS_LIB/sunshine-boot-windows"
  sudo_run install -m 644 "$REPO/systemd/system/sunshine-boot-windows.service" /etc/systemd/system/sunshine-boot-windows.service
  render_unit "$REPO/systemd/system/49-sunshine-boot-windows.rules.in" "$POLKIT_RULE"
  sudo_run systemctl daemon-reload
}

remove_windows_tile() {
  say "Removing the Windows tile's service"
  sudo_run rm -f "$POLKIT_RULE" /etc/systemd/system/sunshine-boot-windows.service "$SYS_LIB/sunshine-boot-windows"
  sudo_run systemctl daemon-reload
}

cmd_windows_identity() {
  load_config
  say "Copying this Sunshine's ID, paired clients and key to Windows' EFI partition"
  warn "whoever has these files can pose as this PC; windows/setup.ps1 deletes them after importing"
  sudo_run env WINDOWS_BOOT_LABEL="$WINDOWS_BOOT_LABEL" "$REPO/lib/sunshine-boot-windows" identity "$SUN_DIR"
}

install_system() {
  say "System units (sudo)"
  local tmp; tmp=$(mktemp)
  printf 'WOL_MAC=%s\nCLIENT_IP="%s"\nSUNSHINE_UNIT=%s\nSOD_USER=%s\nTV_AUTOLOGIN=%s\nTV_WAKE_TYPES="%s"\nTV_CLIENT_CHECK_SECONDS=%s\nSTREAM_IFACE=%s\nSTREAM_PACING_MBIT=%s\nFIREWALL_SCOPE=%s\nSOD_BIN=%s\nWINDOWS_BOOT_LABEL="%s"\n' \
    "$WOL_MAC" "$CLIENT_IP" "$SUNSHINE_UNIT" "$(id -un)" "$TV_AUTOLOGIN" "$TV_WAKE_TYPES" "$TV_CLIENT_CHECK_SECONDS" \
    "${STREAM_IFACE:-$WOL_IFACE}" "${STREAM_PACING_MBIT:-}" "$FIREWALL_SCOPE" "$BIN_DIR" "$WINDOWS_BOOT_LABEL" > "$tmp"
  sudo_run install -m 644 "$tmp" "$SYS_ENV"; rm -f "$tmp"
  sudo_run install -D -m 755 "$REPO/lib/sunshine-wol-handler.py" "$SYS_LIB/sunshine-wol-handler.py"
  # learned MACs of the paired client (written at stream start as you, read at boot)
  sudo_run install -d -m 755 -o "$(id -un)" "$SYS_STATE"
  sudo_run install -m 644 "$REPO/systemd/system/sunshine-wol.socket" /etc/systemd/system/sunshine-wol.socket
  render_unit "$REPO/systemd/system/sunshine-wol.service.in" /etc/systemd/system/sunshine-wol.service
  render_unit "$REPO/systemd/system/sunshine-resume.service.in" /etc/systemd/system/sunshine-resume.service
  [[ -d /usr/local/lib/sunshine-wol ]] && sudo_run rm -rf /usr/local/lib/sunshine-wol   # pre-generalization layout
  sudo_run systemctl daemon-reload
  if [[ $WAKE_ON_LAN == yes ]]; then
    sudo_run systemctl enable --now sunshine-wol.socket
    sudo_run systemctl enable sunshine-resume.service
  else
    sudo_run systemctl disable --now sunshine-wol.socket sunshine-resume.service 2>/dev/null || true
  fi

  install_tv_session
  install_stream_pacing
  install_input_watch
  install_windows_tile

  if [[ $FIREWALL_SCOPE == client ]]; then say "Firewall ($FIREWALL): only $CLIENT_IP may reach Sunshine"
  else say "Firewall ($FIREWALL): Sunshine reachable from private addresses on $(lan_ifaces) - only the paired client can stream"; fi
  firewall_rules add

  if [[ $WAKE_ON_LAN == yes && -n ${NM_CONNECTION:-} ]]; then
    say "Network card: wake on magic packet"
    if [[ $(nmcli -g 802-3-ethernet.wake-on-lan connection show "$NM_CONNECTION" 2>/dev/null) == magic ]]; then
      info "already set on '$NM_CONNECTION'"
    else
      sudo_run nmcli connection modify "$NM_CONNECTION" 802-3-ethernet.wake-on-lan magic
      sudo_run nmcli connection up "$NM_CONNECTION"
    fi
    info "also enable Wake-on-LAN in your BIOS/UEFI (see README)"
  fi
  [[ $SETCAP == yes ]] && cmd_setcap
  return 0
}

install_stream_pacing() {
  local u=/etc/systemd/system/sunshine-stream-pacing.service d=/etc/NetworkManager/dispatcher.d/90-sunshine-stream-pacing
  if [[ -z ${STREAM_PACING_MBIT:-} ]]; then
    if [[ -e $u ]]; then
      say "Removing stream pacing"
      sudo_run systemctl disable --now sunshine-stream-pacing.service 2>/dev/null || true
      sudo_run rm -f "$u" "$d" "$SYS_LIB/sunshine-stream-pacing"
      sudo_run systemctl daemon-reload
    fi
    return 0
  fi
  say "Stream pacing: Sunshine video paced to ${STREAM_PACING_MBIT} Mbit/s on ${STREAM_IFACE:-$WOL_IFACE}"
  sudo_run install -D -m 755 "$REPO/lib/sunshine-stream-pacing" "$SYS_LIB/sunshine-stream-pacing"
  sudo_run install -m 644 "$REPO/systemd/system/sunshine-stream-pacing.service" "$u"
  if [[ -d /etc/NetworkManager/dispatcher.d ]]; then sudo_run install -m 755 "$REPO/lib/90-sunshine-stream-pacing" "$d"; fi
  sudo_run systemctl daemon-reload
  sudo_run systemctl enable sunshine-stream-pacing.service
  sudo_run systemctl restart sunshine-stream-pacing.service
}

install_tv_session() {
  if [[ $TV_SESSION != yes ]]; then
    if [[ -e /etc/systemd/system/sunshine-tv-autologin.service ]]; then remove_tv_session; fi
    return 0
  fi
  say "TV session (cold boot via Wake-on-LAN -> locked Steam Big Picture kiosk)"
  local f
  for f in sunshine-tv-session sunshine-tv-session-inner sunshine-tv-autologin; do
    sudo_run install -D -m 755 "$REPO/tv-session/$f" "$SYS_LIB/$f"
  done
  sudo_run install -D -m 644 "$REPO/tv-session/sunshine-tv.desktop" /usr/share/wayland-sessions/sunshine-tv.desktop
  for f in sunshine-tv-autologin.service sunshine-tv-clientcheck.service sunshine-tv-wake.path sunshine-tv-wake.service; do
    sudo_run install -m 644 "$REPO/tv-session/$f" "/etc/systemd/system/$f"
  done
  if [[ -e /etc/plasmalogin.conf && ! -e /etc/plasmalogin.conf.pre-sunshine-on-demand ]]; then
    sudo_run cp -p /etc/plasmalogin.conf /etc/plasmalogin.conf.pre-sunshine-on-demand
  fi
  sudo_run systemctl daemon-reload
  sudo_run systemctl enable sunshine-tv-autologin.service sunshine-tv-clientcheck.service
  sudo_run systemctl enable --now sunshine-tv-wake.path
  info "auto-login mode: $TV_AUTOLOGIN"
}

remove_tv_session() {
  say "Removing the TV session"
  sudo_run systemctl disable --now sunshine-tv-autologin.service sunshine-tv-clientcheck.service sunshine-tv-wake.path 2>/dev/null || true
  # clear an auto-login this project set up
  if [[ -x $SYS_LIB/sunshine-tv-autologin ]]; then sudo_run env TV_AUTOLOGIN=no "$SYS_LIB/sunshine-tv-autologin"; fi
  sudo_run rm -f /etc/systemd/system/sunshine-tv-autologin.service /etc/systemd/system/sunshine-tv-clientcheck.service \
    /etc/systemd/system/sunshine-tv-wake.path \
    /etc/systemd/system/sunshine-tv-wake.service /usr/share/wayland-sessions/sunshine-tv.desktop \
    "$SYS_LIB/sunshine-tv-session" "$SYS_LIB/sunshine-tv-session-inner" "$SYS_LIB/sunshine-tv-autologin"
  sudo_run systemctl daemon-reload
}

cmd_setcap() {
  local bin; bin=$(readlink -f "$(command -v sunshine 2>/dev/null || true)" 2>/dev/null || true)
  [[ -n $bin && $bin != *flatpak* ]] || { warn "no native sunshine binary (Flatpak can't use setcap; use portal capture)"; return 0; }
  say "Granting $bin cap_sys_admin (KMS capture) + cap_sys_nice"
  sudo_run setcap cap_sys_admin,cap_sys_nice+p "$bin"
}

cmd_install() {
  local what=all
  while (($#)); do case $1 in
    --user) what=user; shift ;; --system) what=system; shift ;; --dry-run) DRY=yes; shift ;;
    *) die "unknown option $1" ;;
  esac; done
  load_config
  [[ $what != system ]] && install_user
  [[ $what != user ]] && install_system
  say "${c_grn}Done.${c_off} Check with: ./setup.sh status"
}

# ------------------------------------------------------------------ extras
cmd_extra() {
  local name=${1:-}; shift || true
  [[ ${1:-} == --dry-run ]] && DRY=yes
  case $name in
    lg-webos-devmode)
      has ares-novacom || [[ -x $BIN_DIR/ares-novacom ]] || warn "ares-novacom not found - see extras/lg-webos-devmode/README.md"
      link "$REPO/extras/lg-webos-devmode/lgtv-devmode-extend" "$BIN_DIR/lgtv-devmode-extend"
      link "$REPO/extras/lg-webos-devmode/lgtv-stream-stats" "$BIN_DIR/lgtv-stream-stats"
      for u in lgtv-devmode-extend.service lgtv-devmode-extend.timer; do link "$REPO/extras/lg-webos-devmode/$u" "$UNIT_DIR/$u"; done
      run systemctl --user daemon-reload
      run systemctl --user enable --now lgtv-devmode-extend.timer ;;
    rdr2-epic-heroic)
      local dst="${HEROIC_WRAPPER_DIR:-$HOME/Games/Heroic}/rdr2-fake-egl-wrapper.sh"
      link "$REPO/extras/rdr2-epic-heroic/rdr2-fake-egl-wrapper.sh" "$dst"
      info "now set it as the wrapper command in Heroic -> RDR2 -> Settings -> Advanced (see extras/rdr2-epic-heroic/README.md)" ;;
    *) die "usage: ./setup.sh extra lg-webos-devmode|rdr2-epic-heroic [--dry-run]" ;;
  esac
}

# ------------------------------------------------------------------ status / uninstall
cmd_status() {
  # shellcheck source=/dev/null
  [[ -r $CONFIG_SRC ]] && . "$CONFIG_SRC"
  local u=${SUNSHINE_UNIT:-app-dev.lizardbyte.app.Sunshine.service} s
  say "Sunshine ($u)"
  info "active=$(systemctl --user is-active "$u" 2>/dev/null)  autostart=$(systemctl --user is-enabled "$u" 2>/dev/null)"
  say "User units"
  for s in sunshine-idle-stop.timer sunshine-login.service sunshine-stream-inhibit.service sunshine-healthcheck.service lgtv-devmode-extend.timer; do
    info "$s: $(systemctl --user is-enabled "$s" 2>/dev/null || true) / $(systemctl --user is-active "$s" 2>/dev/null || true)"
  done
  say "System units"
  for s in sunshine-wol.socket sunshine-resume.service sunshine-input-watch.service sunshine-tv-autologin.service sunshine-tv-clientcheck.service sunshine-tv-wake.path sunshine-stream-pacing.service; do
    info "$s: $(systemctl is-enabled "$s" 2>/dev/null || true) / $(systemctl is-active "$s" 2>/dev/null || true)"
  done
  if [[ -n ${NM_CONNECTION:-} ]] && has nmcli; then
    say "Wake-on-LAN"; info "$NM_CONNECTION: $(nmcli -g 802-3-ethernet.wake-on-lan connection show "$NM_CONNECTION" 2>/dev/null)"
  fi
  local bin; bin=$(readlink -f "$(command -v sunshine 2>/dev/null || true)" 2>/dev/null || true)
  [[ -n $bin ]] && { say "Capabilities"; info "$(getcap "$bin" 2>/dev/null || true)"; }
  say "Paired client, as learned at stream start (MAC, last IP, when)"
  if [[ -s $SYS_STATE/clients ]]; then
    while read -r m i t; do info "$m  $i  $(date -d "@$t" '+%F %R' 2>/dev/null)"; done < "$SYS_STATE/clients"
  else info "none yet - learned at the first stream (used to recognise the TV at boot)"; fi
  say "Screens (DISPLAY_OUTPUT=${DISPLAY_OUTPUT:-auto})"
  "$BIN_DIR/sunshine-display-layout" status 2>/dev/null | sed 's/^/   /' || true
  if [[ ${WINDOWS_TILE:-no} == yes ]]; then
    say "Windows tile"
    info "$(WINDOWS_BOOT_LABEL="${WINDOWS_BOOT_LABEL:-}" "$REPO/lib/sunshine-boot-windows" check 2>&1)"
    info "service: $([[ -e /etc/systemd/system/sunshine-boot-windows.service ]] && echo installed || echo "missing (setup.sh install --system)")"
  fi
  say "Last events"
  journalctl --user -t sunshine-tv-session -t sunshine-on-demand -t sunshine-session-lock -t sunshine-steam-reset -t sunshine-display-mode -t sunshine-display-layout -n 6 --no-pager -o short 2>/dev/null | sed 's/^/   /'
  journalctl -u sunshine-tv-autologin -u sunshine-tv-clientcheck -u sunshine-tv-wake -b --no-pager -o cat 2>/dev/null | grep -E 'wake-up type|wake:|client-check:' | tail -4 | sed 's/^/   /' || true
  journalctl -u sunshine-wol -n 3 --no-pager -o cat 2>/dev/null | grep -v -e '^Starting' -e '^Finished' | sed 's/^/   /' || true
}

cmd_report() {
  local boot=${1:-0} out
  # shellcheck source=/dev/null
  [[ -r $CONFIG_SRC ]] && . "$CONFIG_SRC"
  local u=${SUNSHINE_UNIT:-app-dev.lizardbyte.app.Sunshine.service}
  out="${XDG_CACHE_HOME:-$HOME/.cache}/sunshine-on-demand/report-$(date +%Y%m%d-%H%M%S).txt"
  mkdir -p "$(dirname "$out")"
  {
    echo "# sunshine-on-demand report, boot $boot, generated $(date)"
    journalctl --list-boots --no-pager 2>/dev/null | tail -3
    echo; echo "## System: boot reason, wake listener, TV auto-login, resume, login manager sessions"
    journalctl -b "$boot" --no-pager -o short-iso -u sunshine-tv-autologin -u sunshine-tv-clientcheck -u sunshine-tv-wake -u sunshine-wol -u sunshine-resume -u sunshine-boot-windows 2>/dev/null \
      | grep -vE 'Deactivated|Consumed|^-- '
    journalctl -b "$boot" --no-pager -o short-iso 2>/dev/null | grep -E 'systemd-logind.*(New|Removed) session|PM: suspend (entry|exit)|System is (powering|rebooting)'
    echo; echo "## User: TV session and helpers"
    journalctl --user -b "$boot" --no-pager -o short-iso -t sunshine-tv-session -t sunshine-on-demand -t sunshine-session-lock \
      -t sunshine-display-mode -t sunshine-display-layout -t sunshine-steam-reset -t sunshine-idle-stop -t sunshine-open-app -t sunshine-boot-windows 2>/dev/null
    echo; echo "## Screens"
    "$BIN_DIR/sunshine-display-layout" status 2>/dev/null || true
    echo; echo "## Firewall: blocked connections to Sunshine's ports (FIREWALL_SCOPE=${FIREWALL_SCOPE:-lan})"
    journalctl -k -b "$boot" --no-pager -o cat 2>/dev/null | grep -E 'BLOCK|REJECT|DROP' \
      | grep -oE 'SRC=[0-9.]+ .*DPT=(4798[4-9]|4799[0-9]|4800[0-9]|48010)\b' | grep -oE 'SRC=[0-9.]+|DPT=[0-9]+' | paste -d' ' - - | sort | uniq -c | sort -rn | head
    echo; echo "## Stream quality"
    echo "Oversized frames sent without FEC this boot: $(journalctl --user -b "$boot" -u "$u" --no-pager -o cat 2>/dev/null | grep -c 'Skipping FEC for abnormally large')"
    if [[ -x $BIN_DIR/lgtv-stream-stats ]]; then
      echo "LG TV counters (cumulative since the TV booted): $("$BIN_DIR/lgtv-stream-stats" now 2>&1)"
    fi
    echo; echo "## Controller (Bluetooth reconnects this boot)"
    journalctl -k -b "$boot" --no-pager -o short-iso 2>/dev/null | grep -E 'input: .*(Xbox|Controller|Gamepad)|failed to send FF report' | cut -c1-150
    echo; echo "## Sunshine: lifecycle, client requests and sessions (set SUNSHINE_LOG_LEVEL=debug for every request)"
    journalctl --user -b "$boot" -u "$u" --no-pager -o short-iso 2>/dev/null | grep -E 'Started|Stopp|CLIENT|session|Executing|Error|Fatal|Warning|/(serverinfo|pair|applist|launch|resume|cancel|appasset)|TUNNEL|Client|client' \
      | grep -vE 'Found interface|config:' | cut -c1-260
  } > "$out"
  say "Report written to $out ($(wc -l < "$out") lines)"
}

cmd_uninstall() {
  [[ ${1:-} == --dry-run ]] && DRY=yes
  load_config
  say "User side"
  run systemctl --user disable --now sunshine-idle-stop.timer 2>/dev/null || true
  run systemctl --user disable sunshine-login.service 2>/dev/null || true
  local f
  if [[ $DRY == no ]]; then
    "$BIN_DIR/sunshine-on-demand" cleanup 2>/dev/null || true
    "$BIN_DIR/sunshine-display-layout" restore 2>/dev/null || true
  fi
  for f in "$REPO"/bin/*; do
    if [[ -L $BIN_DIR/$(basename "$f") ]]; then run rm "$BIN_DIR/$(basename "$f")"; fi
  done
  for f in "$REPO"/systemd/user/*; do
    if [[ -L $UNIT_DIR/$(basename "$f") ]]; then run rm "$UNIT_DIR/$(basename "$f")"; fi
  done
  for f in "$REPO"/share/applications/*; do
    if [[ -e $APP_DIR/$(basename "$f") ]]; then run rm "$APP_DIR/$(basename "$f")"; fi
  done
  f="$UNIT_DIR/$SUNSHINE_UNIT.d/sunshine-on-demand.conf"
  if [[ -e $f ]]; then run rm "$f"; run rmdir --ignore-fail-on-non-empty "${f%/*}"; fi
  run rm -rf "$CONF_DIR"
  run systemctl --user daemon-reload
  info "Sunshine's own config was left in place (backups: $SUN_DIR/*.bak-*)."
  info "To start Sunshine at login again: systemctl --user enable $SUNSHINE_UNIT"
  say "System side (sudo)"
  remove_tv_session
  STREAM_PACING_MBIT="" install_stream_pacing
  remove_windows_tile
  sudo_run systemctl disable --now sunshine-wol.socket sunshine-resume.service sunshine-input-watch.service 2>/dev/null || true
  sudo_run rm -f /etc/systemd/system/sunshine-input-watch.service
  sudo_run rm -f /etc/systemd/system/sunshine-wol.socket /etc/systemd/system/sunshine-wol.service \
    /etc/systemd/system/sunshine-resume.service "$SYS_ENV"
  sudo_run rm -rf "$SYS_LIB" "$SYS_STATE"
  sudo_run systemctl daemon-reload
  firewall_rules delete || true
  if [[ -n ${NM_CONNECTION:-} ]]; then sudo_run nmcli connection modify "$NM_CONNECTION" 802-3-ethernet.wake-on-lan default; fi
  say "Done. Extras (LG renewal timer, RDR2 wrapper) are removed separately - see their READMEs."
}

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0   # sourced (tests): define functions only

case "${1:-}" in
  configure) shift; cmd_configure "$@" ;;
  install)   shift; cmd_install "$@" ;;
  setcap)    shift; [[ ${1:-} == --dry-run ]] && DRY=yes; cmd_setcap ;;
  extra)     shift; cmd_extra "$@" ;;
  windows-identity) shift; [[ ${1:-} == --dry-run ]] && DRY=yes; cmd_windows_identity ;;
  status)    cmd_status ;;
  report)    shift; cmd_report "$@" ;;
  uninstall) shift; cmd_uninstall "$@" ;;
  *) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
