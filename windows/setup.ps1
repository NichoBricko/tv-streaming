# sunshine-on-demand, Windows side (dual boot) - run in an ADMIN PowerShell:
#
#   powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -DryRun      preview, changes nothing
#   powershell -ExecutionPolicy Bypass -File windows\setup.ps1              install / update
#   powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -Uninstall   remove tasks, scripts, firewall rules
#
#   -OutputName "{...}"  the screen to stream (4K-capable); device IDs are listed at the end of a run
#   -Name "..."          name shown in Moonlight (default: "<computer name> (Windows)")
#   -FixBootOrder        let the startup task put Linux first again if Windows moved itself
#
# See docs/windows-handoff.md for what has been tested on a real PC.
param(
    [switch]$DryRun,
    [switch]$Uninstall,
    [string]$Name = "$env:COMPUTERNAME (Windows)",
    [string]$OutputName = '',
    [string]$LinuxLabel = 'Limine',
    [int]$IdleMinutes = 10,
    [switch]$FixBootOrder,
    [switch]$NoRun            # tests: only define the functions
)
$ErrorActionPreference = 'Stop'
$Sunshine = Join-Path "$env:ProgramFiles" 'Sunshine'
$Config = Join-Path $Sunshine 'config'
$Dest = Join-Path "$env:ProgramFiles" 'sunshine-on-demand'   # only admins can write here: one script runs as SYSTEM
$TaskBoot = 'sunshine-on-demand boot'
$TaskIdle = 'sunshine-on-demand idle'
$RuleGroup = 'sunshine-on-demand'
$GameBarLinks = 'ms-gamebar', 'ms-gamebarservices', 'ms-gamingoverlay'

function Say([string]$Text) { Write-Host "== $Text" -ForegroundColor Cyan }
function Info([string]$Text) { Write-Host "   $Text" }
function Warn([string]$Text) { Write-Host "   ! $Text" -ForegroundColor Yellow }
function Invoke-Step([string]$Text, [scriptblock]$Action) {
    if ($DryRun) { Info "[dry-run] $Text" } else { Info $Text; & $Action }
}
function Write-Text([string]$Path, [string]$Text) {          # UTF-8 without BOM, which Sunshine expects
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}
function Backup-File([string]$Path) {
    if (Test-Path $Path) { Copy-Item $Path ('{0}.bak-{1}' -f $Path, (Get-Date -Format 'yyyyMMdd-HHmmss')) }
}

# Replace or add "key = value" lines; other lines stay as they are
function Merge-Conf([string]$Text, [Collections.IDictionary]$Values) {
    $lines = New-Object Collections.Generic.List[string]
    foreach ($l in ($Text -split '\r?\n')) {
        $key = ($l -split '=', 2)[0].Trim()
        if ($l -match '=' -and $Values.Contains($key)) { continue }
        if ($l.Trim()) { $lines.Add($l) }
    }
    foreach ($k in $Values.Keys) { $lines.Add("$k = $($Values[$k])") }
    return ($lines -join "`n") + "`n"
}

# The Steam tile runs sod-steam.ps1 for as long as Big Picture is open (see there why).
# -Plain: without our script, for after an uninstall
function Get-AppsJson([switch]$Plain) {
    $run = "$env:SystemRoot\System32\conhost.exe --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Dest\sod-steam.ps1`""
    $steam = [ordered]@{
        name = 'Steam Big Picture'; cmd = $run
        'prep-cmd' = @([ordered]@{ do = ''; undo = "$run -Close" })
        'auto-detach' = $false; 'wait-all' = $false; 'image-path' = 'steam.png'
    }
    if ($Plain) { $steam = [ordered]@{ name = 'Steam Big Picture'; cmd = 'steam://open/bigpicture'; 'auto-detach' = $true; 'image-path' = 'steam.png' } }
    $apps = @($steam, [ordered]@{ name = 'Back to Linux'; cmd = 'shutdown.exe /r /t 0' })
    return ConvertTo-Json ([ordered]@{ env = @{}; apps = $apps }) -Depth 6
}

# Put the Linux Sunshine's ID and paired clients into this one's state; its web login stays
function Merge-State([string]$Mine, [string]$Theirs) {
    $new = (ConvertFrom-Json $Theirs).root
    if (-not $new.uniqueid -or -not $new.named_devices) { throw 'the copied identity is incomplete' }
    $state = if ("$Mine".Trim()) { ConvertFrom-Json $Mine } else { [pscustomobject]@{} }
    $root = [pscustomobject]@{ uniqueid = $new.uniqueid; named_devices = @($new.named_devices) }
    $state | Add-Member -NotePropertyName root -NotePropertyValue $root -Force
    return ConvertTo-Json $state -Depth 8
}

# Has Sunshine written its screen list since $Since? (setup used to look too early)
function Test-ScreenList([string[]]$Lines, [datetime]$Since) {
    $last = $Lines | Where-Object { $_ -match 'Currently available display devices' } | Select-Object -Last 1
    if ("$last" -notmatch '\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') { return $false }
    return [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) -ge $Since
}

function Use-Esp([scriptblock]$Action) {                     # runs $Action with the EFI partition's drive, e.g. "S:"
    $used = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
    $drive = @('S', 'T', 'U', 'V', 'W', 'X', 'Y') | Where-Object { $used -notcontains $_ } | Select-Object -First 1
    mountvol "${drive}:" /S
    if ($LASTEXITCODE -ne 0) { throw 'could not open the EFI partition' }
    try { & $Action "${drive}:" } finally { mountvol "${drive}:" /D }
}

if ($NoRun) { return }

$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal($me)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Warn 'Run this in an admin PowerShell (right-click Start > Terminal (Admin)).'; exit 1
}

if ($Uninstall) {
    Say 'Removing tasks, scripts and firewall rules'
    foreach ($t in $TaskBoot, $TaskIdle) {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
            Invoke-Step "task '$t'" { Stop-ScheduledTask -TaskName $t; Unregister-ScheduledTask -TaskName $t -Confirm:$false }
        }
    }
    Invoke-Step 'firewall rules' { Get-NetFirewallRule -Group $RuleGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule }
    Invoke-Step $Dest { Remove-Item $Dest, (Join-Path "$env:ProgramData" 'sunshine-on-demand') -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path (Join-Path $Config 'apps.json')) {
        Invoke-Step 'apps.json: Steam tile without our script' {
            Backup-File (Join-Path $Config 'apps.json')
            Write-Text (Join-Path $Config 'apps.json') (Get-AppsJson -Plain)
            Restart-Service SunshineService -ErrorAction SilentlyContinue
        }
    }
    foreach ($s in $GameBarLinks) {
        $k = "HKCU:\Software\Classes\$s"
        if ((Get-ItemProperty "$k\shell\open\command" -ErrorAction SilentlyContinue).'(default)' -like '*\systray.exe') { Invoke-Step "Game Bar links: $s" { Remove-Item $k -Recurse -Force } }
    }
    Info 'Kept: Sunshine and its settings, network card, Fast Startup, clock and sleep settings.'
    Warn 'With our firewall rules gone the TV can no longer reach Sunshine; reinstall Sunshine to get its own rules back.'
    return
}

Say 'Sunshine'
if (Test-Path (Join-Path $Sunshine 'sunshine.exe')) { Info 'already installed' }
else {
    Invoke-Step 'install with winget' {
        winget install --id LizardByte.Sunshine -e --accept-source-agreements --accept-package-agreements
        if (-not (Test-Path (Join-Path $Sunshine 'sunshine.exe'))) { throw 'Sunshine was not installed' }
    }
}
if (-not $DryRun) { Stop-Service SunshineService -ErrorAction SilentlyContinue }

Say 'Identity: same PC in Moonlight as Linux'
Use-Esp {
    param($drive)
    $src = "$drive\EFI\sunshine-on-demand\identity"
    if (-not (Test-Path "$src\cakey.pem")) {
        Info 'nothing to import (first time: run "./setup.sh windows-identity" in Linux)'; return
    }
    Invoke-Step 'import ID, pairing and key from Linux, then delete the copy' {
        $state = Join-Path $Config 'sunshine_state.json'
        $mine = if (Test-Path $state) { [IO.File]::ReadAllText($state) } else { '' }
        $merged = Merge-State $mine ([IO.File]::ReadAllText("$src\sunshine_state.json"))
        $cred = Join-Path $Config 'credentials'
        New-Item -ItemType Directory -Force -Path $cred | Out-Null
        foreach ($f in 'cacert.pem', 'cakey.pem') { Copy-Item "$src\$f" (Join-Path $cred $f) -Force }
        Write-Text $state $merged
        Remove-Item $src -Recurse -Force
    }
}

Say 'Sunshine settings and tiles'
$values = [ordered]@{
    sunshine_name = $Name
    keyboard = 'disabled'; mouse = 'disabled'; controller = 'disabled'      # the controller is paired to the PC
    lan_encryption_mode = '2'; wan_encryption_mode = '2'
    origin_web_ui_allowed = 'pc'
    dd_config_revert_on_disconnect = 'enabled'                              # screens back as soon as the TV is gone
}
if ($OutputName) {
    $values.output_name = $OutputName
    $values.dd_configuration_option = 'ensure_only_display'
    $values.dd_resolution_option = 'auto'; $values.dd_refresh_rate_option = 'auto'
}
Invoke-Step "sunshine.conf: $(($values.Keys | ForEach-Object { "$_=$($values[$_])" }) -join ', ')" {
    $f = Join-Path $Config 'sunshine.conf'
    Backup-File $f
    $old = if (Test-Path $f) { [IO.File]::ReadAllText($f) } else { '' }
    Write-Text $f (Merge-Conf $old $values)
}
Invoke-Step 'apps.json: Steam Big Picture, Back to Linux' {
    $f = Join-Path $Config 'apps.json'
    Backup-File $f
    Write-Text $f (Get-AppsJson)
}

Say 'Firewall: local network only'
foreach ($p in Get-NetConnectionProfile) {
    if ($p.NetworkCategory -eq 'Public') { Warn "network '$($p.Name)' is set to Public; mark it as Private in Settings > Network, or the TV is blocked" }
}
Invoke-Step 'replace the open Sunshine rules' {
    Get-NetFirewallRule -DisplayName 'Sunshine' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Get-NetFirewallRule -Group $RuleGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    $common = @{ Group = $RuleGroup; Direction = 'Inbound'; RemoteAddress = 'LocalSubnet'; Profile = 'Private'; Action = 'Allow' }
    New-NetFirewallRule @common -DisplayName 'Sunshine LAN (TCP)' -Protocol TCP -LocalPort 47984, 47989, 48010 | Out-Null
    New-NetFirewallRule @common -DisplayName 'Sunshine LAN (UDP)' -Protocol UDP -LocalPort 47998-48000 | Out-Null
}

Say 'Wake-on-LAN'
Invoke-Step 'Fast Startup off (it breaks Wake after a shutdown)' {
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' HiberbootEnabled 0 -Type DWord
}
foreach ($nic in Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' -and $_.MediaType -eq '802.3' }) {
    # keywords, not display names: those are translated and differ per driver
    foreach ($kw in '*WakeOnMagicPacket', 'S5WakeOnLan') {
        $prop = Get-NetAdapterAdvancedProperty -Name $nic.Name -AllProperties -ErrorAction SilentlyContinue | Where-Object { $_.RegistryKeyword -eq $kw }
        if (-not $prop) { Warn "$($nic.Name): the driver has no '$kw' setting; see: Get-NetAdapterAdvancedProperty -Name '$($nic.Name)'"; continue }
        if ("$($prop.RegistryValue)" -eq '1') { Info "$($nic.Name): $kw already on"; continue }
        Invoke-Step "$($nic.Name): $kw on" { Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $kw -RegistryValue 1 }
    }
    Invoke-Step "$($nic.Name): may wake the PC" { powercfg /deviceenablewake "$($nic.InterfaceDescription)" }
}

Say 'Clock and sleep'
Invoke-Step 'hardware clock in UTC, like Linux' {
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' RealTimeIsUniversal 1 -Type DWord
}
Invoke-Step 'no sign-in after sleep' {
    powercfg /setacvalueindex SCHEME_CURRENT SUB_NONE CONSOLELOCK 0
    powercfg /setactive SCHEME_CURRENT
}

# Without Game Bar, the controller's Xbox button makes Windows ask for an app; that window
# waits for attention and keeps the taskbar on top of the stream
if (-not (Get-AppxPackage -Name Microsoft.XboxGamingOverlay -ErrorAction SilentlyContinue)) {
    Say 'Game Bar is not installed'
    Invoke-Step 'its links do nothing instead of opening a window' {
        if (-not (Test-Path 'HKCU:\Software\Microsoft\GameBar')) { New-Item 'HKCU:\Software\Microsoft\GameBar' -Force | Out-Null }   # -Force would empty an existing key
        Set-ItemProperty 'HKCU:\Software\Microsoft\GameBar' UseNexusForGameBarEnabled 0 -Type DWord
        foreach ($s in $GameBarLinks) {
            $k = "HKCU:\Software\Classes\$s"
            New-Item "$k\shell\open\command" -Force -Value "$env:SystemRoot\System32\systray.exe" | Out-Null
            Set-ItemProperty $k '(default)' "URL:$s"
            Set-ItemProperty $k 'URL Protocol' ''; Set-ItemProperty $k 'NoOpenWith' ''
        }
    }
}

Say 'Background tasks'
Invoke-Step "copy scripts to $Dest" {
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    Copy-Item (Join-Path $PSScriptRoot 'sod-*.ps1') $Dest -Force
}
$ps = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File'
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
$fix = if ($FixBootOrder) { ' -FixBootOrder' } else { '' }
Invoke-Step "'$TaskBoot': at startup, as SYSTEM$fix" {
    $a = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "$ps `"$Dest\sod-boot.ps1`" -LinuxLabel `"$LinuxLabel`"$fix"
    Register-ScheduledTask -TaskName $TaskBoot -Action $a -Trigger (New-ScheduledTaskTrigger -AtStartup) -Settings $settings `
        -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
}
Invoke-Step "'$TaskIdle': hidden, at sign-in of $($me.Name)" {
    $a = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless powershell.exe $ps `"$Dest\sod-idle.ps1`" -IdleMinutes $IdleMinutes"
    $t = New-ScheduledTaskTrigger -AtLogOn -User $me.Name
    $t.Delay = 'PT30S'                                       # after the startup task has read the TV's note
    $p = New-ScheduledTaskPrincipal -UserId $me.Name -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskIdle -Action $a -Trigger $t -Principal $p -Settings $settings -Force | Out-Null
}

$log = Join-Path $Config 'sunshine.log'
if (-not $DryRun) {
    $since = (Get-Date).AddSeconds(-1)
    Start-Service SunshineService
    for ($i = 0; $i -lt 40 -and -not (Test-ScreenList @(Get-Content $log -ErrorAction SilentlyContinue) $since); $i++) { Start-Sleep -Seconds 1 }
    Start-Sleep -Seconds 2                                   # the list itself follows right after its title
}
Say 'Screens Sunshine can stream'
if (Test-Path $log) { Select-String -Path $log -Pattern 'Currently available display devices' -Context 0, 60 | Select-Object -Last 1 | ForEach-Object { $_.Context.PostContext } | Where-Object { $_ -match 'device_id|display_name|friendly_name|primary' } | ForEach-Object { Info $_.Trim() } }
$conf = Join-Path $Config 'sunshine.conf'
if (-not $OutputName -and -not ((Test-Path $conf) -and (Select-String -Path $conf -Pattern '^\s*output_name\s*=\s*\S' -Quiet))) { Warn 'no screen chosen yet: run again with -OutputName "<device_id of the 4K-capable screen>"' }
Say 'Done. Boot order as Windows sees it: bcdedit /enum firmware'
