Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Stato.psm1') -Global

# D53: le impostazioni locali di chi usa la suite, fuori dal repo: impostazioni.json nella cartella dati (Get-CartellaDati, che
# rispetta ATTREZZI_DATI). Cosi la copia della suite resta pulita e si aggiorna in fast-forward. Contiene:
#   canale                    main o develop: da quale ramo la suite si aggiorna (assente: lo decide Get-CanaleAggiornamento)
#   aggiornamentoAutomatico   vero/falso, predefinito vero
#   pausaSistema              vero/falso, predefinito falso (D60): lo smistatore chiude le sessioni finite ma non lancia e non sposta niente
#   limiti, supervisore       override delle chiavi di primo livello di config/limiti.json e config/supervisore.json
# Qui solo lettura, scrittura e applicazione degli override: le regole di validazione restano a chi legge il file di config
# (Get-Config, Get-ConfigSupervisore), che le applica al valore finale, override compresi.

$script:AllowedChannels = @('main', 'develop')
$script:OverrideSections = @('limiti', 'supervisore')
# I nomi delle sezioni (anche nomi dei file di config) restano quelli italiani finche' i file non si rinominano; la chiave nel file impostazioni.json e' quella inglese.
$script:SectionKeys = @{ limiti = 'limits'; supervisore = 'supervisore' }

function Get-SettingsPath([string]$DataFolder = (Get-DataFolder)) {
    Join-Path $DataFolder 'impostazioni.json'
}

function Get-AllowedChannels { $script:AllowedChannels }

# Il file com'e, come oggetto (vuoto se non c'e). Un file che non e un oggetto JSON e un errore chiaro.
function Read-RawSettings([string]$DataFolder = (Get-DataFolder)) {
    $p = Get-SettingsPath $DataFolder
    if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{} }
    $text = [IO.File]::ReadAllText($p, [Text.UTF8Encoding]::new($false))
    if ([string]::IsNullOrWhiteSpace($text)) { return [pscustomobject]@{} }
    try { $o = $text | ConvertFrom-StoredJson } catch { throw "impostazioni.json non e un JSON valido ($p): $($_.Exception.Message)" }
    if ($o -isnot [pscustomobject]) { throw "impostazioni.json non e un oggetto JSON ($p)" }
    $o
}

# Le impostazioni validate, con i predefiniti: Canale ($null se non impostato), Automatico (vero se non impostato), Limiti e Supervisore
# (gli override, oggetti anche vuoti).
function Get-Settings([string]$DataFolder = (Get-DataFolder)) {
    $o = Read-RawSettings $DataFolder
    $channel = Get-Field $o 'channel'
    if ($null -ne $channel -and "$channel" -notin $script:AllowedChannels) { throw "impostazioni.json: 'channel' deve essere $($script:AllowedChannels -join ' o '), non '$channel'" }
    $auto = Get-Field $o 'automaticUpdate'
    if ($null -ne $auto -and $auto -isnot [bool]) { throw "impostazioni.json: 'automaticUpdate' deve essere vero o falso" }
    $pause = Get-Field $o 'systemPause'
    if ($null -ne $pause -and $pause -isnot [bool]) { throw "impostazioni.json: 'systemPause' deve essere vero o falso" }
    $sections = @{}
    foreach ($n in $script:OverrideSections) {
        $v = Get-Field $o $script:SectionKeys[$n]
        if ($null -ne $v -and $v -isnot [pscustomobject]) { throw "impostazioni.json: '$($script:SectionKeys[$n])' deve essere un oggetto con le chiavi da cambiare" }
        $sections[$n] = if ($null -ne $v) { $v } else { [pscustomobject]@{} }
    }
    [pscustomobject]@{
        Channel = $(if ($null -ne $channel) { [string]$channel } else { $null })
        Automatic = $(if ($null -ne $auto) { [bool]$auto } else { $true })
        Pause = [bool]$pause
        Limits = $sections['limiti']; Supervisor = $sections['supervisore']
    }
}

# Scrive il file per sostituzione atomica (come gli altri file dati).
function Save-RawSettings($Object, [string]$DataFolder = (Get-DataFolder)) {
    Save-State -State $Object -Path (Get-SettingsPath $DataFolder)
}

# Lettura, modifica e scrittura di impostazioni.json sono un passo solo: la vista (l'interruttore) e il supervisore (la migrazione) lo scrivono da
# processi diversi, e senza un blocco l'ultimo che scrive cancellerebbe la modifica dell'altro. Il blocco e un mutex con il nome derivato dal
# percorso del file (come Get-NomeGiro per il giro dello smistatore).
function Invoke-WithSettingsBlock([string]$DataFolder, [scriptblock]$Action) {
    $key = [IO.Path]::GetFullPath((Get-SettingsPath $DataFolder)).Replace('\', '/').ToLowerInvariant()
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($key))
    $m = [Threading.Mutex]::new($false, 'Global\DevOps.Agents.Impostazioni-' + [Convert]::ToHexString($hash).Substring(0, 16).ToLowerInvariant())
    $taken = $false
    try {
        try { $taken = $m.WaitOne(15000) } catch [Threading.AbandonedMutexException] { $taken = $true }
        if (-not $taken) { throw 'impostazioni.json e bloccato da un altro processo da oltre 15 secondi' }
        & $Action
    }
    finally { if ($taken) { $m.ReleaseMutex() }; $m.Dispose() }
}

# Cambia una chiave di primo livello (canale, aggiornamentoAutomatico) e lascia il resto com'e.
function Set-Setting([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Value, [string]$DataFolder = (Get-DataFolder)) {
    Invoke-WithSettingsBlock $DataFolder {
        $o = Read-RawSettings $DataFolder
        Add-Member -InputObject $o -NotePropertyName $Name -NotePropertyValue $Value -Force
        Save-RawSettings $o $DataFolder
    }
}

# Aggiunge override a una sezione (limiti o supervisore) senza sovrascrivere uno gia presente: chi lo ha scelto a mano vince.
# $Valori e un hashtable chiave -> valore. Ritorna le chiavi davvero aggiunte.
function Add-NewOverrides([Parameter(Mandatory)][ValidateSet('limiti', 'supervisore')][string]$Section, [Parameter(Mandatory)][hashtable]$Values, [string]$DataFolder = (Get-DataFolder)) {
    Invoke-WithSettingsBlock $DataFolder {
        $o = Read-RawSettings $DataFolder
        $s = Get-Field $o $script:SectionKeys[$Section]
        if ($null -eq $s) { $s = [pscustomobject]@{}; Add-Member -InputObject $o -NotePropertyName $script:SectionKeys[$Section] -NotePropertyValue $s }
        $added = @()
        foreach ($k in $Values.Keys) {
            if ($s.PSObject.Properties[$k]) { continue }
            Add-Member -InputObject $s -NotePropertyName $k -NotePropertyValue $Values[$k]
            $added += $k
        }
        if ($added.Count -gt 0) { Save-RawSettings $o $DataFolder }
        $added
    }
}

# Applica gli override di una sezione a un file di config letto: le chiavi di primo livello si sostituiscono. Una chiave che il file non ha
# e un errore (un refuso non deve passare per una chiave valida).
function Merge-OverrideConfig([Parameter(Mandatory)]$Base, [Parameter(Mandatory)]$Override, [Parameter(Mandatory)][string]$Name) {
    foreach ($p in @($Override.PSObject.Properties)) {
        if (-not $Base.PSObject.Properties[$p.Name]) { throw "impostazioni.json: '$Name.$($p.Name)' non esiste in config/$Name.json" }
        Add-Member -InputObject $Base -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force
    }
    $Base
}

# Un file di config con gli override di impostazioni.json applicati, senza validarlo (la validazione e di chi lo usa).
# $Nome: limiti o supervisore. Con $Impostazioni gia lette non rilegge il file.
function Read-ConfigConOverride([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][ValidateSet('limiti', 'supervisore')][string]$Name, [string]$DataFolder = (Get-DataFolder), $TaskSettings = $null) {
    $p = Join-Path $Root "config/$Name.json"
    if (-not (Test-Path -LiteralPath $p)) { throw "File di configurazione mancante: $p" }
    $c = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-StoredJson
    if ($null -eq $TaskSettings) { $TaskSettings = Get-Settings $DataFolder }
    $ov = if ($Name -eq 'limiti') { $TaskSettings.Limits } else { $TaskSettings.Supervisor }
    Merge-OverrideConfig $c $ov $Name | Out-Null
    $c
}

# Due valori letti da JSON sono lo stesso valore? I numeri si confrontano come numeri (1 e 1.0 sono uguali), il resto sul JSON compatto.
function Test-ValueEqual($A, $B) {
    if ($A -is [ValueType] -and $A -isnot [bool] -and $B -is [ValueType] -and $B -isnot [bool]) { return [double]$A -eq [double]$B }
    ($A | ConvertTo-Json -Compress -Depth 10) -eq ($B | ConvertTo-Json -Compress -Depth 10)
}

# Le chiavi di primo livello di un file di config che differiscono dalla versione di riferimento (HEAD): chiave -> valore attuale.
function Get-DifferentKeys([Parameter(Mandatory)]$Current, [Parameter(Mandatory)]$Reference) {
    $r = [ordered]@{}
    foreach ($p in @($Current.PSObject.Properties)) {
        $ref = $Reference.PSObject.Properties[$p.Name]
        if (-not ($ref -and (Test-ValueEqual $p.Value $ref.Value))) { $r[$p.Name] = $p.Value }
    }
    $r
}

Export-ModuleMember -Function Get-SettingsPath, Get-AllowedChannels, Read-RawSettings, Get-Settings, Set-Setting, Add-NewOverrides, Merge-OverrideConfig, Read-ConfigConOverride, Get-DifferentKeys
