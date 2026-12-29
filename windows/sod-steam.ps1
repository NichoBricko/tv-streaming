# sod-steam.ps1 - the "Steam Big Picture" tile; Sunshine runs it for as long as the stream lasts
#
# (no option)  open Big Picture and stay until it's closed or Steam exits. Sunshine then
#              ends the stream and puts the screens back. While a game runs, it stays.
#              It also keeps the mouse cursor out of the picture: starting a game can bring it
#              back. Windows can't hide it for all programs, so it's parked at the screen's edge.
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

# $Pushed: how often it was moved away right after we parked it. A game that keeps the cursor
# in place would otherwise see a mouse movement every time.
function Test-ParkCursor([bool]$Showing, [bool]$Parked, [double]$IdleSeconds, [int]$Pushed, [bool]$Streaming) {
    return ($Streaming -and $Showing -and -not $Parked -and $IdleSeconds -ge 3 -and $Pushed -lt 2)
}

# No line at all counts as streaming: Sunshine starts us just before the TV connects
function Test-StreamOn([string[]]$Lines) {
    $last = $Lines | Where-Object { $_ -match 'CLIENT (CONNECTED|DISCONNECTED)' } | Select-Object -Last 1
    return ("$last" -notmatch 'CLIENT DISCONNECTED')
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
    public struct POINT { public int X, Y; }
    public struct CURSORINFO { public int Size, Flags; public IntPtr Cursor; public POINT Pos; }
    public struct LASTINPUTINFO { public uint Size, Time; }
    [DllImport("user32.dll")] static extern bool GetCursorInfo(ref CURSORINFO c);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO i);
    [DllImport("kernel32.dll")] static extern uint GetTickCount();
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] static extern IntPtr LoadCursor(IntPtr h, int id);
    [DllImport("user32.dll")] static extern IntPtr CopyIcon(IntPtr h);
    [DllImport("user32.dll")] static extern bool SetSystemCursor(IntPtr h, uint id);
    [DllImport("user32.dll")] static extern bool SystemParametersInfo(uint a, uint b, IntPtr c, uint d);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    public static CURSORINFO Cursor() { var c = new CURSORINFO(); c.Size = Marshal.SizeOf(typeof(CURSORINFO)); GetCursorInfo(ref c); return c; }
    // right edge, just above the bottom: the lowest pixels would bring up a hidden taskbar
    // in real pixels, whatever display scaling the screen uses
    [DllImport("user32.dll")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr c);
    static POINT Spot() { SetThreadDpiAwarenessContext(new IntPtr(-4)); var p = new POINT(); p.X = GetSystemMetrics(0) - 1; p.Y = GetSystemMetrics(1) - 12; return p; }
    public static bool Parked() { var s = Spot(); var p = Cursor().Pos; return Math.Abs(p.X - s.X) <= 2 && Math.Abs(p.Y - s.Y) <= 2; }
    public static void Park() { var s = Spot(); SetCursorPos(s.X, s.Y); }
    public static int Screens() { return GetSystemMetrics(80); }
    public static double IdleSeconds() { var i = new LASTINPUTINFO(); i.Size = 8; if (!GetLastInputInfo(ref i)) return 0; return unchecked(GetTickCount() - i.Time) / 1000.0; }
    // the loading circle is centred on its spot, so a quarter of it would stay in view: use the arrow
    public static void PlainBusy() { SetSystemCursor(CopyIcon(LoadCursor(IntPtr.Zero, 32512)), 32514); }
    public static void NormalCursors() { SystemParametersInfo(0x57, 0, IntPtr.Zero, 0); }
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

$script:pushed = 0; $script:justParked = $false; $script:front = [IntPtr]::Zero; $script:reparked = 0
function Update-Cursor([int]$Screens) {
    $now = [SodWindows]::GetForegroundWindow()
    if ($now -ne $script:front) { $script:front = $now; $script:pushed = 0; $script:justParked = $false }
    $parked = [SodWindows]::Parked(); $idle = [SodWindows]::IdleSeconds()
    if ($script:justParked -and -not $parked -and $idle -ge 3) { $script:pushed++ }
    $script:justParked = $false
    # not when the TV is gone but the stream wasn't quit: someone may be using the PC again
    if (-not (Test-ParkCursor ([SodWindows]::Cursor().Flags -band 1) $parked $idle $script:pushed ([SodWindows]::Screens() -eq $Screens))) { return }
    $log = Join-Path "$env:ProgramFiles" 'Sunshine\config\sunshine.log'
    if (-not (Test-StreamOn @(Select-String -Path $log -Pattern 'CLIENT ' -ErrorAction SilentlyContinue | ForEach-Object { $_.Line }))) { return }
    [SodWindows]::Park(); $script:justParked = $true
    if (++$script:reparked -le 20) { Write-Log 'cursor came back: parked it again' }
}

if ($Close) {
    [SodWindows]::NormalCursors()
    if ((Test-Steam) -and (Test-Window)) { Start-Process 'steam://close/bigpicture'; Write-Log 'stream over: closed Big Picture' }
    else { Write-Log 'stream over: Big Picture was already closed' }
    return
}

$screens = [SodWindows]::Screens()
try { [SodWindows]::PlainBusy(); [SodWindows]::Park() } catch { Write-Log "cursor not parked: $_" }   # no reason to end the stream

if (Test-Steam) { Start-Process 'steam://open/bigpicture'; Write-Log 'opened Big Picture' }
else {
    # through Explorer: a Steam started from here would be Sunshine's child and die with the stream
    Start-Process explorer.exe 'steam://open/bigpicture'; Write-Log 'starting Steam in Big Picture'
    for ($i = 0; $i -lt 60 -and -not (Test-Steam); $i++) { Start-Sleep -Seconds 1 }
}

$seen = $false; $over = 0; $polls = 0
while ($over -lt 3) {                                     # 3 checks in a row: windows may be swapped for a moment
    foreach ($i in 1..4) { Start-Sleep -Milliseconds 500; try { Update-Cursor $screens } catch { } }
    $polls++
    try {
        $steam = Test-Steam; $window = Test-Window
        if ($window -and -not $seen) { $seen = $true; Write-Log 'Big Picture is open' }
        if (-not $seen -and $polls -eq 60) { Write-Log 'no Big Picture window found; only watching whether Steam runs' }
        if (Test-SessionOver $steam $seen $window (Test-Game)) { $over++ } else { $over = 0 }
    } catch { $over = 0; Write-Log "check failed: $_" }
}
[SodWindows]::NormalCursors()
Write-Log $(if ($steam) { 'Big Picture was closed: ending the stream' } else { 'Steam was exited: ending the stream' })
