#requires -Version 7
<#
.SYNOPSIS
  Genera src/legacy-keys.json, la mappa vecchio -> nuovo del punto unico di lettura doppia (src/StoredData.psm1).
.DESCRIPTION
  Le chiavi sono quelle delle righe key e json-key del dizionario il cui inglese e diverso dal nome; i valori sono i nomi di
  stato di tools/rename/state-ids.csv. Non si scrive a mano. Con -Check non scrive: esce con 1 se il file non e quello che
  il dizionario darebbe.
#>
[CmdletBinding()]
param(
    [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path,
    [switch]$Check
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$rows = @(Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'dictionary.csv') -Encoding utf8)
$keys = [System.Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
foreach ($row in $rows | Where-Object { $_.Kind -in 'key', 'json-key' -and $_.English -ne '=' -and $_.English -ne $_.Name }) {
    if ($keys.ContainsKey($row.Name) -and $keys[$row.Name] -ne $row.English) {
        throw "La chiave '$($row.Name)' ha due traduzioni nel dizionario: $($keys[$row.Name]) e $($row.English)"
    }
    $keys[$row.Name] = $row.English
}
$values = [System.Collections.Generic.SortedDictionary[string, string]]::new([StringComparer]::Ordinal)
foreach ($row in Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'state-ids.csv') -Encoding utf8) {
    $names = @($row.PSObject.Properties.Name)
    $values[$row.($names[0])] = $row.($names[1])
}
# a mano: un oggetto ordinato di PowerShell fonde le chiavi che differiscono solo per le maiuscole (inCorso e InCorso)
function ConvertTo-JsonSection($Table) {
    $lines = foreach ($k in $Table.Keys) { '    ' + ($k | ConvertTo-Json -Compress) + ': ' + ($Table[$k] | ConvertTo-Json -Compress) }
    "{`n" + ($lines -join ",`n") + "`n  }"
}
$text = "{`n  `"keys`": " + (ConvertTo-JsonSection $keys) + ",`n  `"values`": " + (ConvertTo-JsonSection $values) + "`n}`n"
$target = Join-Path $Root 'src/legacy-keys.json'
if ($Check) {
    $current = if (Test-Path -LiteralPath $target) { (Get-Content -LiteralPath $target -Raw -Encoding UTF8) -replace "`r`n", "`n" } else { '' }
    if ($current -ne $text) { Write-Host 'src/legacy-keys.json non corrisponde al dizionario: rigenerarlo con tools/rename/Export-LegacyKeys.ps1'; exit 1 }
    Write-Host "src/legacy-keys.json corrisponde al dizionario ($($keys.Count) chiavi, $($values.Count) stati)"
    return
}
[IO.File]::WriteAllText($target, $text, [Text.UTF8Encoding]::new($false))
Write-Host "src/legacy-keys.json: $($keys.Count) chiavi, $($values.Count) nomi di stato"
