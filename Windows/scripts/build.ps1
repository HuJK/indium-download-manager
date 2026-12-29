# Builds a package, with its tests: build.ps1 DMKit [-Test] [-Filter NAME] [-- swift's own arguments]
param([Parameter(Mandatory)] [string] $Package, [switch] $Test, [string] $Filter, [Parameter(ValueFromRemainingArguments)] [string[]] $Rest)
. "$PSScriptRoot\env.ps1"
Set-Location $(if ($Package -eq 'Desktop') { "$root\src\Desktop\Core" } else { "$root\src\Packages\$Package" })
$ErrorActionPreference = 'Continue' # swift writes its progress to standard error
if ($Test) {
    $words = @('test') + $swiftpm + $(if ($Filter) { '--filter', $Filter }) + $Rest
} else {
    $words = @('build') + $swiftpm + $(if ($Package -ne 'Desktop') { '--build-tests' }) + $Rest
}
# What shows where a test hangs (test.ps1).
if ($Package -ne 'Desktop') {
    $products = Products (Get-Location).Path
    New-Item -ItemType Directory -Force $products | Out-Null
    & clang.exe "--target=$arch-unknown-windows-msvc" -fms-runtime-lib=static -O1 "$root\src\Windows\test\stacks.c" -o "$products\stacks.exe" -ldbghelp 2>&1 | ForEach-Object { "$_" }
}
# (Swift also links what runs here, a package's description: without this each is linked with its own.)
if ($cpu -ne 'x64') { Remove-Item env:LIB }
& swift.exe @words 2>&1 | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $_.TargetObject } else { $_ } }
exit $LASTEXITCODE
