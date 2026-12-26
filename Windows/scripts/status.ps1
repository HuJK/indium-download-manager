# What runs in C:\indium's name, and what is there.
$ErrorActionPreference = 'Continue'
Get-Process | Where-Object { $_.Name -match 'setup|^vs|msiexec|curl|swift|xctest' } | Select-Object Name, Id, CPU, StartTime | Format-Table -AutoSize | Out-String
'{0:N1} GB free' -f ((Get-PSDrive C).Free / 1GB)
Get-ChildItem C:\indium, C:\indium\BuildTools, C:\indium\downloads -ErrorAction SilentlyContinue | Select-Object FullName, LastWriteTime, Length | Format-Table -AutoSize | Out-String
Get-ChildItem $env:TEMP -Filter 'dd_*.log' | Sort-Object LastWriteTime | Select-Object -Last 3 | ForEach-Object { "$($_.Name) $($_.LastWriteTime) $($_.Length)"; Get-Content $_.FullName -Tail 2 }
foreach ($part in Get-ChildItem C:\indium\downloads -Filter *.part) {
    # The folder's own number is late while a file is written.
    $file = [IO.File]::Open($part.FullName, 'Open', 'Read', 'ReadWrite')
    '{0}: {1:N0} MB so far' -f $part.Name, ($file.Length / 1MB)
    $file.Close()
}
