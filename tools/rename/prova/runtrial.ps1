param([string]$Root = "$env:TEMP\trial", [string[]]$Only, [int]$Throttle = 3)
$out = Join-Path $env:TEMP 'tr'
New-Item -ItemType Directory $out -Force | Out-Null
$files = Get-ChildItem (Join-Path $Root 'tests') -Filter '*.Tests.ps1' | Where-Object { -not $Only -or $_.BaseName -replace '\.Tests$','' -in $Only } | Where-Object { $_.Name -ne 'Rename.Tests.ps1' }
$files | ForEach-Object -ThrottleLimit $Throttle -Parallel {
    $name = $_.BaseName -replace '\.Tests$', ''
    $log = Join-Path $using:out "$name.txt"
    $script = @"
Set-Location '$($using:Root)'
`$r = Invoke-Pester '$($_.FullName)' -Output None -PassThru
'RESULT {0}: passati {1}, falliti {2}' -f '$name', `$r.PassedCount, `$r.FailedCount
foreach (`$t in `$r.Failed) { '  - ' + `$t.ExpandedPath + ' :: ' + ((`$t.ErrorRecord | Select-Object -First 1).Exception.Message -split "``n" | Select-Object -First 2) -join ' / ' }
"@
    & pwsh -NoProfile -Command $script *> $log
}
'FATTO'
