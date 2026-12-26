# Which tools the build uses.
. "$PSScriptRoot\env.ps1"
& swift.exe --version
& git.exe --version
(Get-Command cl.exe).Source
$env:SDKROOT
