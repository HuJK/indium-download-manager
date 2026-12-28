# Dot-sourced by the others: the tools setup.ps1 installed, for this process only. Everything they write stays in C:\indium.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = 'C:\indium'
# Which Windows is built for: x64, or arm64 on this x64 machine as well (on-windows.sh passes INDIUM_CPU on). What arm64's is has it in its name.
$cpu = if ($env:INDIUM_CPU) { $env:INDIUM_CPU } else { 'x64' }
if ($cpu -notin 'x64', 'arm64') { throw "INDIUM_CPU: x64 or arm64, not $cpu" }
$arch = @{ x64 = 'x86_64'; arm64 = 'aarch64' }[$cpu]; $mark = @{ x64 = ''; arm64 = '-arm64' }[$cpu]
# (A machine that only runs what another made has none of the tools, and in their place what to-arm64.sh brought.)
$builds = Test-Path "$root\BuildTools"
if ($builds) { foreach ($line in & cmd.exe /c "`"$root\BuildTools\VC\Auxiliary\Build\$(@{ x64 = 'vcvars64'; arm64 = 'vcvarsamd64_arm64' }[$cpu]).bat`" >nul && set") {
    if ($line -match '^([^=]+)=(.*)$') { Set-Item "env:$($Matches[1])" $Matches[2] }
} }
$swift = "$env:LOCALAPPDATA\Programs\Swift"
if ($builds) {
    $toolchain = (Get-ChildItem "$swift\Toolchains" | Sort-Object Name | Select-Object -Last 1).FullName
    $runtime = (Get-ChildItem "$swift\Runtimes" | Sort-Object Name | Select-Object -Last 1).FullName
    $runtimes = if ($cpu -eq 'x64') { "$runtime\usr\bin" } else { "$root\swift-$cpu" } # what goes with the program (setup.ps1)
    $platform = (Get-ChildItem "$swift\Platforms" | Sort-Object Name | Select-Object -Last 1).FullName
    $env:SDKROOT = "$platform\Windows.platform\Developer\SDKs\Windows.sdk"
    # What tests are linked with.
    $testing = Get-ChildItem "$platform\Windows.platform\Developer\Library" | ForEach-Object { "$($_.FullName)\usr\$(@{ x64 = 'bin64'; arm64 = 'bin64a' }[$cpu])" } | Where-Object { Test-Path $_ }
    $env:Path = "$toolchain\usr\bin;$runtime\usr\bin;$root\git\cmd;$env:Path"
} else {
    $runtimes = "$root\swift-$cpu"; $testing = "$root\testing-$cpu"
    $env:Path = "$runtimes;$root\python;$env:Path"
}
# What build-curl.sh made.
$vendor = "$root\Vendor\windows-$cpu"
# Where the libraries are that are not made by Swift.
$ours = @($vendor) + ("DMKit", "TorrentKit", "Ed2kKit", "DMMedia", "DMSockets", "DMWebView2" | ForEach-Object { "$root\src\Packages\$_\Binaries\windows-$cpu" })
# Where the program looks for WebView2Loader.dll while it is not packaged.
$env:INDIUM_LIBRARIES = "$root\src\Packages\DMWebView2\Binaries\windows-$cpu"
$env:Path = "$vendor;$env:Path"
New-Item -ItemType Directory -Force "$root\tmp", "$root\cache" | Out-Null
$env:TEMP = $env:TMP = "$root\tmp"
# Who came with an SSH key has no key store, and Java then makes its random numbers very slowly: it gets some. (A file for each of
# these scripts: several run at the same time.)
Get-ChildItem "$root\tmp\seed*" | Where-Object LastWriteTime -lt (Get-Date).AddDays(-1) | Remove-Item -ErrorAction SilentlyContinue
$seed = New-Object byte[] 4096; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($seed); [IO.File]::WriteAllBytes("$root\tmp\seed-$PID", $seed)
$env:JAVA_TOOL_OPTIONS = "-Djava.security.egd=file:/C:/indium/tmp/seed-$PID"
$swiftpm = @('--cache-path', "$root\cache\swiftpm", '-Xcc', "-I$vendor\include", '-Xlinker', "/LIBPATH:$vendor",
    '-Xcc', "-I$root\jdk\include", '-Xcc', "-I$root\jdk\include\win32")
# (--triple is passed over in silence by what builds packages since Swift 6.4.)
if ($cpu -ne 'x64') { $swiftpm += '--arch', $arch, '--scratch-path', ".build\$cpu" }
# Where swift puts what it makes of a package.
function Products([string] $folder, [string] $kind = 'Debug') { "$folder\.build\$(if ($cpu -ne 'x64') { "$cpu\" })out\Products\$kind-windows-$arch" }
