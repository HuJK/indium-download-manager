# Takes the files out of a merge module (Windows Installer), which no program of the system's does: unmerge.ps1 MODULE.msm FOLDER
# Swift's libraries for another CPU come as one with the toolchain (setup.ps1).
param([Parameter(Mandatory)] [string] $Module, [Parameter(Mandatory)] [string] $Folder)
$ErrorActionPreference = 'Stop'
Add-Type @'
using System; using System.Collections.Generic; using System.IO; using System.Runtime.InteropServices; using System.Text;
public static class Msi {
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabase(string path, IntPtr mode, out uint database);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenView(uint database, string query, out uint view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(uint view, uint record);
    [DllImport("msi.dll")] static extern uint MsiViewFetch(uint view, out uint record);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordGetString(uint record, uint field, StringBuilder text, ref uint size);
    [DllImport("msi.dll")] static extern uint MsiRecordReadStream(uint record, uint field, byte[] data, ref uint size);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(uint handle);
    static void Check(uint error) { if (error != 0) throw new Exception("Windows Installer: " + error); }
    public static Dictionary<string, string> Take(string path, string cabinet) {
        uint database, view, record; var names = new Dictionary<string, string>();
        Check(MsiOpenDatabase(path, IntPtr.Zero, out database));
        Check(MsiDatabaseOpenView(database, "SELECT `File`, `FileName` FROM `File`", out view)); Check(MsiViewExecute(view, 0));
        while (MsiViewFetch(view, out record) == 0) {
            var one = new string[2];
            for (uint i = 0; i < 2; i++) { uint size = 600; var text = new StringBuilder((int) size); Check(MsiRecordGetString(record, i + 1, text, ref size)); one[i] = text.ToString(); }
            names[one[0]] = one[1].Substring(one[1].IndexOf('|') + 1); // SHORT~1.DLL|the long name
            MsiCloseHandle(record);
        }
        MsiCloseHandle(view);
        Check(MsiDatabaseOpenView(database, "SELECT `Data` FROM `_Streams` WHERE `Name` = 'MergeModule.CABinet'", out view)); Check(MsiViewExecute(view, 0)); Check(MsiViewFetch(view, out record));
        using (var file = File.Create(cabinet)) for (var data = new byte[1 << 16]; ;) { uint size = (uint) data.Length; Check(MsiRecordReadStream(record, 1, data, ref size)); if (size == 0) break; file.Write(data, 0, (int) size); }
        MsiCloseHandle(record); MsiCloseHandle(view); MsiCloseHandle(database);
        return names;
    }
}
'@
$part = "$Folder.part"
if (Test-Path $part) { Remove-Item -Recurse -Force $part }
New-Item -ItemType Directory $part | Out-Null
$names = [Msi]::Take($Module, "$part\all.cab")
& expand.exe -F:* "$part\all.cab" $part | Out-Null
if ($LASTEXITCODE -ne 0) { throw "expand $LASTEXITCODE" }
Remove-Item "$part\all.cab"
foreach ($file in Get-ChildItem $part -File) { if ($names[$file.Name]) { Move-Item $file.FullName "$part\$($names[$file.Name])" } }
Move-Item $part $Folder
"$($names.Count) files in $Folder"
