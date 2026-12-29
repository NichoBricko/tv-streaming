# Handoff: Steam on Windows from the TV (dual boot)

> **Status: in development.** This page holds everything needed to continue the work from Windows: the goal, what was decided and why, what's left, and how to test it. Nothing on the Windows side has been tested yet.

## Start here (in Windows)
1. Install [Git](https://git-scm.com/download/win), [Claude Code](https://claude.com/claude-code) and [Steam](https://store.steampowered.com/about/), and sign in to Steam.
2. Get the project, in PowerShell:
   ```powershell
   git clone https://github.com/NichoBricko/tv-streaming "$HOME\tv-streaming"
   cd "$HOME\tv-streaming"
   claude
   ```
3. Paste this:
   > Read docs/windows-handoff.md and continue the Windows part of this project. Check what is already in place first, without changing anything, then tell me what you found. Give me admin commands to run myself. Work through "Tests, in this order" and record only results we actually see.

## The goal
Anyone can sit at the TV and play a Windows game without touching the PC:
1. Press **Wake** in Moonlight. The PC starts Linux.
2. Pick **Steam on Windows**. The stream closes and the PC restarts into Windows, for that one start only.
3. Open the same PC in Moonlight again and pick **Steam Big Picture**. (Moonlight can't keep a stream alive through a restart.)
4. End the stream: quit it, switch the TV off, or lose the connection. All count the same. 10 minutes after the last TV disconnects, if nobody reconnected or used the PC's keyboard or mouse:
   - no game open: the PC **shuts down**, and the next Wake starts Linux;
   - Steam game open: the PC **sleeps**, and the next Wake returns to the game.

   **Back to Linux** switches without waiting. If Windows was started by hand, it never turns itself off.

## Decisions
| Decision | Why |
|---|---|
| Linux is always the default; Windows is started once with UEFI `BootNext` | A failed Windows start can't leave the PC stuck there |
| One PC entry in Moonlight: Windows reuses the ID, pairing and key of the Linux Sunshine | Simplest for guests, no second PIN. `sunshine_name` differs, so the name shows which system runs |
| The identity files travel over Windows' EFI partition, never through git | The key lets a device pose as this PC |
| The Windows account has no password | Nobody has to sign in at the PC. Trade-off: anyone at the PC can use Windows |
| Linux leaves a "started from the TV" note on Windows' EFI partition | Windows only turns itself off when the TV started it |
| Xbox controller paired in Windows only | Its Bluetooth link is unreliable on this PC under Linux ([details](../extras/xbox-controller-bluetooth/README.md)). A controller with its own USB receiver works in both without re-pairing |

## Findings
**Moonlight TV 1.6.36** (from its source)
- It identifies a PC by Sunshine's `uniqueid`, not its address. With two IDs on one address, the Linux entry could still look online while Windows runs.
- After Wake it polls for 15 s only. If the PC shows as offline, open it again or press Retry.

**Sunshine**
- The identity is `root.uniqueid` and `root.named_devices` in `sunshine_state.json`, plus `credentials/cacert.pem` and `cakey.pem`. On Windows the config folder is normally `C:\Program Files\Sunshine\config`.
- The Windows build ships a working **Steam Big Picture** tile (`steam://open/bigpicture`, undo `steam://close/bigpicture`).
- It logs `CLIENT CONNECTED` / `CLIENT DISCONNECTED` on both systems.
- `dd_configuration_option = ensure_only_display` keeps one screen on (Windows only). `dd_resolution_option = auto` needs **Optimize game settings** in Moonlight; otherwise use `manual` with `dd_manual_resolution = 3840x2160`.
- The service installs program-wide firewall rules that are open to everything. Replace them with local-network rules ([windows.md](windows.md#3-firewall-local-network-only)).
- Its default capture can't show the Windows sign-in screen, so Windows must reach the desktop by itself, also after sleep.

**Windows**
- Microsoft doesn't officially support Wake-on-LAN after a full shutdown ([article](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/wake-on-lan-feature)); it depends on the network driver and BIOS. Wake from sleep is supported.
- Sources disagree on whether a password-less account always skips the sign-in screen. If it doesn't, set up automatic sign-in. Windows turns `AutoAdminLogon` off when no `DefaultPassword` value exists ([article](https://learn.microsoft.com/en-us/troubleshoot/windows-server/user-profiles-and-logon/turn-on-automatic-logon)); whether an empty one is accepted is untested.
- Windows put itself first in the boot order when it was installed, and may do so again. `bcdedit /set {fwbootmgr} ...` is the commonly used way to change it, but the Microsoft pages we read don't document it: look at `bcdedit /enum firmware` first.
- A console window that flashes up (a scheduled task every minute) can pull a game out of full screen. Use one hidden, long-running process.

## To build (`windows/`)
- **`setup.ps1`** (`-DryRun`, `-Uninstall`)
  - install Sunshine; import the identity from the EFI partition, then delete it there
  - tiles: **Steam Big Picture** and **Back to Linux** (`shutdown /r /t 0`); no Desktop tile
  - encryption required, web page local only, keyboard/mouse/controller from the client blocked, firewall limited to the local network
  - stream only the 4K-capable screen
  - Fast Startup off, network card Wake settings on, no sign-in after sleep
  - hardware clock in UTC (`RealTimeIsUniversal`), so both systems agree on the time
- **`sod-boot.ps1`** (at startup, as SYSTEM): read and delete the TV note; put Linux first again if Windows moved itself
- **`sod-idle.ps1`** (hidden, from sign-in): the 10-minute rule above. A running Steam game is `HKCU\Software\Valve\Steam\RunningAppID` other than 0

**If Wake fails after a Windows shutdown** despite the driver and BIOS settings: restart into Linux instead and let Linux power off, since Wake from there is proven.

## Tests, in this order
Fill in the result and date as you go.

| # | Test | Result |
|---|---|---|
| 1 | A cold start of Windows reaches the desktop without a click | |
| 2 | Shut Windows down, then Wake from the TV: Linux starts. **Do this early:** it decides whether the fallback is needed | |
| 3 | Moonlight shows one PC, asks for no new PIN, and shows the right tiles in each system | |
| 4 | Steam Big Picture streams at 4K60 with sound; the screen layout comes back afterwards | |
| 5 | Xbox controller over Bluetooth from the couch for 30+ minutes. Same radio as in Linux, with a weak signal measured there, so dropouts are possible. Then the controller with the USB receiver | |
| 6 | Shutdown after 10 idle minutes; sleep with a game open; Back to Linux | |
| 7 | Windows started by hand never turns itself off | |
| 8 | Someone else does the whole round trip with only the TV remote and a controller | |

## Rules for this repo
- It's **public**. Never commit IP or MAC addresses, e-mail addresses, home-folder paths, `config.env`, `sunshine_state.json` or anything from `credentials/`. The check that blocks this on the Linux clone is a local git hook, so **it doesn't exist in a fresh clone**.
- Update the docs only with results we actually saw.
