# sod-steam.ps1 - the "Steam Big Picture" tile; Sunshine runs it for as long as the stream lasts
#
# (no option)  open Big Picture and stay until it's closed or Steam exits. Sunshine then
#              ends the stream and puts the screens back. While a game runs, it stays.
# -Close       after the stream: close Big Picture if it's still open.
#
# Why not "steam://close/bigpicture" as the undo command: if Steam was exited during the
# stream, that starts Steam again, and Sunshine waits for it to exit before it puts the
# screens back (seen 2026-12-29: the main screen stayed off).
param(
    [switch]$Close,
    [switch]$NoRun            # tests: only define the functions
)
$ErrorActionPreference = 'Stop'
$StateDir = Join-Path "$env:ProgramData" 'sunshine-on-demand'

function Write-Log([string]$Text) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
    Write-Output $line
    try { Add-Content -Path (Join-Path $StateDir 'steam.log') -Value $line -Encoding ASCII } catch { }   # never end a stream over a log
}

# The title is translated, but holds "Big Picture" in most languages; otherwise go by full screen
function Test-BigPicture([string]$Process, [string]$Title, [bool]$FullScreen) {
    return ($Process -eq 'steamwebhelper' -and ($Title -match 'Big Picture' -or ($Title -and $FullScreen)))
}

function Test-SessionOver([bool]$Steam, [bool]$Seen, [bool]$Window, [bool]$Game) {
    if (-not $Steam) { return $true }
    return ($Seen -and -not $Window -and -not $Game)
}

if ($NoRun) { return }

Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices; using System.Text;
public class SodWindow { public uint Pid; public string Title; public bool FullScreen; }
public static class SodWindows {
    public struct RECT { public int L, T, R, B; }
    public struct MONITORINFO { public int Size; public RECT Monitor, Work; public uint Flags; }
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO i);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    public static List<SodWindow> All() {
        var found = new List<SodWindow>();
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            var w = new SodWindow(); GetWindowThreadProcessId(h, out w.Pid);
            var s = new StringBuilder(300); GetWindowText(h, s, 300); w.Title = s.ToString();
            RECT r; var m = new MONITORINFO(); m.Size = Marshal.SizeOf(typeof(MONITORINFO));
            if (GetWindowRect(h, out r) && GetMonitorInfo(MonitorFromWindow(h, 2), ref m))
                w.FullScreen = r.L == m.Monitor.L && r.T == m.Monitor.T && r.R == m.Monitor.R && r.B == m.Monitor.B;
            found.Add(w); return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
[void][SodWindows]::SetProcessDPIAware()

function Test-Steam { return [bool](Get-Process steam -ErrorAction SilentlyContinue) }
function Test-Window {
    $ids = @(Get-Process steamwebhelper -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    foreach ($w in [SodWindows]::All()) {
        if ($ids -contains $w.Pid -and (Test-BigPicture 'steamwebhelper' $w.Title $w.FullScreen)) { return $true }
    }
    return $false
}
function Test-Game {
    $s = Get-ItemProperty 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue
    return [bool]($s -and $s.RunningAppID)
}

if ($Close) {
    if ((Test-Steam) -and (Test-Window)) { Start-Process 'steam://close/bigpicture'; Write-Log 'stream over: closed Big Picture' }
    else { Write-Log 'stream over: Big Picture was already closed' }
    return
}

if (Test-Steam) { Start-Process 'steam://open/bigpicture'; Write-Log 'opened Big Picture' }
else {
    # through Explorer: a Steam started from here would be Sunshine's child and die with the stream
    Start-Process explorer.exe 'steam://open/bigpicture'; Write-Log 'starting Steam in Big Picture'
    for ($i = 0; $i -lt 60 -and -not (Test-Steam); $i++) { Start-Sleep -Seconds 1 }
}

$seen = $false; $over = 0; $polls = 0
while ($over -lt 3) {                                     # 3 checks in a row: windows may be swapped for a moment
    Start-Sleep -Seconds 2
    $polls++
    try {
        $steam = Test-Steam; $window = Test-Window
        if ($window -and -not $seen) { $seen = $true; Write-Log 'Big Picture is open' }
        if (-not $seen -and $polls -eq 60) { Write-Log 'no Big Picture window found; only watching whether Steam runs' }
        if (Test-SessionOver $steam $seen $window (Test-Game)) { $over++ } else { $over = 0 }
    } catch { $over = 0; Write-Log "check failed: $_" }
}
Write-Log $(if ($steam) { 'Big Picture was closed: ending the stream' } else { 'Steam was exited: ending the stream' })
