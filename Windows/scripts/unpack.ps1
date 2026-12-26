# The other end of sync.sh.
$ErrorActionPreference = 'Stop'
$src = 'C:\indium\src'
$wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
[IO.File]::ReadAllLines('C:\indium\files.txt') | ForEach-Object { [void] $wanted.Add("$src\" + $_.Replace('/', '\')) }
# Build output is not the source's.
$folders = New-Object System.Collections.Stack
$folders.Push($src)
while ($folders.Count) {
    $folder = $folders.Pop()
    foreach ($sub in [IO.Directory]::GetDirectories($folder)) { if ((Split-Path $sub -Leaf) -notin '.build', '.gradle', 'build' -and -not ([IO.File]::GetAttributes($sub) -band 'ReparsePoint')) { $folders.Push($sub) } }
    foreach ($file in [IO.Directory]::GetFiles($folder)) { if (-not $wanted.Contains($file)) { "gone: $file"; [IO.File]::Delete($file) } }
}
& tar.exe -xf C:\indium\src.tar -C $src
if ($LASTEXITCODE -ne 0) { throw "tar $LASTEXITCODE" }
# The app's shared part, which is a link in git.
$link = "$src\Desktop\Core\Sources\Indium\DMApp"
if (-not (Test-Path $link)) { New-Item -ItemType Junction $link -Target "$src\Packages\DMApp\Sources\DMApp" | Out-Null }
"$($wanted.Count) files"
