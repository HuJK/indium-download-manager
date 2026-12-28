# The build machine's end of to-arm64.sh: all that an arm64 machine without any tools runs the tests and the program with becomes
# C:\indium\tmp\arm64.tar: pack-arm64.ps1 [PACKAGE...] ("Desktop" is the program)
param([Parameter(ValueFromRemainingArguments)] [string[]] $Packages)
. "$PSScriptRoot\env.ps1"
# What Swift's, Microsoft's and the tests' own libraries are there for all.
$redist = Get-ChildItem "$root\BuildTools\VC\Redist\MSVC" -Recurse -Directory -Filter 'Microsoft.VC*.CRT' | Where-Object { $_.FullName -match '\\arm64\\' -and $_.FullName -notmatch 'onecore|debug' } | Select-Object -Last 1 -ExpandProperty FullName
Copy-Item "$redist\*.dll" "$root\swift-arm64"
New-Item -ItemType Directory -Force "$root\testing-arm64" | Out-Null
$testing | ForEach-Object { Copy-Item "$_\*.dll" "$root\testing-arm64" }
# The tests make their archives with Python: the one that Swift brought along (x64, which Windows for arm64 runs as well).
if (-not (Test-Path "$root\python\python.exe")) { Copy-Item -Recurse (Get-ChildItem "$swift\Python-*\usr\bin" | Select-Object -Last 1).FullName "$root\python" }
$what = @('python', 'swift-arm64', 'testing-arm64', 'jdk-arm64', 'Vendor/windows-arm64')
foreach ($package in $Packages) {
    $folder = if ($package -eq 'Desktop') { 'src/Desktop/Core' } else { "src/Packages/$package" }
    $what += "$folder/.build/arm64/out/Products/Debug-windows-aarch64"
    if ($package -eq 'Desktop') { $what += 'src/Desktop/App/build/app-arm64', 'src/Desktop/App/build/stage-arm64' }
}
$what = $what | Where-Object { Test-Path "$root\$_" }
# (What the linker leaves beside a program is not needed to run it.)
& tar.exe -cf "$root\tmp\arm64.tar" --exclude '*.lib' --exclude '*.exp' --exclude '*.pdb' --exclude '*.ilk' -C $root @what
if ($LASTEXITCODE -ne 0) { throw "tar $LASTEXITCODE" }
'{0:N0} MB: {1}' -f ((Get-Item "$root\tmp\arm64.tar").Length / 1MB), ($what -join ', ')
