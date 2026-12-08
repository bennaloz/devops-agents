#requires -Version 7
# Il riepilogo per card e per settimana (D62), dai registri della cartella dati dello smistatore. Solo letture.
#   pwsh -NoProfile -File src/riepilogo.ps1 [-Settimane 8] [-Card <id>] [-Json]
# Senza -Card: una riga per settimana (le ultime -Settimane), poi le card dell'ultima settimana. Con -Card: quella card.
[CmdletBinding()]
param([int]$Weeks = 8, [int]$Card = 0, [switch]$Json, [string]$DataFolder)

Import-Module (Join-Path $PSScriptRoot 'Riepilogo.psm1') -Force
if (-not $DataFolder) { $DataFolder = Get-DataFolder }

$all = @(Get-CardSummary -Sessions (Read-Log (Join-Path $DataFolder 'registro-sessioni.jsonl')) `
    -Learning (Read-Log (Join-Path $DataFolder 'registro-apprendimento.jsonl')))

if ($Card) {
    $one = $all | Where-Object Card -eq $Card
    if (-not $one) { Write-Error "Nessuna sessione registrata per la card $Card in $DataFolder"; exit 1 }
    if ($Json) { $one | ConvertTo-Json -Depth 5 } else { $one | Format-List }
    exit 0
}

$perWeek = @(Get-WeeksSummary -Card $all | Select-Object -Last $Weeks)
if ($Json) {
    [pscustomobject]@{ Weeks = $perWeek; Card = $all } | ConvertTo-Json -Depth 5
    exit 0
}
$perWeek | Format-Table Week, Card, AverageTokens, AverageMinutes, FirstTry, AverageReviewCycles, ConOnHold, Errors -AutoSize
if ($perWeek.Count) {
    $latest = $perWeek[-1].Week
    $all | Where-Object { $_.End -and (Get-WeekStart ([datetime]$_.End)).ToString('yyyy-MM-dd') -eq $latest } |
        Format-Table Card, Repo, Sessions, Token, AgentMinutes, FirstTryReview, ReviewCycles, RejectedAcceptances, OnHold, Errors -AutoSize
}
