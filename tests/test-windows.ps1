# Tests for the logic in windows/*.ps1. Changes nothing on the PC; runs on Windows
# PowerShell 5.1 and on PowerShell 7 (any system):
#   powershell -ExecutionPolicy Bypass -File tests\test-windows.ps1
$ErrorActionPreference = 'Stop'
if (-not $env:ProgramData) { $env:ProgramData = '/ProgramData'; $env:ProgramFiles = '/ProgramFiles' }   # not on Windows
$win = Join-Path (Split-Path $PSScriptRoot -Parent) 'windows'
$script:pass = 0; $script:fail = 0
function Check([string]$What, $Got, $Want) {
    if ("$Got" -ceq "$Want") { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $What`n    got:  $Got`n    want: $Want" }
}
foreach ($f in Get-ChildItem $win -Filter *.ps1) {
    $err = $null
    [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$err)
    Check "$($f.Name) parses" ($err -join '; ') ''
    Check "$($f.Name) is ASCII (5.1 misreads other text)" ([IO.File]::ReadAllText($f.FullName) -match '[^\x00-\x7F]') $false
}
. (Join-Path $win 'sod-boot.ps1') -NoRun
. (Join-Path $win 'sod-idle.ps1') -NoRun
. (Join-Path $win 'sod-steam.ps1') -NoRun
. (Join-Path $win 'setup.ps1') -NoRun

Check 'fresh note' (Test-FreshNote "1000000`n" 1000060) $true
Check 'old note' (Test-FreshNote '1000000' 1003600) $false
Check 'broken note' (Test-FreshNote 'x' 1000000) $false

$W = '{99999999-0000-0000-0000-000000000001}'; $L = '{99999999-0000-0000-0000-000000000002}'
function Firmware($a, $b) { @"

Firmware Boot Manager
---------------------
identifier              {fwbootmgr}
displayorder            $a
                        $b
timeout                 1

Windows Boot Manager
--------------------
identifier              {bootmgr}
description             Windows Boot Manager

Firmware Application (101fffff)
-------------------------------
identifier              $L
description             Limine

Firmware Application (101fffff)
-------------------------------
identifier              {99999999-0000-0000-0000-000000000003}
description             Limine old
"@ }
$o = Get-FirmwareOrder (Firmware $L '{bootmgr}') 'Limine'
Check 'Linux first' "$($o.First) $($o.Linux)" "$L $L"
$o = Get-FirmwareOrder (Firmware '{bootmgr}' $L) 'Limine'
Check 'Windows first' "$($o.First) $($o.Linux)" "{bootmgr} $L"
$o = Get-FirmwareOrder ((Firmware $L '{bootmgr}') -replace 'identifier', 'identifierare' -replace "`r?`n", "`r`n") 'Limine'
Check 'translated output, Windows line ends' "$($o.First) $($o.Linux)" "$L $L"
Check 'no Linux entry' (Get-FirmwareOrder (Firmware $W '{bootmgr}') 'GRUB').Linux ''

$c = '[2026-12-29 21:00:00.123456]: Info: CLIENT CONNECTED'; $d = '[2026-12-29 21:30:00.123456]: Info: CLIENT DISCONNECTED'
Check 'connected' (Get-StreamState @($d, $c)).Connected $true
$s = Get-StreamState @($c, $d)
Check 'disconnected' $s.Connected $false
Check 'disconnect time' $s.Time.ToString('HH:mm') '21:30'
$e = '[2026-12-29 21:40:00.123]: Info: Process terminated'
$s = Get-StreamState @($c, $e)
Check 'app ended the stream: not connected' $s.Connected $false
Check 'app ended the stream: time' $s.Time.ToString('HH:mm') '21:40'
Check 'watched log lines' ((@($c, $d, $e, 'x') | Where-Object { $_ -match $StreamEvents }).Count) 3
Check 'empty log' (Get-StreamState @()).Connected $false

$now = [datetime]'2026-12-29T22:00:00'
Check 'streaming: never' (Get-IdleAction $true $now @($now.AddHours(-5)) $false 10) 'none'
Check 'idle 9 min' (Get-IdleAction $false $now @($now.AddMinutes(-9)) $false 10) 'none'
Check 'idle 10 min' (Get-IdleAction $false $now @($now.AddMinutes(-10)) $false 10) 'shutdown'
Check 'idle with a game' (Get-IdleAction $false $now @($now.AddMinutes(-10)) $true 10) 'sleep'
Check 'recent keyboard use' (Get-IdleAction $false $now @($now.AddMinutes(-60), $now.AddMinutes(-1)) $false 10) 'none'

$conf = Merge-Conf "keyboard = enabled`r`n# note`r`nfps = 60`r`n" ([ordered]@{ keyboard = 'disabled'; mouse = 'disabled' })
Check 'conf merged' ($conf -replace "`n", '|') '# note|fps = 60|keyboard = disabled|mouse = disabled|'

$apps = (ConvertFrom-Json (Get-AppsJson)).apps
Check 'tiles' (($apps | ForEach-Object { $_.name }) -join '|') 'Steam Big Picture|Back to Linux'
$tile = $apps[0]; $undo = @($tile.'prep-cmd')[0].undo
Check 'Steam tile is watched, so closing Steam ends the stream' ($tile.cmd -match 'conhost\.exe --headless .*sod-steam\.ps1"$') $true
Check 'Steam tile is not detached' "$($tile.'auto-detach') $($tile.'wait-all')" 'False False'
Check 'undo never calls Steam directly (Sunshine would wait for it)' ($undo -match 'sod-steam\.ps1" -Close$' -and $undo -notmatch 'steam://') $true
$plain = (ConvertFrom-Json (Get-AppsJson -Plain)).apps[0]
Check 'after uninstall the tile needs no script' "$($plain.cmd) $(@($plain.'prep-cmd' | Where-Object { $_ }).Count)" 'steam://open/bigpicture 0'

#                                      Steam  seen   window game
Check 'Big Picture open' (Test-SessionOver $true $true $true $false) $false
Check 'Big Picture closed' (Test-SessionOver $true $true $false $false) $true
Check 'closed, but a game runs' (Test-SessionOver $true $true $false $true) $false
Check 'still starting' (Test-SessionOver $true $false $false $false) $false
Check 'Steam exited' (Test-SessionOver $false $true $false $false) $true
Check 'Steam exited, stale game ID' (Test-SessionOver $false $true $false $true) $true

Check 'window: English' (Test-BigPicture 'steamwebhelper' 'Steam Big Picture Mode' $false) $true
Check 'window: Swedish' (Test-BigPicture 'steamwebhelper' 'Steams Big Picture-lage' $false) $true
Check 'window: other language, full screen' (Test-BigPicture 'steamwebhelper' 'x' $true) $true
Check 'window: normal Steam' (Test-BigPicture 'steamwebhelper' 'Steam' $false) $false
Check 'window: another program' (Test-BigPicture 'chrome' 'Big Picture' $true) $false

#                                              showing parked idle s pushed streaming
Check 'cursor: in view, nobody uses the mouse' (Test-ParkCursor $true $false 10 0 $true) $true
Check 'cursor: hidden by the app' (Test-ParkCursor $false $false 10 0 $true) $false
Check 'cursor: already parked' (Test-ParkCursor $true $true 10 0 $true) $false
Check 'cursor: mouse in use' (Test-ParkCursor $true $false 1 0 $true) $false
Check 'cursor: a game keeps moving it back' (Test-ParkCursor $true $false 10 2 $true) $false
Check 'cursor: TV gone, someone may be at the PC' (Test-ParkCursor $true $false 10 0 $false) $false
Check 'stream on' (Test-StreamOn @('x: CLIENT DISCONNECTED', 'x: CLIENT CONNECTED')) $true
Check 'stream off' (Test-StreamOn @('x: CLIENT CONNECTED', 'x: CLIENT DISCONNECTED')) $false
Check 'stream unknown (log not written yet)' (Test-StreamOn @()) $true

$log = @('[2026-12-29 22:00:00.100]: Info: Currently available display devices:', '[2026-12-29 22:10:05.100]: Info: Compiling shaders...')
Check 'screen list from before this start ignored' (Test-ScreenList $log ([datetime]'2026-12-29T22:10:00')) $false
Check 'screen list of this start found' (Test-ScreenList $log ([datetime]'2026-12-29T21:59:00')) $true
Check 'prep-cmd stays a list' ((Get-AppsJson) -match '"prep-cmd":\s*\[') $true

$theirs = '{"root":{"uniqueid":"LINUX","named_devices":[{"name":"TV","cert":"C","uuid":"U","enabled":"true"}]}}'
$m = Merge-State '{"username":"me","password":"p","root":{"uniqueid":"WIN","named_devices":""}}' $theirs
Check 'identity from Linux' (ConvertFrom-Json $m).root.uniqueid 'LINUX'
Check 'web login kept' (ConvertFrom-Json $m).username 'me'
Check 'one paired TV stays a list' ($m -match '"named_devices":\s*\[') $true
Check 'new state file' (ConvertFrom-Json (Merge-State '' $theirs)).root.uniqueid 'LINUX'
$threw = $false; try { [void](Merge-State '' '{"root":{}}') } catch { $threw = $true }
Check 'incomplete identity refused' $threw $true

Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail) { exit 1 }
