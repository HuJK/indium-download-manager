# Installs what the core is built with, on the Windows build machine. Run again: what is there already is left alone.
# Nothing is started before its hash or its signature is checked. Visual Studio's license has to be accepted by the user:
# without -AcceptVisualStudioLicense its part is refused. With -Arm64 also what the programs for arm64 are made with, on this x64 machine.
param([switch] $AcceptVisualStudioLicense, [switch] $Arm64)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = 'C:\indium'
$downloads = "$root\downloads"
New-Item -ItemType Directory -Force $downloads | Out-Null

function Get-Checked([string] $url, [string] $name, [string] $sha256, [string] $signer) {
    $file = "$downloads\$name"
    if (-not (Test-Path $file)) {
        Write-Host "download $name"
        & curl.exe -fsSL --retry 3 -o "$file.part" $url
        if ($LASTEXITCODE -ne 0) { throw "$name could not be downloaded (curl $LASTEXITCODE)" }
        Move-Item "$file.part" $file
    }
    if ($sha256) {
        $is = (Get-FileHash $file -Algorithm SHA256).Hash
        if ($is -ne $sha256) { throw "$name has the wrong hash: $is" }
        Write-Host "$name hash ok"
    }
    if ($signer) {
        $signature = Get-AuthenticodeSignature $file
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notlike "*$signer*") {
            throw "$name is not signed by ${signer}: $($signature.Status) $($signature.SignerCertificate.Subject)"
        }
        Write-Host "$name signature ok"
    }
    $file
}

# Git, for SwiftPM.
if (-not (Test-Path "$root\git\cmd\git.exe")) {
    $zip = Get-Checked 'https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/MinGit-2.56.1.2-64-bit.zip' `
        'MinGit-2.56.1.2-64-bit.zip' 'e9a9cad9be796c049d2bf709aadb728d85615011675b8e0c67548bda66f30d28'
    Expand-Archive $zip "$root\git"
}
& "$root\git\cmd\git.exe" --version

# Microsoft's C++ tools and the Windows SDK, nothing else of Visual Studio.
if (-not (Test-Path "$root\BuildTools\VC\Auxiliary\Build\vcvars64.bat")) {
    if (-not $AcceptVisualStudioLicense) { throw 'the license of the Visual Studio Build Tools was not accepted' }
    $exe = Get-Checked 'https://aka.ms/vs/17/release/vs_BuildTools.exe' 'vs_BuildTools.exe' $null 'O=Microsoft Corporation'
    Write-Host 'install the Build Tools'
    $process = Start-Process $exe -Wait -PassThru -ArgumentList '--quiet', '--wait', '--norestart', '--nocache', '--installPath', "$root\BuildTools",
        '--add', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '--add', 'Microsoft.VisualStudio.Component.Windows11SDK.26100'
    Write-Host "Build Tools: exit code $($process.ExitCode)$(if ($process.ExitCode -eq 3010) { ' (asks for a restart)' })"
    if ($process.ExitCode -notin 0, 3010) { throw 'the Build Tools were not installed' }
}
# The same for arm64 (403 MB to download, under the same license).
if ($Arm64 -and -not (Get-ChildItem "$root\BuildTools\VC\Tools\MSVC\*\bin\Hostx64\arm64\link.exe" -ErrorAction SilentlyContinue)) {
    if (-not $AcceptVisualStudioLicense) { throw 'the license of the Visual Studio Build Tools was not accepted' }
    Write-Host 'install the tools for arm64'
    $process = Start-Process "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\setup.exe" -Wait -PassThru -ArgumentList 'modify', '--installPath', "$root\BuildTools",
        '--quiet', '--norestart', '--nocache', '--add', 'Microsoft.VisualStudio.Component.VC.Tools.ARM64'
    Write-Host "for arm64: exit code $($process.ExitCode)$(if ($process.ExitCode -eq 3010) { ' (asks for a restart)' })"
    if ($process.ExitCode -notin 0, 3010) { throw 'the tools for arm64 were not installed' }
}

# Swift, for this user.
$swift = "$env:LOCALAPPDATA\Programs\Swift"
if (-not (Test-Path "$swift\Toolchains")) {
    $exe = Get-Checked 'https://download.swift.org/swift-6.4.4-release/windows10/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE-windows10.exe' `
        'swift-6.4.4-RELEASE-windows10.exe' 'EAD2FD8269437D2FBB993F076F05D04824A93B685F0D290D0CEDF4C35A51A525'
    Write-Host 'install Swift'
    $process = Start-Process $exe -Wait -PassThru -ArgumentList '/quiet', '/norestart', '/log', "$downloads\swift.log"
    Write-Host "Swift: exit code $($process.ExitCode)"
    if ($process.ExitCode -notin 0, 3010) { throw "Swift was not installed, see $downloads\swift.log" }
}
# For the screens (Compose): Java and Gradle. For libcurl: CMake, Ninja and NASM. Each in a folder of its own, nothing else is changed.
function Expand-Tool([string] $name, [string] $exe, [string] $url, [string] $file, [string] $sha256) {
    $folder = "$root\$name"
    if (-not (Test-Path "$folder\$exe")) {
        $zip = Get-Checked $url $file $sha256
        $part = "$folder.part"
        if (Test-Path $part) { Remove-Item -Recurse -Force $part }
        & tar.exe -xf $zip -C (New-Item -ItemType Directory $part).FullName
        if ($LASTEXITCODE -ne 0) { throw "$file could not be unpacked" }
        # Most have one folder with everything in it.
        $inside = @(Get-ChildItem $part)
        if ($inside.Count -eq 1 -and $inside[0].PSIsContainer) { Move-Item $inside[0].FullName $folder; Remove-Item $part } else { Move-Item $part $folder }
    }
    if (-not (Test-Path "$folder\$exe")) { throw "$name has no $exe" }
    "$name is there"
}
Expand-Tool 'jdk' 'bin\java.exe' 'https://github.com/adoptium/temurin25-binaries/releases/download/jdk-25.0.5.1%2B2/OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip' 'OpenJDK25U-jdk_x64_windows_hotspot_25.0.5.1_2.zip' '849d380ab0a64d9098e7d3a2de28beb73841c3b255c8284f019ccd8748c5eb5b'
# What goes with the program for arm64: Java (Temurin has none for it; this is the same version as the other, which puts it together), and
# Swift's libraries, which the toolchain brought along.
if ($Arm64) {
    Expand-Tool 'jdk-arm64' 'jmods\java.base.jmod' 'https://aka.ms/download-jdk/microsoft-jdk-25.0.5.1-windows-aarch64.zip' 'microsoft-jdk-25.0.5.1-windows-aarch64.zip' 'a0fc659c6770e2c1a59329ae7dc5d080d4cc83230a62d78f7ffc77502ac3bba8'
    if (-not (Test-Path "$root\swift-arm64\swiftCore.dll")) {
        & "$PSScriptRoot\unmerge.ps1" (Get-ChildItem "$swift\Redistributables" -Recurse -Filter 'rtl.shared.arm64.msm' | Sort-Object FullName | Select-Object -Last 1).FullName "$root\swift-arm64"
    }
}
Expand-Tool 'gradle' 'bin\gradle.bat' 'https://services.gradle.org/distributions/gradle-9.9.4-bin.zip' 'gradle-9.9.4-bin.zip' 'b2e9488498a2495d12f499d55c9a16fc48b1961ef051d384e13276e333de9f9b'
Expand-Tool 'cmake' 'bin\cmake.exe' 'https://github.com/Kitware/CMake/releases/download/v4.5.2/cmake-4.5.2-windows-x86_64.zip' 'cmake-4.5.2-windows-x86_64.zip' '146cb18047db605762c0ac1297fc52236d6d03ac0b866a40bbd680534d96d01d'
Expand-Tool 'ninja' 'ninja.exe' 'https://github.com/ninja-build/ninja/releases/download/v1.13.2/ninja-win.zip' 'ninja-win-1.13.2.zip' '07FC8261B42B20E71D1720B39068C2E14FFCEE6396B76FB7A795FB460B78DC65'
# Only the installer's hash is known (winget's). It installs where it likes: the program is taken from there, and the rest removed.
if (-not (Test-Path "$root\nasm\nasm.exe")) {
    $exe = Get-Checked 'https://www.nasm.us/pub/nasm/releasebuilds/3.02/win64/nasm-3.02-installer-x64.exe' 'nasm-3.02-installer-x64.exe' `
        '0DDB40310861EB29F4D649FEB9466779982A2D251C0DB2B9CF0D21CF591171F3'
    $place = "$env:ProgramFiles\NASM"
    $isTheirs = Test-Path $place
    if (-not $isTheirs) { Start-Process $exe -Wait -ArgumentList '/S' }
    New-Item -ItemType Directory -Force "$root\nasm" | Out-Null
    Copy-Item "$place\nasm.exe", "$place\LICENSE" "$root\nasm"
    # (Its uninstaller asks something in a window, which nobody sees over SSH.)
    if (-not $isTheirs) {
        Remove-Item -Recurse $place, "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Netwide Assembler 3.02", "$env:PUBLIC\Desktop\nasm.lnk", 'HKCU:\SOFTWARE\nasm'
    }
}
'nasm is there'
# Makes the installer (package.ps1). "Portable": nothing is registered.
if (-not (Test-Path "$root\inno\ISCC.exe")) {
    $exe = Get-Checked 'https://github.com/jrsoftware/issrc/releases/download/is-7_1_1/innosetup-7.1.1-x64.exe' 'innosetup-7.1.1-x64.exe' `
        '8a5a6711c3766a6e5fb74f280ba0e3551e719ce94538d901fdbd1f8f9920b3f0'
    Start-Process $exe -Wait -ArgumentList '/PORTABLE=1', '/CURRENTUSER', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=$root\inno"
    if (-not (Test-Path "$root\inno\ISCC.exe")) { throw 'Inno Setup was not installed' }
}
'Inno Setup is there'

Get-ChildItem "$swift\Toolchains", "$swift\Platforms", "$swift\Runtimes" -ErrorAction SilentlyContinue | ForEach-Object FullName
'{0:N0} GB free' -f ((Get-PSDrive C).Free / 1GB)
