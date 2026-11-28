# Xbox controller dropouts over Bluetooth (Linux)

**Symptom:** an Xbox Series or Xbox One controller connected to the PC over Bluetooth disconnects for about a second, now and then. The kernel log shows `failed to send FF report` (a rumble command failing), then the controller reappears:
```bash
journalctl -k -b | grep -E 'failed to send FF report|input: Xbox Wireless Controller'
```
(`./setup.sh report` counts these under "Controller".)

## Likely causes
- **Linux's default LE supervision timeout is only ~420 ms.** A short radio hiccup drops the link, and the reconnect takes about a second. xpadneo's docs recommend shorter connection intervals and a longer timeout for Series controllers.
- **Wi-Fi + Bluetooth combo chips share one antenna.** If Wi-Fi is enabled but unused, its background scans still steal airtime from Bluetooth.
- **Bluetooth USB autosuspend** (`btusb`): rarely the cause, but cheap to rule out.

> ℹ️ Earlier versions turned the Wi-Fi radio and autosuspend off **permanently**, which eventually made new pairings/reconnects fail on a Realtek combo chip ([known problem](#known-problem-the-pc-cant-connect-to-the-controller-any-more)). Since 2026-11-28 `apply.sh` switches them **only while a controller is connected** (below).

## Fix (free, reversible)
```bash
sudo ./apply.sh --dry-run    # preview
sudo ./apply.sh              # LE parameters + the play/connect mode switch
```
1. **LE parameters** (always): 2 s supervision timeout and a short connection interval. It **backs up** `/etc/bluetooth/main.conf` as `main.conf.pre-xbox-bt` (on Arch from the cached bluez package if the file is already tuned).
2. **`xbox-bt-modeswitch.service`** (root) watches BlueZ for a connected game controller:

   | | Wi-Fi radio | Bluetooth USB autosuspend |
   |---|---|---|
   | **Play mode**: a controller connected for 5 s | off (only if Wi-Fi isn't in use) | off |
   | **Connect mode**: no controller connected, at boot, on stop | back on (only if the service turned it off) | on (default) |

   So the link gets the fully tuned radio while you play, and pairing/reconnecting always happen with the defaults that are known to work. Watch it: `journalctl -u xbox-bt-modeswitch -f`.
- **Want to keep Wi-Fi?** Use `--keep-wifi` (only autosuspend is switched). If Wi-Fi is connected (in use), it's never turned off anyway.
- **Undo everything:** `sudo ./revert.sh` (stops the service, which restores connect mode, restores `main.conf` and reloads the Bluetooth driver so the kernel really drops the tuned values).

## Measure the link while playing
Log the live signal strength (RSSI) once per second, play from your usual spot, then Ctrl+C:
```bash
sudo sh -c 'while true; do echo "$(date +%T) $(btmgmt conn-info -t 1 <controller MAC> 2>&1 | grep -io "rssi -*[0-9]*")"; sleep 1; done > /tmp/rssi.log'
```
Around −50 to −75 dBm is healthy; below about −90 the link is at its limit and drops are expected, whatever the software settings. Fix the radio path then: antenna connectors tight, antennas on top of the desk with a clear view of the couch, or a USB Bluetooth adapter on an extension cable towards the couch.

## Find the real reason if it still drops
Record one gaming session with the Bluetooth monitor, in a terminal:
```bash
sudo btmon -w ~/btmon-session.snoop     # Ctrl+C when done
btmon -r ~/btmon-session.snoop | grep -B2 -A6 'Disconnect Complete'
```
The `Reason:` field says why:
- **Connection Timeout (0x08)** = the radio link was lost: placement, interference, antenna;
- **Remote User Terminated (0x13)** = the controller ended it itself, e.g. idle power-off or low battery.

## Known problem: the PC can't connect to the controller any more
**Seen on the reference PC (onboard Realtek RTL8851BE/BU Wi-Fi + Bluetooth combo, BlueZ 5.88, kernel 7.3.6), 2026-11-27, about one day after `apply.sh`.** Status: **open**, root cause not isolated.

- **Symptom:** KDE "Connect" fails instantly ("could not connect"); after removing the device, pairing fails with `org.bluez.Error.AuthenticationCanceled`. The controller advertises with a strong signal (about −49 dBm), the PC opens a connection, and about 50 ms later it ends with **`Connection Failed to be Established (0x3e)`** (`btmon`). 36 of 36 attempts failed. The same controller paired with a phone instantly, so it was the PC side.
- **Ruled out:**
  - the TV (off);
  - controller batteries and a controller reset;
  - signal strength;
  - scanning during the connection;
  - the `[LE]` parameters alone (default `main.conf` + `modprobe -r btusb && modprobe btusb` still failed);
  - kernel, firmware and BlueZ updates (identical to the last working boot).
- **What fixed it:** `revert.sh` + `nmcli radio wifi on` + driver reload + restarting bluetooth and NetworkManager. The controller paired at once. That leaves two suspects:
  - **the Wi-Fi radio being off** (on a combo chip, Bluetooth and Wi-Fi share the radio, and the Wi-Fi side's power state can affect Bluetooth coexistence);
  - **btusb autosuspend being off**;
  - or the combination after some uptime/suspend cycles. Note: the controller *did* reconnect fine for one evening with all three changes active, so it doesn't fail immediately.
- **Not yet done (to resolve it later):**
  1. Re-apply one change at a time (first only `[LE]`, then autosuspend, then Wi-Fi off) and test a fresh pairing plus a reconnect after each, including after suspend/resume and a cold boot via Wake-on-LAN.
  2. Watch `dmesg` for `rtw89`/`btrtl` coexistence messages while Wi-Fi is off.
  3. Decide the default: most likely **don't** turn the Wi-Fi radio off in `apply.sh` (make it opt-in).
- **Isolation log (reference PC):**

  | Date | Active changes | Result |
  |---|---|---|
  | 2026-11-26 | none (before the extra) | 11 reconnects in 3.4 h |
  | 2026-11-26 | all three | 0 reconnects in 71 min; about a day later the PC couldn't connect or pair at all |
  | 2026-11-28 00:11–00:22 | none (after `revert.sh`) | pairing works; 2 reconnects in ~10 min |
  | 2026-11-28 00:23–00:52 | **`[LE]` only** (Wi-Fi radio on, autosuspend default) | 1 reconnect in ~29 min (`failed to send FF report`, ~80 s after a NetworkManager Wi-Fi scan; no clear correlation). Fresh pairing with these settings: not tested yet |
  | 2026-11-28 00:53–00:57 | `[LE]` only | 1 reconnect in ~4 min (00:56:36, back after 2.4 s); **no** Wi-Fi scan in that window. Drops without rumble also happened (00:15, 00:20), so rumble is a symptom, not the trigger |
  | 2026-11-28 ~00:58–01:00 (btmon) | `[LE]` only | 1 reconnect (01:00:23). `btmon`: **Disconnect reason Connection Timeout (0x08)** = the PC stopped receiving the controller's link-layer packets for the full 2 s; no Wi-Fi scan nearby. Points at the **onboard Realtek RTL8851 Bluetooth radio/antenna path** |
  | 2026-11-28 01:07–01:09 | **mode switch, play mode** (= the full 2026-11-26 setup) | still 1 reconnect after ~50 s, so the radio settings weren't the difference |
  | 2026-11-28 01:10–01:18 (RSSI log, `btmgmt conn-info` 1/s) | play mode, playing from the couch | link RSSI **−91 to −98 dBm on average, dips to −105/−107**; the one drop (01:18:04) came right after 4 s at −107. At the PC afterwards: −53 to −65. **Weak signal at the couch: range/antenna path** |
  | 2026-11-28 01:21–01:42 (RSSI log) | play mode, **antenna connectors tightened**, couch | average −91 dBm (before −94), mostly −87 to −95, dips to −105/−107; 1 drop in 21 min (before: 1 in ~7 min), at 01:42:31 during a −95…−105 stretch. Slightly better, still at the limit |
  | 2026-11-28 12:16–17:20 | mode switch (play mode while connected, i.e. Wi-Fi radio **off** + autosuspend off) | ~17 drops with rumble failures in ~5 h (gaps often 30–47 min). Wi-Fi was off during every drop, so Wi-Fi scanning isn't the trigger; the 71 clean minutes on 2026-11-26 fit this pattern and didn't prove the fix |
  | 2026-11-28 17:25–17:52 (btmon, 27 min) | play mode | Controller features: **no LE Power Control, no 2M/Coded PHY**. It requested 7.5 ms interval / 3 s timeout. Traffic tiny and steady (~100 input reports/s, a few rumble packets/s), **0 unconfirmed packets** (no buffer backlog), PC→controller delivery latency flat at ~13 ms for the whole session. Then the controller's packets **stop abruptly** (last at 1625.96 s) and the link times out exactly 3 s later (0x08). No gradual degradation, no overload: a sudden total loss of the radio link |
- **Leading suspect (research 2026-11-28): the rtw89 Wi-Fi/Bluetooth coexistence code in kernel 7.3.**
  - About 40 coex commits first shipped in v7.3. One of them changed `_update_bt_scbd()`, which reads the Bluetooth status from the chip:
    - **6.18, 7.1, 7.2:** read the hardware register (`_read_scbd()`).
    - **7.3 and 7.3.6:** use only a cached value (`bt->scbd_c2h`). That cache is zeroed whenever Bluetooth restarts and is only refilled by firmware events.
    - **upstream master:** reads hardware again for non-event paths (fix "coex: fix BT scoreboard update for non-C2H paths"; not in 7.3.6).
    - Verified in the downloaded sources.
  - Effect: at a Wi-Fi start (every idle-scan wake-up, or rfkill unblock) coex can believe Bluetooth is off and give the radio to Wi-Fi only, starving Bluetooth for seconds. That's the same pattern as a public SteamOS report (#2530: Realtek combo, same controller 045E:0B13, same 7.5 ms / 3 s link, drops every 2–20 min).
  - **The reference PC has only ever run 7.3** (installed 2026-11-22), so an older kernel was never compared.
  - Not explained by this alone: drops with the Wi-Fi radio rfkilled.
  - Also found:
    - The Bluetooth firmware 0x048AD230 (2023) is the newest; the only older blob has known bugs.
    - Steam can't open the controller's hidraw here, so Steam Input isn't involved.
    - The controller overrides our `[LE]` timing with its own 7.5 ms / 3 s.
    - Per `rtw8851b.c`, RFE type 2 means two antennas (Bluetooth has its own path), not a shared one.
- **Test plan (one change per session, 1–2 h, count drops with `journalctl -k -b | grep -c "input: Xbox Wireless Controller"`; baseline ≈ 3–4/h):**
  1. **Boot `linux-cachyos-lts` (6.18)** with the mode switch stopped (`sudo systemctl disable --now xbox-bt-modeswitch`, Wi-Fi radio left at its default). No drops = the 7.3 coex regression: stay on LTS until a kernel with the fix ships, and report it to CachyOS.
  2. Still drops: **blacklist `rtw89_8851be` for one boot** (Ethernet-only PC): `echo "blacklist rtw89_8851be" | sudo tee /etc/modprobe.d/zz-no-rtw89-test.conf`, reboot; revert by deleting the file. Removes all coex code.
  3. **Rumble off** for one session (Steam and in-game). Linux's hid-microsoft sends rumble without throttling (SDL throttles to 50 ms).
  4. Last resort: a non-Realtek USB Bluetooth adapter (CSR, Intel, MediaTek) on an extension, onboard Bluetooth disabled (`echo 0 | sudo tee /sys/bus/usb/devices/6-2/authorized`), or the Xbox Wireless Adapter.
- **Result 2026-11-28 20:50: LTS 6.18.65 (without the 7.3 coex rewrite), mode switch off, default settings: dropped after ~1–2 min.** So the 7.3 regression isn't the (main) cause. What drops on every variant (7.3 and 6.18, Wi-Fi on or off) is the same onboard Realtek RTL8851BU Bluetooth with its 2023 firmware, which hasn't been updated since. This matches the other Realtek reports, which all ended with a non-Realtek radio. **Conclusion: bypass the onboard Bluetooth** (a USB-C cable, a non-Realtek USB adapter, or a controller dongle like the 8BitDo USB Wireless Adapter 2 that appears as a wired controller).
- **Middle ground (implemented 2026-11-28):** the play/connect mode switch above. Wi-Fi off + autosuspend off only while a controller is connected; defaults otherwise. To be confirmed over a few days, including a cold boot via Wake-on-LAN and a fresh pairing.
- **Quick recovery:** `sudo ./revert.sh && sudo nmcli radio wifi on && sudo modprobe -r btusb && sudo modprobe btusb && sudo systemctl restart bluetooth`, then pair again. If even that fails: a full power cut (PSU off for 30 s), because Wake-on-LAN keeps the onboard chip powered through shutdowns and reboots.

## If dropouts continue
1. **USB-C data cable** to a **rear** port: zero risk, lowest latency.
2. **Microsoft Xbox Wireless Adapter** (model 1790). It works with the normal console controllers; there's no "PC version". It uses its own radio (it can use 5 GHz) instead of Bluetooth.
   - Linux driver: `xone` (CachyOS: `sudo pacman -S xone-dkms xone-dongle-firmware`).
   - ⚠️ **xone has been unmaintained since July 2026.** Kernel 7.4 is known to break it, and 7.3 is unverified. Keep an LTS kernel installed as a fallback boot entry, and check that xone builds before each kernel upgrade.
   - The controller remembers one Xbox-protocol device (adapter or console) plus one Bluetooth device; double-tap Pair to switch.
3. **Another Bluetooth dongle** is a lottery on Linux. The common Realtek RTL8761B dongles (TP-Link UB500, Asus BT500) have the same "disconnects after a while" reports. Check xpadneo's [dongle list](https://github.com/atar-axis/xpadneo/blob/master/docs/BT_DONGLES.md) before buying.

Sources: [xpadneo troubleshooting](https://github.com/atar-axis/xpadneo/blob/master/docs/TROUBLESHOOTING.md), [xone](https://github.com/dlundqvist/xone), [Xbox Wireless Adapter compatibility](https://www.microsoft.com/en-us/d/xbox-wireless-adapter-for-windows/91dqrb97l130).
