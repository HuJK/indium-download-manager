# Builds the screens (Desktop/App): gradle.ps1 app | pictures [-Ptexts=...]. Everything it downloads and makes stays in C:\indium.
# Gradle's helper goes on for ten minutes, for the next time: it is started outside of this SSH session, which ends all of its own.
[CmdletBinding(PositionalBinding = $false)]
param([switch] $Inner, [string] $Cpu, [Parameter(Position = 0, ValueFromRemainingArguments)] [string[]] $Words)
$log = 'C:\indium\logs\gradle.txt'; $end = 'C:\indium\logs\gradle.end'
if (-not $Inner) {
    New-Item -ItemType Directory -Force C:\indium\logs | Out-Null
    Remove-Item $log, $end -ErrorAction SilentlyContinue
    $line = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Inner$(if ($env:INDIUM_CPU) { " -Cpu $env:INDIUM_CPU" }) $($Words -join ' ')"
    $made = Invoke-CimMethod Win32_Process Create -Arguments @{ CommandLine = $line; ProcessStartupInformation = (New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16] 0 }) }
    if ($made.ReturnValue -ne 0) { throw "not started: $($made.ReturnValue)" }
    while (-not (Test-Path $end)) {
        Start-Sleep -Milliseconds 300
        if (-not (Get-Process -Id $made.ProcessId -ErrorAction SilentlyContinue)) { Start-Sleep 1; break }
    }
    Get-Content $log -Encoding UTF8
    exit $(if (Test-Path $end) { [int] (Get-Content $end) } else { 1 })
}
if ($Cpu) { $env:INDIUM_CPU = $Cpu }
. "$PSScriptRoot\env.ps1"
$ErrorActionPreference = 'Continue'
$env:JAVA_HOME = "$root\jdk"
$env:GRADLE_USER_HOME = "$root\cache\gradle"
Set-Location "$root\src\Desktop\App"
& "$root\gradle\bin\gradle.bat" --console=plain --warning-mode=none '-Dorg.gradle.daemon.idletimeout=600000' @Words 2>&1 | ForEach-Object { "$_" } | Out-File $log -Encoding utf8
$LASTEXITCODE | Out-File $end
