# Dot-sourced by the others: the tools setup.ps1 installed, for this process only. Everything they write stays in C:\indium.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = 'C:\indium'
foreach ($line in & cmd.exe /c "`"$root\BuildTools\VC\Auxiliary\Build\vcvars64.bat`" >nul && set") {
    if ($line -match '^([^=]+)=(.*)$') { Set-Item "env:$($Matches[1])" $Matches[2] }
}
$swift = "$env:LOCALAPPDATA\Programs\Swift"
$toolchain = (Get-ChildItem "$swift\Toolchains" | Sort-Object Name | Select-Object -Last 1).FullName
$runtime = (Get-ChildItem "$swift\Runtimes" | Sort-Object Name | Select-Object -Last 1).FullName
$platform = (Get-ChildItem "$swift\Platforms" | Sort-Object Name | Select-Object -Last 1).FullName
$env:SDKROOT = "$platform\Windows.platform\Developer\SDKs\Windows.sdk"
# What build-curl.sh made.
$vendor = "$root\Vendor\windows-x64"
# Where the libraries are that are not made by Swift.
$ours = @($vendor) + ("DMKit", "TorrentKit", "Ed2kKit", "DMMedia", "DMSockets", "DMWebView2" | ForEach-Object { "$root\src\Packages\$_\Binaries\windows-x64" })
# Where the program looks for WebView2Loader.dll while it is not packaged.
$env:INDIUM_LIBRARIES = "$root\src\Packages\DMWebView2\Binaries\windows-x64"
$env:Path = "$vendor;$toolchain\usr\bin;$runtime\usr\bin;$root\git\cmd;$env:Path"
New-Item -ItemType Directory -Force "$root\tmp", "$root\cache" | Out-Null
$env:TEMP = $env:TMP = "$root\tmp"
# Who came with an SSH key has no key store, and Java then makes its random numbers very slowly: it gets some. (A file for each of
# these scripts: several run at the same time.)
Get-ChildItem "$root\tmp\seed*" | Where-Object LastWriteTime -lt (Get-Date).AddDays(-1) | Remove-Item -ErrorAction SilentlyContinue
$seed = New-Object byte[] 4096; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($seed); [IO.File]::WriteAllBytes("$root\tmp\seed-$PID", $seed)
$env:JAVA_TOOL_OPTIONS = "-Djava.security.egd=file:/C:/indium/tmp/seed-$PID"
$swiftpm = @('--cache-path', "$root\cache\swiftpm", '-Xcc', "-I$vendor\include", '-Xlinker', "/LIBPATH:$vendor",
    '-Xcc', "-I$root\jdk\include", '-Xcc', "-I$root\jdk\include\win32")
