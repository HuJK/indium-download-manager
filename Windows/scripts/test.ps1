# Runs a package's tests that build.ps1 built, each TARGET, TARGET.CLASS or TARGET.CLASS/test in a process of its own, ten at a time:
#   test.ps1 DMKit DMMarketTests DMRuntimeTests.GopeedTests     (test.sh names every class of a package)
# What they said is in C:\indium\logs; shown are the counts, and what failed. One that does not come to its end is stopped (-Limit, 240 s); where its
# threads were then, twice with 2 s between, is in NAME.stacks.txt there.
# The last line says whether all is right, and so does the exit code. What crashed or was stopped is not among the tests that are counted, as nobody
# knows how many it had: the line of its target says so.
[CmdletBinding(PositionalBinding = $false)]
param([Parameter(Mandatory, Position = 0)] [string] $Package, [Parameter(ValueFromRemainingArguments)] [string[]] $Tests, [int] $Limit = 240)
. "$PSScriptRoot\env.ps1"
$products = Products "$root\src\Packages\$Package"
$env:Path = "$products;$($ours -join ';');$($testing -join ';');$env:Path"
$env:INDIUM_GUESTS = "$root\guests"
if (Test-Path "$root\guests\host\peer.exe") { $env:INDIUM_NJMULE = "$root\guests\host\peer.exe" }
$logs = "$root\logs"
New-Item -ItemType Directory -Force $logs | Out-Null
if (-not $Tests) { $Tests = Get-ChildItem $products -Filter '*-test-runner.exe' | ForEach-Object { $_.Name -replace '-test-runner.exe$', '' } }
$missing = $Tests | ForEach-Object { $_.Split('.')[0] } | Sort-Object -Unique | Where-Object { -not (Test-Path "$products\$_-test-runner.exe") }
foreach ($target in $missing) { "${target}: not built here" }
$Tests = @($Tests | Where-Object { $_.Split('.')[0] -notin $missing })
Set-Location "$root\src\Packages\$Package"
# Defender looks through each program that was just built when it first starts, which takes the time tests count on.
foreach ($target in $Tests | ForEach-Object { $_.Split('.')[0] } | Sort-Object -Unique) {
    Start-Process "$products\$target-test-runner.exe" -ArgumentList 'None.None', '--testing-library', 'xctest' -Wait -NoNewWindow `
        -RedirectStandardOutput "$logs\warm-$PID.txt" -RedirectStandardError "$logs\warm-$PID.err.txt"
}
Remove-Item "$logs\warm-$PID.txt", "$logs\warm-$PID.err.txt" -ErrorAction SilentlyContinue
$waiting = New-Object System.Collections.Queue (, $Tests)
$running = @()
$totals = @{}
$bad = @()
$all = $Tests.Count
while ($waiting.Count -or $running.Count) {
    while ($waiting.Count -and $running.Count -lt 10) {
        $test = $waiting.Dequeue()
        $target = $test.Split('.')[0]
        $name = $test -replace '[\\/]', '-'
        $words = @('--testing-library', 'xctest')
        if ($test -ne $target) { $words = @($test) + $words }
        $process = Start-Process "$products\$target-test-runner.exe" -ArgumentList $words -PassThru -NoNewWindow `
            -RedirectStandardOutput "$logs\$name.txt" -RedirectStandardError "$logs\$name.err.txt"
        $null = $process.Handle # or its exit code is not known later
        $running += [pscustomobject]@{ Test = $test; Target = $target; Name = $name; Process = $process; Until = (Get-Date).AddSeconds($Limit) }
    }
    Start-Sleep -Milliseconds 100
    $still = @()
    foreach ($run in $running) {
        $late = (Get-Date) -gt $run.Until
        if (-not $run.Process.HasExited -and -not $late) { $still += $run; continue }
        if (-not $run.Process.HasExited) {
            if (Test-Path "$products\stacks.exe") {
                & "$products\stacks.exe" $run.Process.Id > "$logs\$($run.Name).stacks.txt"; Start-Sleep 2
                & "$products\stacks.exe" $run.Process.Id >> "$logs\$($run.Name).stacks.txt"
                "$($run.Test): its threads are in $logs\$($run.Name).stacks.txt"
            }
            Stop-Process -Id $run.Process.Id -Force -ErrorAction SilentlyContinue
        }
        $code = if ($late) { "stopped after $Limit s" } else { $run.Process.ExitCode }
        $said = @(Get-Content "$logs\$($run.Name).txt" -Encoding UTF8) + @(Get-Content "$logs\$($run.Name).err.txt" -Encoding UTF8)
        if (-not $totals[$run.Target]) { $totals[$run.Target] = @(0, 0, 0, 0) }
        $sum = $said | Select-String 'Executed (\d+) tests?(?:, with (?:(\d+) tests? skipped and )?(\d+) failure)' | Select-Object -Last 1
        if ($sum) { 1..3 | ForEach-Object { $totals[$run.Target][$_ - 1] += [int] ('0' + $sum.Matches[0].Groups[$_].Value) } }
        else { $totals[$run.Target][3]++ }
        if ($sum -and $code -eq 0) { continue }
        $bad += $run.Test
        "$($run.Test): $(if ($sum) { "$sum".Trim() } else { 'NO RESULT' }) (exit $code)"
        $said | Select-String ' error: ' | ForEach-Object { '  ' + ("$_" -replace '^C:\\indium\\src\\Packages\\', '') }
        if (-not $sum) {
            $said | Select-String 'started at' | Select-Object -Last 1 | ForEach-Object { "  last: $_" }
            $said | Select-Object -Last 12 | ForEach-Object { "  | $_" }
        }
    }
    $running = $still
}
foreach ($target in $totals.Keys | Sort-Object) {
    ('{0}: {1} tests, {2} skipped, {3} failed' -f (@($target) + $totals[$target])) + $(if ($totals[$target][3]) { ", $($totals[$target][3]) WITHOUT A RESULT" })
}
if (-not $all) { 'NOT RIGHT: nothing was run'; exit 1 }
if ($bad) { "NOT RIGHT, $($bad.Count) of ${all}: $($bad -join ' ')"; exit 1 }
"all $all right"
