#requires -Version 7
# Il ritmo delle letture lente della vista. Funzioni pure: Vista.ps1 le chiama a ogni giro.
Set-StrictMode -Version Latest

# Se in questo giro vanno lette le lezioni in prova (git piu Azure DevOps: una lettura lenta, solo per la pagina HTML).
# $Trascorsi sono i secondi dall'ultimo tentativo ($null = mai tentato), $Secondi il ritmo (-SecondiMemoria).
# Con -Segui il primo disegno non le aspetta: la sezione dice "lettura in corso" e la lettura parte subito dopo il disegno, non
# prima. Senza -Segui la pagina e una sola e deve averle.
function Test-ReadLessonsNow([bool]$Html, [bool]$Follow, [bool]$FirstDrawing, $Elapsed, [int]$Seconds) {
    if (-not $Html) { return $false }
    if ($Follow -and $FirstDrawing) { return $false }
    $null -eq $Elapsed -or $Elapsed -ge $Seconds
}

Export-ModuleMember -Function Test-ReadLessonsNow
