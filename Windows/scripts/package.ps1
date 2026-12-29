# Makes the program that runs by itself, C:\indium\app, and of it what is given out, in C:\indium\packages: an installer
# (../installer/Indium.iss) and the portable version, which keeps all that is its own beside itself: package.ps1 [-ProgramOnly]
# The screens are built before (gradle.ps1 app). For arm64 all of it has that in its name.
param([switch] $ProgramOnly)
. "$PSScriptRoot\env.ps1"
$ErrorActionPreference = 'Continue'
$app = "$root\app$mark"
$screens = "$root\src\Desktop\App\build\app$mark"
$version = [regex]::Match([IO.File]::ReadAllText("$root\src\project.yml"), 'MARKETING_VERSION: "(.*)"').Groups[1].Value
if (-not $version) { 'project.yml has no version'; exit 1 }
if (-not (Test-Path "$screens\lib")) { 'the screens are not built'; exit 1 }

# The program, with its icon and without a black window.
Set-Location "$root\src\Desktop\Core"
$numbers = (@($version.Split('.')) + '0', '0', '0' | Select-Object -First 4) -join ','
[IO.File]::WriteAllText("$root\tmp\indium_version.h", "#define VERSION_NUMBERS $numbers`r`n#define VERSION_TEXT `"$version`"`r`n")
& rc.exe /nologo /i "$root\tmp" /fo "$root\tmp\Indium$mark.res" Windows\Indium.rc
if ($LASTEXITCODE -ne 0) { exit 1 }
# It is a library here: Indium.exe is a small program that needs nothing of Microsoft's, and sees that the rest has it (../starter/Indium.c).
$link = @('-Xlinker', '/DLL', '-Xlinker', '/ENTRY:_DllMainCRTStartup', '-Xlinker', '/EXPORT:main', '-Xlinker', '/MANIFEST:NO')
# (Swift also links what runs here, a package's description: without this each is linked with its own.)
if ($cpu -ne 'x64') { Remove-Item env:LIB }
& swift.exe build -c release --product Indium @swiftpm @link 2>&1 | ForEach-Object { "$_" } | Out-File "$root\logs\package$mark.txt" -Encoding utf8
if ($LASTEXITCODE -ne 0) { Get-Content "$root\logs\package$mark.txt" | Select-String 'error' | Select-Object -First 20 | ForEach-Object { "$_" }; exit 1 }
$products = Products "$root\src\Desktop\Core" 'Release'

if (Test-Path $app) { Remove-Item -Recurse -Force $app }
New-Item -ItemType Directory "$app\app" | Out-Null
Copy-Item "$products\Indium.exe" "$app\indium_app.dll"
& clang.exe "--target=$arch-unknown-windows-msvc" -std=gnu17 -O2 -Wall -Wextra -Werror -ffreestanding -fno-builtin -fno-stack-protector -Wframe-larger-than=4000 -nostdlib -fuse-ld=lld `
    "$root\src\Windows\starter\Indium.c" "$root\tmp\Indium$mark.res" -o "$app\Indium.exe" '-Wl,/ENTRY:begin,/SUBSYSTEM:WINDOWS,/MANIFEST:NO,/NODEFAULTLIB' -lkernel32 -luser32
if ($LASTEXITCODE -ne 0) { 'the starter was not made'; exit 1 }
# What the packages have beside their code (`Bundle.module`): it ends the program when one is missing.
Copy-Item -Recurse "$products\*.bundle" $app
Copy-Item -Recurse "$screens\lib", "$screens\native", "$screens\files" "$app\app"

# The libraries it needs, and those they need, from Swift and from ours; the rest is the system's. Not Microsoft's runtime, which no package has.
$places = @($products, $runtimes) + $ours
$microsofts = 'vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll'
$todo = New-Object System.Collections.Queue; $todo.Enqueue("$app\indium_app.dll")
$seen = @{}
while ($todo.Count) {
    foreach ($line in & dumpbin.exe /nologo /dependents $todo.Dequeue()) {
        $name = $line.Trim()
        if ($name -notmatch '^[^ ]+\.dll$' -or $seen[$name]) { continue }
        $seen[$name] = $true
        if ($name -in $microsofts) { continue }
        # Others of it the starter does not fetch.
        if ($name -match '^(vcruntime|msvcp|vccorlib|concrt|vcomp)\d') { "$name is needed, which nobody brings"; exit 1 }
        $from = $places | ForEach-Object { "$_\$name" } | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($from) { Copy-Item $from $app; $todo.Enqueue($from) }
    }
}

# (Where one is not there when the program is built, it is built without what it is for.)
$missing = 'indiumtorrent', 'indiumed2k', 'indiumtls', 'indiumffmpeg', 'indium_media', 'indium_linux', 'indium_wasm' | Where-Object { -not (Test-Path "$app\$_.dll") }
if ($missing) { "it was built without $($missing -join ', ')"; exit 1 }

# It asks for this one by itself.
Copy-Item "$root\src\Packages\DMWebView2\Binaries\windows-$cpu\WebView2Loader.dll" $app

# Java, as little of it as the screens use. (For arm64 it is put together of that one's parts: setup.ps1.)
$parts = if ($cpu -eq 'x64') { @() } else { '--module-path', "$root\jdk-$cpu\jmods" }
& "$root\jdk\bin\jlink.exe" @parts --add-modules java.base,java.desktop,java.logging,java.management,java.prefs,jdk.unsupported --strip-debug --no-header-files --no-man-pages --compress zip-6 --output "$app\runtime"
if ($LASTEXITCODE -ne 0) { exit 1 }
# Its license wants to be told where the source of exactly this build is. (Microsoft's names only the commit.)
$java = @{}
Get-Content "$root\jdk$(if ($cpu -ne 'x64') { "-$cpu" })\release" | ForEach-Object { if ($_ -match '^(\w+)="(.*)"$') { $java[$matches[1]] = $matches[2] } }
$source = if ($java.SOURCE_REPO) { $java.SOURCE_REPO -replace '\.git$' } elseif ($java.IMPLEMENTOR -eq 'Microsoft') { 'https://github.com/microsoft/openjdk-jdk25u' }
if (-not $source -or $java.SOURCE -notmatch '^\.:git:([0-9a-f]{12,40})$') { 'it is not known where the source of Java is'; exit 1 }
[IO.File]::WriteAllText("$app\app\files\Licenses\openjdk.txt", "OpenJDK $($java.JAVA_RUNTIME_VERSION), built by $($java.IMPLEMENTOR) ($($java.IMPLEMENTOR_VERSION)) of this source:`n$source/tree/$($matches[1])`n`nOnly the modules that Indium uses are here (jlink). The notices of what is in them are in runtime\legal beside Indium.exe.`n`n" + [IO.File]::ReadAllText("$app\runtime\legal\java.base\LICENSE"))
# Its own programs are not needed; nor Microsoft's runtime, which is loaded already, and what Windows has had itself since 10.
Get-ChildItem "$app\runtime\bin\*" -Include *.exe, ucrtbase.dll, api-ms-win-*.dll, vcruntime140*.dll, msvcp140*.dll | Remove-Item
$left = Get-ChildItem $app -Recurse -Include vcruntime*.dll, msvcp*.dll, ucrtbase.dll, concrt*.dll
if ($left) { "Microsoft's runtime is in it: $($left.FullName -join ', ')"; exit 1 }

function Size([string] $path) { '{0,7:N1} MB  {1}' -f ((Get-ChildItem $path -Recurse -File | Measure-Object Length -Sum).Sum / 1MB), $path.Replace("$app", 'app') }
Size "$app\app\lib"; Size "$app\app\files"; Size "$app\runtime"; Size $app
Get-ChildItem $app -File | Sort-Object Length -Descending | Select-Object -First 12 | ForEach-Object { '{0,7:N1} MB  {1}' -f ($_.Length / 1MB), $_.Name }
if ($ProgramOnly) { exit 0 }

$packages = "$root\packages"; $name = "Indium-$version-windows-$cpu"
New-Item -ItemType Directory -Force $packages | Out-Null
Remove-Item "$packages\$name-*" -ErrorAction SilentlyContinue
& "$root\inno\ISCC.exe" /Qp "/DVersion=$version" "/DCpu=$cpu" "/DProgram=$app" "/DOut=$packages" "$root\src\Windows\installer\Indium.iss"
if ($LASTEXITCODE -ne 0) { 'the installer was not made'; exit 1 }
# (The folder in the archive is the program's name.)
$as = "$root\tmp\portable$mark"
if (Test-Path $as) { Remove-Item -Recurse -Force $as }
New-Item -ItemType Directory $as | Out-Null
Move-Item $app "$as\Indium"
try {
    [IO.File]::WriteAllText("$as\Indium\app\portable", '')
    & tar.exe -a -cf "$packages\$name-portable.zip" -C $as Indium
    if ($LASTEXITCODE -ne 0) { 'the portable version was not made'; exit 1 }
} finally {
    Remove-Item "$as\Indium\app\portable" -ErrorAction SilentlyContinue
    Move-Item "$as\Indium" $app
}
Get-ChildItem "$packages\$name-*" | ForEach-Object { '{0:N1} MB  {1}  {2}' -f ($_.Length / 1MB), $_.Name, (Get-FileHash $_.FullName).Hash.ToLower() }
exit 0
