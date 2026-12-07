#requires -Version 7
# Il riepilogo per card e per settimana (D62), dai registri della cartella dati dello smistatore. Solo letture.
#   pwsh -NoProfile -File src/riepilogo.ps1 [-Settimane 8] [-Card <id>] [-Json]
# Senza -Card: una riga per settimana (le ultime -Settimane), poi le card dell'ultima settimana. Con -Card: quella card.
[CmdletBinding()]
param([int]$Settimane = 8, [int]$Card = 0, [switch]$Json, [string]$CartellaDati)

Import-Module (Join-Path $PSScriptRoot 'Riepilogo.psm1') -Force
if (-not $CartellaDati) { $CartellaDati = Get-CartellaDati }

$tutte = @(Get-RiepilogoCard -Sessioni (Read-Registro (Join-Path $CartellaDati 'registro-sessioni.jsonl')) `
    -Apprendimento (Read-Registro (Join-Path $CartellaDati 'registro-apprendimento.jsonl')))

if ($Card) {
    $una = $tutte | Where-Object Card -eq $Card
    if (-not $una) { Write-Error "Nessuna sessione registrata per la card $Card in $CartellaDati"; exit 1 }
    if ($Json) { $una | ConvertTo-Json -Depth 5 } else { $una | Format-List }
    exit 0
}

$perSettimana = @(Get-RiepilogoSettimane -Card $tutte | Select-Object -Last $Settimane)
if ($Json) {
    [pscustomobject]@{ Settimane = $perSettimana; Card = $tutte } | ConvertTo-Json -Depth 5
    exit 0
}
$perSettimana | Format-Table Settimana, Card, TokenMedi, MinutiMedi, PrimoColpo, GiriRevisioneMedi, ConOnHold, Errori -AutoSize
if ($perSettimana.Count) {
    $ultima = $perSettimana[-1].Settimana
    $tutte | Where-Object { $_.Fine -and (Get-InizioSettimana ([datetime]$_.Fine)).ToString('yyyy-MM-dd') -eq $ultima } |
        Format-Table Card, Repo, Sessioni, Token, MinutiAgente, RevisionePrimoColpo, GiriRevisione, CollaudiRespinti, OnHold, Errori -AutoSize
}
