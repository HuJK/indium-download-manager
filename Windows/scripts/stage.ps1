# Runs the program without a window (Desktop/App/src/test/kotlin/org/hujk/indium/Stage.kt), with a script in C:\indium\stage.txt; pictures go to
# C:\indium\shots\stage-*.png: stage.ps1 [-Fresh] [-Plugins] [-Share] [-Packaged]
# -Plugins: with those of Desktop/App/src/test/plugins installed.
# -Share: "{magnet}" in the script is a torrent that a program here gives out (bt-seed, of Packages/TorrentKit): a folder with two files
# and two films.
# -Packaged: what package.ps1 made, with nothing from elsewhere but the stage.
param([switch] $Fresh, [switch] $Plugins, [switch] $Share, [switch] $Packaged)
. "$PSScriptRoot\env.ps1"
$products = Products "$root\src\Desktop\Core"
$app = "$root\src\Desktop\App\build"
$env:INDIUM_JAVA = "$root\jdk$mark"; $env:INDIUM_SCREENS = "$app\stage$mark"; $env:INDIUM_NATIVE = "$app\app$mark\native"; $env:INDIUM_FILES = "$app\app$mark\files"; $env:INDIUM_HOME = "$root\try"
$env:INDIUM_MAIN = 'org/hujk/indium/StageKt'; $env:INDIUM_SHOTS = "$root\shots"; $env:INDIUM_SCRIPT = "$root\stage.txt"
$java = "$root\jdk$mark\bin\java.exe"
$env:INDIUM_FILM = "$root\guests\film.mp4"
if ($Packaged) {
    $products = "$root\app$mark"
    Remove-Item env:INDIUM_JAVA, env:INDIUM_NATIVE, env:INDIUM_FILES, env:INDIUM_LIBRARIES
    $env:Path = "$env:SystemRoot\system32;$env:SystemRoot"
} else { $env:Path = "$products;$($ours -join ';');$env:Path" }
if ($Fresh -and (Test-Path "$root\try")) { Remove-Item -Recurse -Force "$root\try" }
New-Item -ItemType Directory -Force "$root\shots", "$root\try", "$root\logs" | Out-Null
if ($Plugins) {
    New-Item -ItemType Directory -Force "$root\try\Support\Plugins\local" | Out-Null
    Copy-Item -Recurse -Force "$root\src\Desktop\App\src\test\plugins\*" "$root\try\Support\Plugins\local"
}
Remove-Item "$root\shots\stage-*.png" -ErrorAction SilentlyContinue
$server = Start-Process $java -ArgumentList '-cp', "$app\stage$mark\*", 'org.hujk.indium.ServeKt' -PassThru -NoNewWindow -RedirectStandardOutput "$root\logs\serve.txt" -RedirectStandardError "$root\logs\serve.err.txt"
Start-Sleep -Milliseconds 1200
$seeder = $null
if ($Share) {
    $shared = "$root\tmp\share\$([char]0x8a66)$([char]0x8a66) Album"
    New-Item -ItemType Directory -Force "$shared\two" | Out-Null
    foreach ($file in "$shared\one.bin", "$shared\two\three.bin") { if (-not (Test-Path $file)) { $bytes = New-Object byte[] (12MB); (New-Object Random 7).NextBytes($bytes); [IO.File]::WriteAllBytes($file, $bytes) } }
    if (Test-Path $env:INDIUM_FILM) { foreach ($name in 'film 1.mp4', 'film 2.mp4') { Copy-Item $env:INDIUM_FILM "$shared\$name" } }
    $path = $env:Path; $env:Path = "$($ours -join ';');$runtimes;$path"
    $seeder = Start-Process "$(Products "$root\src\Packages\TorrentKit")\bt-seed.exe" -ArgumentList "`"$shared`"", '--port', '6899', '--upload-limit', '0' -PassThru -NoNewWindow -RedirectStandardOutput "$root\logs\seed.txt" -RedirectStandardError "$root\logs\seed.err.txt"
    $env:Path = $path
    $magnet = $null
    foreach ($i in 1..60) { Start-Sleep -Milliseconds 250; $magnet = Get-Content "$root\logs\seed.txt" -Encoding UTF8 | Where-Object { $_ -like 'magnet:*' } | Select-Object -First 1; if ($magnet) { break } }
    if (-not $magnet) { 'nothing is given out'; Get-Content "$root\logs\seed.txt", "$root\logs\seed.err.txt" }
    $text = [IO.File]::ReadAllText("$root\stage.txt").Replace('{magnet}', "$magnet")
    [IO.File]::WriteAllText("$root\stage.txt", $text)
}
$process = Start-Process "$products\Indium.exe" -PassThru -NoNewWindow -RedirectStandardOutput "$root\logs\stage.out.txt" -RedirectStandardError "$root\logs\stage.err.txt"
$null = $process.Handle
if (-not $process.WaitForExit(75000)) { 'still there'; Stop-Process -Id $process.Id -Force }
"exit $($process.ExitCode)"
Stop-Process -Id $server.Id -Force
if ($seeder) { Stop-Process -Id $seeder.Id -Force -ErrorAction SilentlyContinue }
Get-Content "$root\logs\serve.txt", "$root\logs\stage.out.txt", "$root\logs\stage.err.txt" -Encoding UTF8 | Select-Object -Last 90
Get-ChildItem "$root\try\Downloads" -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { "$($_.FullName) $($_.Length) $((Get-FileHash $_.FullName).Hash.Substring(0, 12))" }
exit 0
