# Makes the program that runs by itself, C:\indium\app, and a zip of it (C:\indium\Indium.zip): package.ps1 [-NoZip]
# The screens are built before (gradle.ps1 app).
param([switch] $NoZip)
. "$PSScriptRoot\env.ps1"
$ErrorActionPreference = 'Continue'
$app = "$root\app"
$screens = "$root\src\Desktop\App\build\app"
if (-not (Test-Path "$screens\lib")) { 'the screens are not built'; exit 1 }

# The program, with its icon and without a black window.
Set-Location "$root\src\Desktop\Core"
& rc.exe /nologo /fo "$root\tmp\Indium.res" Windows\Indium.rc
if ($LASTEXITCODE -ne 0) { exit 1 }
$link = @('-Xlinker', "$root\tmp\Indium.res", '-Xlinker', '/SUBSYSTEM:WINDOWS', '-Xlinker', '/ENTRY:mainCRTStartup', '-Xlinker', '/MANIFEST:NO')
& swift.exe build -c release --product Indium @swiftpm @link 2>&1 | ForEach-Object { "$_" } | Out-File "$root\logs\package.txt" -Encoding utf8
if ($LASTEXITCODE -ne 0) { Get-Content "$root\logs\package.txt" | Select-String 'error' | Select-Object -First 20 | ForEach-Object { "$_" }; exit 1 }
$products = "$root\src\Desktop\Core\.build\out\Products\Release-windows-x86_64"

if (Test-Path $app) { Remove-Item -Recurse -Force $app }
New-Item -ItemType Directory "$app\app" | Out-Null
Copy-Item "$products\Indium.exe" $app
# What the packages have beside their code (`Bundle.module`): it ends the program when one is missing.
Copy-Item -Recurse "$products\*.bundle" $app
Copy-Item -Recurse "$screens\lib", "$screens\files" "$app\app"

# The libraries it needs, and those they need, from Swift, from Microsoft's redistributables and from ours; the rest is the system's.
$redist = Get-ChildItem "$root\BuildTools\VC\Redist\MSVC" -Recurse -Directory -Filter 'Microsoft.VC*.CRT' | Where-Object { $_.FullName -match '\\x64\\' -and $_.FullName -notmatch 'onecore|debug' } | Select-Object -Last 1 -ExpandProperty FullName
$places = @($products, "$runtime\usr\bin", $redist) + $ours
$todo = New-Object System.Collections.Queue; $todo.Enqueue("$app\Indium.exe")
$seen = @{}
while ($todo.Count) {
    foreach ($line in & dumpbin.exe /nologo /dependents $todo.Dequeue()) {
        $name = $line.Trim()
        if ($name -notmatch '^[^ ]+\.dll$' -or $seen[$name]) { continue }
        $seen[$name] = $true
        $from = $places | ForEach-Object { "$_\$name" } | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($from) { Copy-Item $from $app; $todo.Enqueue($from) }
    }
}

# It asks for this one by itself.
Copy-Item "$root\src\Packages\DMWebView2\Binaries\windows-x64\WebView2Loader.dll" $app

# Java, as little of it as the screens use.
& "$root\jdk\bin\jlink.exe" --add-modules java.base,java.desktop,java.logging,java.management,java.prefs,jdk.unsupported --strip-debug --no-header-files --no-man-pages --compress zip-6 --output "$app\runtime"
if ($LASTEXITCODE -ne 0) { exit 1 }
Copy-Item "$app\runtime\legal\java.base\LICENSE" "$app\app\files\Licenses\openjdk.txt"
# Its own programs are not needed.
Get-ChildItem "$app\runtime\bin" -Filter *.exe | Remove-Item

function Size([string] $path) { '{0,7:N1} MB  {1}' -f ((Get-ChildItem $path -Recurse -File | Measure-Object Length -Sum).Sum / 1MB), $path.Replace("$app", 'app') }
Size "$app\app\lib"; Size "$app\app\files"; Size "$app\runtime"; Size $app
Get-ChildItem $app -File | Sort-Object Length -Descending | Select-Object -First 12 | ForEach-Object { '{0,7:N1} MB  {1}' -f ($_.Length / 1MB), $_.Name }
if (-not $NoZip) {
    Remove-Item "$root\Indium.zip" -ErrorAction SilentlyContinue
    & tar.exe -a -cf "$root\Indium.zip" -C $root app
    '{0:N1} MB  Indium.zip' -f ((Get-Item "$root\Indium.zip").Length / 1MB)
}
exit 0
