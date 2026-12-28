# Runs another script of this folder for a CPU: as.ps1 arm64 NAME.ps1 [ARGUMENTS] (on-windows.sh)
param([Parameter(Mandatory)] [string] $Cpu, [Parameter(Mandatory)] [string] $Name, [Parameter(ValueFromRemainingArguments)] [string[]] $Words)
$env:INDIUM_CPU = $Cpu
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\$Name" @Words
exit $LASTEXITCODE
