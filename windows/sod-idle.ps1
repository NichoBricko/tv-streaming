# sod-idle.ps1 - hidden, from sign-in until shutdown (task "sunshine-on-demand idle")
#
# Only when the TV started Windows (sod-boot.ps1): once no TV has been connected and
# nobody has used the keyboard or mouse for IdleMinutes,
#   - no Steam game open: shut down, so the next Wake starts Linux
#   - Steam game open:    sleep, so the next Wake returns to the game
# One long-running process on purpose: a task that starts every minute can flash a
# window and pull a game out of full screen.
param(
    [int]$IdleMinutes = 10,
    [string]$SunshineLog = "$env:ProgramFiles\Sunshine\config\sunshine.log",
    [switch]$DryRun,          # log what would happen, do nothing
    [switch]$NoRun            # tests: only define the functions
)
$ErrorActionPreference = 'Stop'
$StateDir = Join-Path "$env:ProgramData" 'sunshine-on-demand'

function Write-Log([string]$Text) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Output $line
    Add-Content -Path (Join-Path $StateDir 'idle.log') -Value $line -Encoding ASCII
}

# "Process terminated": the app ended by itself, which ends the stream without a
# "CLIENT DISCONNECTED"
$StreamEvents = 'CLIENT (CONNECTED|DISCONNECTED)|Process terminated'

# Last connect/disconnect in Sunshine's log -> Connected, Time ($null if there is none)
function Get-StreamState([string[]]$Lines) {
    $last = $Lines | Where-Object { $_ -match $StreamEvents } | Select-Object -Last 1
    $time = $null
    if ("$last" -match '\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') {
        $time = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    }
    return [pscustomobject]@{ Connected = ("$last" -match 'CLIENT CONNECTED'); Time = $time }
}

# -> none | sleep | shutdown
function Get-IdleAction([bool]$Connected, [datetime]$Now, [datetime[]]$Activity, [bool]$GameRunning, [int]$Minutes) {
    if ($Connected) { return 'none' }
    $latest = $Activity | Sort-Object | Select-Object -Last 1
    if (($Now - $latest).TotalMinutes -lt $Minutes) { return 'none' }
    if ($GameRunning) { return 'sleep' }
    return 'shutdown'
}

if ($NoRun) { return }

if (-not (Test-Path (Join-Path $StateDir 'tv-boot'))) { return }   # started by hand: never switch off

Add-Type -AssemblyName System.Windows.Forms
Add-Type -Namespace Sod -Name Win -MemberDefinition @'
[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO i);
[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint GetTickCount();
public static uint IdleMs() {
    LASTINPUTINFO i = new LASTINPUTINFO(); i.cbSize = 8;
    if (!GetLastInputInfo(ref i)) return 0;
    return unchecked(GetTickCount() - i.dwTime);
}
'@

Write-Log "watching: $IdleMinutes idle minutes, then shutdown (sleep if a Steam game is open)"
$floor = Get-Date                                  # sign-in, or the last resume from sleep
$previous = $floor
while ($true) {
    Start-Sleep -Seconds 30
    $now = Get-Date
    if (($now - $previous).TotalSeconds -gt 120) { $floor = $now; Write-Log 'woke from sleep; counting again' }
    $previous = $now
    try {
        $lines = @()
        if (Test-Path $SunshineLog) { $lines = @(Select-String -Path $SunshineLog -Pattern $StreamEvents | ForEach-Object { $_.Line }) }
        $stream = Get-StreamState $lines
        $activity = @($floor, $now.AddMilliseconds(-[double][Sod.Win]::IdleMs()))
        if ($stream.Time) { $activity += $stream.Time }
        $steam = Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
        $game = [bool]($steam -and $steam.RunningAppID)
        $action = Get-IdleAction $stream.Connected $now $activity $game $IdleMinutes
    } catch { Write-Log "check failed: $_"; continue }
    if ($action -eq 'none') { continue }

    Write-Log "idle for $IdleMinutes minutes: $action$(if ($DryRun) { ' (dry run)' })"
    $floor = Get-Date                              # if it's blocked, wait a full round before trying again
    if ($DryRun) { continue }
    if ($action -eq 'sleep') {
        [void][System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false)
    } else {
        shutdown.exe /s /t 0                       # no /f: an app with unsaved work can still stop it
    }
}
