param([string]$File, [string]$Match = '.', [int]$Max = 3)
Set-Location "$env:TEMP\trial"
$c = New-PesterConfiguration; $c.Run.Path = "tests/$File.Tests.ps1"; $c.Output.Verbosity = 'None'; $c.Run.PassThru = $true
$r = Invoke-Pester -Configuration $c
$r.Failed | Where-Object { $_.ExpandedPath -match $Match } | Select-Object -First $Max | ForEach-Object {
    '### ' + $_.ExpandedPath
    ($_.ErrorRecord[0].Exception.Message -split "`n" | Select-Object -First 6) -join "`n"
    ($_.ErrorRecord[0].ScriptStackTrace -split "`n" | Select-Object -First 2) -join "`n"
}
