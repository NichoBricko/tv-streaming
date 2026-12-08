#!/usr/bin/python3 -I
"""Pointer follows the input device (runs as root: reads /dev/input).

  * a game controller button / D-pad press   -> hide the mouse pointer
  * a key press, mouse button or mouse move  -> show it again

It only looks at WHICH KIND of device produced input, never at which keys.
The switching itself is done in the desktop user's session by
`sunshine-cursor hide|restore` (KWin's "Hide Cursor" effect), so nothing is
changed permanently and the user's own setting is respected.

Keyboard/mouse input at the PC also runs `sunshine-on-demand desk-return` while
a stream's one-screen layout is active: if no client is connected any more (the
TV was simply switched off), the other screens come back right away.

A controller is a device with gamepad buttons (BTN_SOUTH); keyboards and mice
come from udev (ID_INPUT_KEYBOARD / MOUSE). Extra keyboard/mouse interfaces of
a controller or its dongle (e.g. the 8BitDo dongle) are ignored. Virtual devices from
Steam, Sunshine and the like are ignored. Hot-plugged devices are picked up
every few seconds.

Environment (/etc/sunshine-on-demand.env): SOD_USER, SOD_BIN (~/.local/bin).
"""
import glob
import os
import pwd
import re
import select
import struct
import subprocess
import sys
import time

EVENT = struct.Struct("llHHi")              # struct input_event (64-bit)
EV_KEY, EV_REL, EV_ABS = 1, 2, 3
ABS_HAT0X, ABS_HAT0Y = 0x10, 0x11
IGNORE_NAMES = ("steam", "sunshine", "libvirtualhid", "virtual", "ydotool", "uinput")
RESCAN = 5.0

user = os.environ.get("SOD_USER", "")
try:
    pw = pwd.getpwnam(user)
except KeyError:
    sys.exit(f"SOD_USER {user!r} not found")
bindir = os.environ.get("SOD_BIN", os.path.join(pw.pw_dir, ".local/bin"))
helper = os.path.join(bindir, "sunshine-cursor")
on_demand = os.path.join(bindir, "sunshine-on-demand")
layout_file = os.path.join(pw.pw_dir, ".local/state/sunshine-on-demand/display-layout.json")
DESK_RETURN_EVERY = 5.0


def log(msg):
    print(msg, flush=True)


def udev_props(dev):
    r = subprocess.run(["udevadm", "info", "-q", "property", "-n", dev],
                       capture_output=True, text=True)
    return dict(l.split("=", 1) for l in r.stdout.splitlines() if "=" in l)


def device_name(dev):
    try:
        return open(f"/sys/class/input/{os.path.basename(dev)}/device/name").read().strip()
    except OSError:
        return ""


def has_gamepad_buttons(dev):
    """True if the device has the gamepad A/South button (BTN_SOUTH, 0x130)."""
    try:
        words = open(f"/sys/class/input/{os.path.basename(dev)}/device/capabilities/key").read().split()
    except OSError:
        return False
    bits = 0
    for w in words:                             # most significant word first
        bits = (bits << 64) | int(w, 16)
    return bool(bits >> 0x130 & 1)


def usb_device(props):
    """ID_PATH without the USB interface suffix (…-usb-0:1:1.2 -> …-usb-0:1)."""
    return re.sub(r":\d+\.\d+$", "", props.get("ID_PATH", "")) or None


def classify():
    """{path: 'pad'|'desk'} for all relevant event devices."""
    props = {d: udev_props(d) for d in glob.glob("/dev/input/event*")}
    pads = {d for d in props if has_gamepad_buttons(d)
            and not any(s in device_name(d).lower() for s in IGNORE_NAMES)}
    pad_usb = {usb_device(props[d]) for d in pads} - {None}
    out = {d: "pad" for d in pads}
    for dev, p in props.items():
        if dev in out or any(s in device_name(dev).lower() for s in IGNORE_NAMES):
            continue
        if usb_device(p) in pad_usb:
            continue                            # extra interfaces of a controller/dongle
        if p.get("ID_INPUT_KEYBOARD") == "1" or p.get("ID_INPUT_KEY") == "1" or p.get("ID_INPUT_MOUSE") == "1":
            out[dev] = "desk"
    return out


def as_user(*cmd):
    bus = f"/run/user/{pw.pw_uid}/bus"
    if not os.path.exists(bus):
        return                                  # nobody logged in
    subprocess.run(["runuser", "-u", user, "--", "env",
                    f"XDG_RUNTIME_DIR=/run/user/{pw.pw_uid}",
                    f"DBUS_SESSION_BUS_ADDRESS=unix:path={bus}", *cmd],
                   capture_output=True, timeout=10)


def run_helper(action):
    if os.access(helper, os.X_OK):
        as_user(helper, action)


def desk_return():
    """In the user's service manager (it has the Wayland session environment
    that kscreen-doctor & co. need), not in this root process."""
    if os.access(on_demand, os.X_OK):
        as_user("systemd-run", "--user", "--quiet", "--collect", "--no-block",
                "--unit", f"sunshine-desk-return-{int(time.time())}", on_demand, "desk-return")


def kind_of(events, kind):
    """Does this batch of events count as deliberate input of that kind?"""
    for _s, _us, typ, code, value in events:
        if kind == "pad":
            if typ == EV_KEY and value == 1:
                return True
            if typ == EV_ABS and code in (ABS_HAT0X, ABS_HAT0Y) and value != 0:
                return True                     # D-pad (sticks ignored: jitter)
        else:
            if typ == EV_KEY and value == 1:
                return True
            if typ == EV_REL:
                return True
    return False


def main():
    fds, kinds, last_scan, mode, last_return = {}, {}, 0.0, None, 0.0
    while True:
        now = time.monotonic()
        if now - last_scan > RESCAN:
            last_scan = now
            wanted = classify()
            for dev in list(fds):
                if dev not in wanted:
                    os.close(fds.pop(dev)); kinds.pop(dev, None)
            for dev, kind in wanted.items():
                if dev not in fds:
                    try:
                        fds[dev] = os.open(dev, os.O_RDONLY | os.O_NONBLOCK)
                        kinds[dev] = kind
                    except OSError:
                        pass
        by_fd = {fd: dev for dev, fd in fds.items()}
        ready, _, _ = select.select(list(by_fd), [], [], RESCAN)
        for fd in ready:
            dev = by_fd[fd]
            try:
                data = os.read(fd, EVENT.size * 64)
            except OSError:
                os.close(fds.pop(dev)); kinds.pop(dev, None)
                continue
            events = [EVENT.unpack_from(data, i) for i in range(0, len(data) - EVENT.size + 1, EVENT.size)]
            kind = kinds[dev]
            if kind == mode and not (kind == "desk" and os.path.exists(layout_file)):
                continue
            if not kind_of(events, kind):
                continue
            if kind != mode:
                mode = kind
                run_helper("hide" if kind == "pad" else "restore")
                log(f"{'controller' if kind == 'pad' else 'keyboard/mouse'} input -> pointer "
                    f"{'hidden' if kind == 'pad' else 'shown'}")
            if kind == "desk" and os.path.exists(layout_file) \
                    and time.monotonic() - last_return > DESK_RETURN_EVERY:
                last_return = time.monotonic()
                desk_return()
                log("keyboard/mouse input while a stream layout is active -> desk-return")


if __name__ == "__main__":
    sys.exit(main())
