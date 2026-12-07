# Il recinto di una card: i file che il suo componente puo toccare. La fonte e azure-pipelines/build-paths.json del repo
# della card (una voce per pipeline, con le glob), le voci del componente le nomina config/mappa.json (campo recinto).
# Funzioni pure: chi le chiama legge build-paths.json e i file della PR (Istantanea.ps1).

# Glob di build-paths.json -> regex sul percorso relativo, con la stessa lettura dell'orchestratore di Acme.AI
# (azure-pipelines/scripts/orchestrator/branch-builds-common.ps1): '**' qualunque cosa, '*' qualunque cosa senza '/'.
function ConvertTo-ScopeRegex([string]$Glob) {
    $p = [regex]::Escape($Glob.TrimStart('/')) -replace '\\\*\\\*', '.*' -replace '\\\*', '[^/]*'
    "^$p$"
}

# Le glob delle voci di build-paths.json nominate da Chiavi. Una chiave che manca e un errore: un recinto letto a meta
# segnalerebbe come fuori file che sono dentro.
function Get-ScopeGlob([Parameter(Mandatory)][string]$BuildPaths, [Parameter(Mandatory)][string[]]$Keys) {
    $map = $BuildPaths.TrimStart([char]0xFEFF) | ConvertFrom-Json
    @(foreach ($k in $Keys) {
        $areaEntry = $map.PSObject.Properties[$k]
        if ($null -eq $areaEntry) { throw "build-paths.json non ha la voce '$k' del recinto" }
        @($areaEntry.Value)
    }) | Select-Object -Unique
}

# I file (percorsi relativi alla radice del repo, con '/') che nessuna glob prende, in ordine.
function Get-FilesOutsideScope([string[]]$File, [string[]]$Glob) {
    $regex = @($Glob | ForEach-Object { ConvertTo-ScopeRegex $_ })
    @($File | Where-Object { $f = $_.TrimStart('/'); -not ($regex | Where-Object { $f -match $_ }) } | Sort-Object -Unique)
}

# Il testo per il reviewer, o null se non c'e niente da dire. Fuori e @{ File } o @{ Errore }.
function Format-ScopeAttachment($Outside, [string]$Component) {
    if ($null -eq $Outside) { return $null }
    if ($Outside.Error) {
        return "Recinto del componente $Component NON verificato: $($Outside.Error). Controlla a mano che la PR tocchi solo i percorsi del componente (azure-pipelines/build-paths.json)."
    }
    $file = @($Outside.File)
    if ($file.Count -eq 0) { return $null }
    $lines = @("La PR tocca $($file.Count) file fuori dal recinto del componente $Component (le glob in azure-pipelines/build-paths.json):") +
        @($file | ForEach-Object { "- $_" }) +
        @('', 'Un file fuori recinto e un rilievo, a meno che la card o la PR non dicano perche serve e chi ne risponde.')
    $lines -join "`n"
}

Export-ModuleMember -Function ConvertTo-ScopeRegex, Get-ScopeGlob, Get-FilesOutsideScope, Format-ScopeAttachment
