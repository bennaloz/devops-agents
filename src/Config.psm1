Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Impostazioni.psm1') -Global

function Get-ToolsRoot {
    Split-Path -Parent $PSScriptRoot
}

function Get-Config {
    [CmdletBinding()]
    # D53: limiti.json si legge con gli override di impostazioni.json (cartella dati); gli script passano la loro cartella dati.
    param([string]$Root = (Get-ToolsRoot), [string]$DataFolder = (Get-DataFolder))

    $settings = Get-Settings $DataFolder
    $read = {
        param($name)
        $p = Join-Path $Root "config/$name.json"
        if (-not (Test-Path -LiteralPath $p)) { throw "File di configurazione mancante: $p" }
        # con la lettura doppia: una copia con i file di config dai nomi vecchi (prima della rinomina) si legge lo stesso
        Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-StoredJson
    }
    $states  = & $read 'stati'
    $roles  = & $read 'ruoli'
    $limits = Read-ConfigConOverride -Root $Root -Name 'limiti' -DataFolder $DataFolder -TaskSettings $settings
    $overrideKeys = @($settings.Limits.PSObject.Properties | ForEach-Object Name)
    $map  = & $read 'mappa'

    if (-not $map.PSObject.Properties['boardProject'] -or [string]::IsNullOrWhiteSpace($map.boardProject)) {
        throw "mappa.json: manca 'boardProject' (il progetto della board)"
    }

    # Un valore che viene da impostazioni.json e invalido: l'errore lo dice, perche il file di config del repo e a posto.
    try {
        # D51: la riserva settimanale e il margine dopo il reset della quota. Senza, la pausa per il limite non si calcola.
        # D60: la soglia sulla finestra di 5 ore, come la settimanale ma fino al reset della finestra.
        foreach ($n in 'weeklyQuotaThreshold', 'fiveHourQuotaThreshold', 'quotaMarginMinutes') {
            if (-not $limits.PSObject.Properties[$n] -or $limits.$n -isnot [ValueType]) { throw "limiti.json: manca '$n' o non e un numero" }
        }
        if ($limits.weeklyQuotaThreshold -le 0 -or $limits.weeklyQuotaThreshold -gt 1) { throw "limiti.json: 'weeklyQuotaThreshold' deve essere fra 0 (escluso) e 1" }
        if ($limits.fiveHourQuotaThreshold -le 0 -or $limits.fiveHourQuotaThreshold -gt 1) { throw "limiti.json: 'fiveHourQuotaThreshold' deve essere fra 0 (escluso) e 1" }
        if ($limits.quotaMarginMinutes -lt 0) { throw "limiti.json: 'quotaMarginMinutes' non puo essere negativo" }

        # D59: quanti ambienti di collaudo Docker possono esistere insieme
        if (-not $limits.PSObject.Properties['acceptanceEnvironments'] -or $limits.acceptanceEnvironments -isnot [ValueType] -or $limits.acceptanceEnvironments -lt 1) { throw "limiti.json: manca 'acceptanceEnvironments' o non e un numero di almeno 1" }

        # D52: l'interruttore delle funzionalita. Spento, `card crea -Tipo Feature` e `-Feature` si rifiutano.
        if (-not $limits.PSObject.Properties['activeFeatureGroups'] -or $limits.activeFeatureGroups -isnot [bool]) { throw "limiti.json: manca 'activeFeatureGroups' o non e vero/falso" }
    }
    catch {
        if ($overrideKeys.Count -gt 0) { throw "$($_.Exception.Message) (override in impostazioni.json: $($overrideKeys -join ', '))" }
        throw
    }

    # D59: come si raggiunge docker e dove stanno gli ambienti di collaudo
    $acceptance = & $read 'collaudo'
    if (@($acceptance.dockerCommand | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -eq 0) { throw "collaudo.json: 'dockerCommand' manca o e vuoto" }
    if ([string]::IsNullOrWhiteSpace([string]$acceptance.host)) { throw "collaudo.json: manca 'host'" }
    foreach ($n in 'basePort', 'creationMinutes', 'commandsMinutes') {
        if (-not $acceptance.PSObject.Properties[$n] -or $acceptance.$n -isnot [ValueType] -or $acceptance.$n -le 0) { throw "collaudo.json: manca '$n' o non e un numero positivo" }
    }

    # D52: gli stati della Feature (il processo li ha diversi dalle card): chi scrive o legge lo stato di una Feature li prende da qui.
    foreach ($n in 'featureNew', 'featureActive', 'featureResolved', 'featureClosed', 'featureRemoved') {
        if (-not $states.PSObject.Properties[$n] -or [string]::IsNullOrWhiteSpace($states.$n)) { throw "stati.json: manca '$n' (uno stato della Feature)" }
    }

    $statesKeys = @($states.PSObject.Properties.Name)
    foreach ($r in $roles.PSObject.Properties) {
        foreach ($t in @($r.Value.transitions)) {
            foreach ($key in @($t)) {
                if ($key -notin $statesKeys) {
                    throw "Ruolo '$($r.Name)': la transizione usa la chiave '$key', assente da stati.json"
                }
            }
        }
        $brief = Join-Path $Root $r.Value.brief
        if (-not (Test-Path -LiteralPath $brief)) {
            throw "Ruolo '$($r.Name)': il brief '$($r.Value.brief)' non esiste"
        }
    }

    # La sorgente del codice di un'area (e del repo degli attrezzi): Azure Repos se manca, GitHub con il suo owner/repo.
    $repoEntries = @(@($map.areas) | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Name = "l'area '$($_.area)'"; AreaEntry = $_ } })
    if ($map.PSObject.Properties['tools'] -and $map.tools) { $repoEntries += [pscustomobject]@{ Name = "la voce 'tools'"; AreaEntry = $map.tools } }
    foreach ($v in $repoEntries) {
        $source = if ($v.AreaEntry.PSObject.Properties['source']) { [string]$v.AreaEntry.source } else { 'ado' }
        if ($source -notin 'ado', 'github') { throw "mappa.json: $($v.Name) ha sorgente '$source': valori ammessi ado o github" }
        if ($source -eq 'github' -and -not ($v.AreaEntry.PSObject.Properties['githubRepo'] -and [string]$v.AreaEntry.githubRepo -match '^[\w.-]+/[\w.-]+$')) {
            throw "mappa.json: $($v.Name) ha sorgente github ma 'githubRepo' manca o non e nella forma <owner>/<repo>"
        }
    }

    [pscustomobject]@{ States = $states; Roles = $roles; Limits = $limits; Map = $map; Acceptance = $acceptance }
}

# La riga della mappa per un'area, dalla mappa gia letta; null se l'area non c'e.
function Find-MapEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Map, [Parameter(Mandatory)][string]$Area)
    @($Map.areas | Where-Object { $_.area -eq $Area }) | Select-Object -First 1
}

# Come Find-VoceMappa ma con errore se l'area non c'e. Senza -Mappa legge config/mappa.json.
function Get-MapEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Area,
        $Map,
        [string]$Root = (Get-ToolsRoot)
    )
    if (-not $Map) { $Map = Get-Content -LiteralPath (Join-Path $Root 'config/mappa.json') -Raw -Encoding UTF8 | ConvertFrom-Json }
    $areaEntry = Find-MapEntry -Map $Map -Area $Area
    if (-not $areaEntry) { throw "Area sconosciuta nella mappa: '$Area'" }
    $areaEntry
}

# Un ruolo e in sola lettura quando fra i suoi strumenti (ruoli.json, gli stessi che Sessioni passa a --tools) non ce
# n'e uno che scrive file. Chi vuole sapere se un ruolo puo modificare il worktree lo chiede qui.
$script:WriteThatTools = @('Write', 'Edit')
function Test-ReadOnlyRole {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$ConfigRole)
    @(@($ConfigRole.tools) | Where-Object { $_ -in $script:WriteThatTools }).Count -eq 0
}

Export-ModuleMember -Function Get-Config, Get-MapEntry, Find-MapEntry, Test-ReadOnlyRole