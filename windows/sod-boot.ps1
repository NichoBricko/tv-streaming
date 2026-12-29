# sod-boot.ps1 - runs as SYSTEM at every Windows start (task "sunshine-on-demand boot")
#
# 1. Did the TV start Windows? Linux leaves EFI\sunshine-on-demand\tv-start (a Unix
#    time) on the EFI partition just before it restarts. A fresh one becomes
#    %ProgramData%\sunshine-on-demand\tv-boot, which sod-idle.ps1 looks for. The
#    note is always deleted, so it counts for one start only.
# 2. Is Linux still first in the firmware's boot order? Logged; only changed with
#    -FixBootOrder (see docs/windows-handoff.md: check "bcdedit /enum firmware" first).
param(
    [string]$LinuxLabel = 'Limine',
    [switch]$FixBootOrder,
    [switch]$NoRun            # tests: only define the functions
)
$ErrorActionPreference = 'Stop'
$StateDir = Join-Path "$env:ProgramData" 'sunshine-on-demand'

function Write-Log([string]$Text) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Output $line
    Add-Content -Path (Join-Path $StateDir 'boot.log') -Value $line -Encoding ASCII
}

# A note counts if it was written in the last 15 minutes (either direction: clocks may differ a little)
function Test-FreshNote([string]$Text, [long]$NowUnix) {
    $t = 0L
    if (-not [long]::TryParse("$Text".Trim(), [ref]$t)) { return $false }
    return [math]::Abs($NowUnix - $t) -le 900
}

# Reads "bcdedit /enum firmware" without relying on its (translated) field names:
# the block holding {fwbootmgr} lists the boot order; the block with a line ending
# in the label is the Linux entry.
function Get-FirmwareOrder([string]$Text, [string]$Label) {
    $id = '\{[0-9a-zA-Z-]+\}'
    $first = $null; $linux = $null
    foreach ($block in ($Text -split '(?:\r?\n[ \t]*){2,}')) {
        $ids = @([regex]::Matches($block, $id) | ForEach-Object { $_.Value })
        if ($ids.Count -eq 0) { continue }
        if ($ids[0] -eq '{fwbootmgr}') { if ($ids.Count -gt 1) { $first = $ids[1] } }
        elseif ($block -match ('(?m)[ \t]' + [regex]::Escape($Label) + '[ \t]*\r?$')) { $linux = $ids[0] }
    }
    return [pscustomobject]@{ First = $first; Linux = $linux }
}

if ($NoRun) { return }

New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
$flag = Join-Path $StateDir 'tv-boot'
Remove-Item $flag -Force -ErrorAction SilentlyContinue

$used = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
$letter = @('S', 'T', 'U', 'V', 'W', 'X', 'Y') | Where-Object { $used -notcontains $_ } | Select-Object -First 1
mountvol "${letter}:" /S
if ($LASTEXITCODE -ne 0) { Write-Log 'could not open the EFI partition' }
else {
    try {
        $note = "${letter}:\EFI\sunshine-on-demand\tv-start"
        if ([IO.File]::Exists($note)) {
            $text = [IO.File]::ReadAllText($note)
            [IO.File]::Delete($note)
            if (Test-FreshNote $text ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) {
                Set-Content -Path $flag -Value $text.Trim() -Encoding ASCII
                Write-Log 'started from the TV'
            } else { Write-Log 'old note from the TV ignored (or the clocks differ: is RealTimeIsUniversal set?)' }
        } else { Write-Log 'started by hand' }
    } finally { mountvol "${letter}:" /D }
}

$order = Get-FirmwareOrder ((bcdedit /enum firmware) -join "`n") $LinuxLabel
if (-not $order.Linux) { Write-Log "no '$LinuxLabel' entry in the firmware" }
elseif ($order.First -eq $order.Linux) { Write-Log 'boot order: Linux is first' }
elseif (-not $FixBootOrder) { Write-Log 'boot order: Linux is NOT first (not changed; -FixBootOrder is off)' }
else {
    bcdedit /set '{fwbootmgr}' displayorder $order.Linux /addfirst | Out-Null
    Write-Log "boot order: put Linux first again (exit code $LASTEXITCODE)"
}
