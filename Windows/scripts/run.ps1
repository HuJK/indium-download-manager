# Runs the program that build.ps1 and gradle.ps1 built, with a folder of its own for everything (C:\indium\try), and takes pictures of
# its windows into C:\indium\shots:
#   run.ps1 [-For SECONDS] [-Name NAME] [-Fresh] [-Open LINK]
# Over SSH there is no screen: the windows are there, but only what they draw themselves can be seen.
param([int] $For = 12, [string] $Name = 'run', [switch] $Fresh, [string] $Open = '')
. "$PSScriptRoot\env.ps1"
$products = Products "$root\src\Desktop\Core"
$app = "$root\src\Desktop\App\build\app$mark"
$env:INDIUM_JAVA = "$root\jdk$mark"; $env:INDIUM_SCREENS = "$app\lib"; $env:INDIUM_NATIVE = "$app\native"; $env:INDIUM_FILES = "$app\files"; $env:INDIUM_HOME = "$root\try"
$env:Path = "$products;$($ours -join ';');$env:Path"
if ($Fresh -and (Test-Path "$root\try")) { Remove-Item -Recurse -Force "$root\try" }
New-Item -ItemType Directory -Force "$root\shots", "$root\try", "$root\logs" | Out-Null
Add-Type -ReferencedAssemblies System.Drawing @'
using System; using System.Collections.Generic; using System.Drawing; using System.Drawing.Imaging; using System.Runtime.InteropServices; using System.Text;
public static class Shots {
    delegate bool Each(IntPtr window, IntPtr more);
    [DllImport("user32.dll")] static extern bool EnumWindows(Each each, IntPtr more);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint process);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder text, int size);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr a, IntPtr b);
    struct Rect { public int L, T, R, B; }
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenWindowStation(string name, bool inherit, uint access);
    [DllImport("user32.dll", SetLastError = true)] static extern bool SetProcessWindowStation(IntPtr station);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenDesktop(string name, uint flags, bool inherit, uint access);
    [DllImport("user32.dll", SetLastError = true)] static extern bool SetThreadDesktop(IntPtr desktop);
    /// SSH's own desktop paints nothing. What is started after this is on the session's.
    public static string Desk() {
        IntPtr station = OpenWindowStation("WinSta0", true, 0x37F);
        if (station == IntPtr.Zero) return "no WinSta0: " + Marshal.GetLastWin32Error();
        if (!SetProcessWindowStation(station)) return "not on WinSta0: " + Marshal.GetLastWin32Error();
        IntPtr desk = OpenDesktop("Default", 0, true, 0x1FF);
        if (desk == IntPtr.Zero) return "no desktop: " + Marshal.GetLastWin32Error();
        return SetThreadDesktop(desk) ? "on WinSta0" : "not on the desktop: " + Marshal.GetLastWin32Error();
    }
    public static List<IntPtr> Of(uint process) {
        var found = new List<IntPtr>();
        EnumWindows((window, more) => { uint p; GetWindowThreadProcessId(window, out p); if (p == process && IsWindowVisible(window)) found.Add(window); return true; }, IntPtr.Zero);
        return found;
    }
    /// Also those nobody sees.
    public static List<string> All(uint process) {
        var found = new List<string>();
        EnumWindows((window, more) => {
            uint p; GetWindowThreadProcessId(window, out p);
            if (p == process) { var name = new StringBuilder(200); GetClassName(window, name, 200); Rect r; GetWindowRect(window, out r); found.Add(name + " " + (r.R - r.L) + "x" + (r.B - r.T) + (IsWindowVisible(window) ? "" : " hidden")); }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    public static string Save(IntPtr window, string file) {
        Rect r; GetWindowRect(window, out r);
        var text = new StringBuilder(200); GetWindowText(window, text, 200);
        int w = r.R - r.L, h = r.B - r.T;
        if (w <= 0 || h <= 0) return text + " has no size";
        using (var picture = new Bitmap(w, h)) {
            bool done;
            using (var g = Graphics.FromImage(picture)) { IntPtr dc = g.GetHdc(); done = PrintWindow(window, dc, 2); g.ReleaseHdc(dc); }
            picture.Save(file, ImageFormat.Png);
            return text + " " + w + "x" + h + " printed: " + done;
        }
    }
}
'@
[Shots]::Desk()
$out = "$root\logs\$Name.out.txt"; $err = "$root\logs\$Name.err.txt"
$words = @{}; if ($Open) { $words.ArgumentList = "`"$Open`"" }
$process = Start-Process "$products\Indium.exe" @words -PassThru -NoNewWindow -RedirectStandardOutput $out -RedirectStandardError $err
$null = $process.Handle
$until = (Get-Date).AddSeconds($For)
while ((Get-Date) -lt $until -and -not $process.HasExited) { Start-Sleep -Milliseconds 200 }
if (-not $process.HasExited) {
    '{0:N0} MB in memory, {1:N0} MB its own, {2:N1} s of work' -f ($process.WorkingSet64 / 1MB), ($process.PrivateMemorySize64 / 1MB), $process.TotalProcessorTime.TotalSeconds
    [Shots]::All($process.Id)
    $i = 0
    foreach ($window in [Shots]::Of($process.Id)) { [Shots]::Save($window, "$root\shots\$Name-$i.png"); $i++ }
    # As the user closes it (WM_CLOSE).
    foreach ($window in [Shots]::Of($process.Id)) { [void] [Shots]::PostMessage($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero) }
    if (-not $process.WaitForExit(8000)) { 'still there after it was closed'; Stop-Process -Id $process.Id -Force }
}
"exit $($process.ExitCode)"
Get-Content $out, $err -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 60
exit 0
