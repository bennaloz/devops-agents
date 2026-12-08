Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global

# Il file di stato locale dello smistatore: lettura, scrittura atomica, voci per card, revisioni nostre, mutex del giro.

function Get-DefaultStatePath {
    Join-Path (Get-DataFolder) 'stato.json'
}

function New-CardState {
    [ordered]@{
        lastComment = 0; reviewCycles = 0; consecutiveFailures = 0; handledFailed = $null; retries = 0; retryOf = $null; completePr = $null
        onHoldFor = $null; holdUnderConsideration = $null; donePasses = @(); notices = @(); branch = $null; folder = $null; prId = $null
        runId = $null; runAfterRevision = $null; session = $null; lastRole = $null; lastSession = @{}
        # le chiavi dei lanci del mentore gia fatti (D46): una correzione lo lancia una volta sola
        doneMentors = @()
        # le sessioni dei mentori in corso (id, pid, avvio, inizio...): non sono la sessione della card, che resta una sola
        mentors = @()
    }
}

# Save-Stato sostituisce il file (File.Replace): per un istante il file e bloccato, e chi lo legge proprio allora (la vista,
# card.ps1) riceve un errore di condivisione. Get-Stato riprova per un po' (Tentativi x AttesaMs); se il file resta bloccato
# lancia, e non restituisce mai uno stato vuoto: lo smistatore lo salverebbe al posto di quello vero.
function Get-State {
    [CmdletBinding()]
    param([string]$Path = (Get-DefaultStatePath), [int]$Attempts = 10, [int]$HoldMs = 100)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    for ($i = 1; ; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false)); break }
        catch [System.IO.FileNotFoundException] { return @{} }
        catch [System.IO.IOException] {
            if ($i -ge $Attempts) { throw "stato.json non si legge dopo $Attempts tentativi (bloccato da un altro processo?): $($_.Exception.Message)" }
            Start-Sleep -Milliseconds $HoldMs
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return @{} }
    $t = $text | ConvertFrom-StoredJson -AsHashtable
    if ($null -eq $t) { return @{} }
    $t
}

function Save-State {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [string]$Path = (Get-DefaultStatePath))
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder | Out-Null }
    $json = $State | ConvertTo-Json -Depth 10
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

# D51: quota.json, nella cartella dati, accanto a stato.json. L'ultima lettura dell'uso delle finestre di token e la pausa
# per il limite: letta (ora), fiveHour e sevenDay (utilization, resetsAt), pausaFino (ISO UTC o null), finestraPausa.
# Stesso schema di Get-Stato/Save-Stato: lettura con ritentativi, scrittura per sostituzione del file. Il file che manca
# e una quota vuota.
function Get-DefaultQuotaPath {
    Join-Path (Get-DataFolder) 'quota.json'
}

function Get-Quota {
    [CmdletBinding()]
    param([string]$Path = (Get-DefaultQuotaPath), [int]$Attempts = 10, [int]$HoldMs = 100)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    for ($i = 1; ; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false)); break }
        catch [System.IO.FileNotFoundException] { return @{} }
        catch [System.IO.IOException] {
            if ($i -ge $Attempts) { throw "quota.json non si legge dopo $Attempts tentativi (bloccato da un altro processo?): $($_.Exception.Message)" }
            Start-Sleep -Milliseconds $HoldMs
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return @{} }
    $q = $text | ConvertFrom-StoredJson -AsHashtable
    if ($null -eq $q) { return @{} }
    $q
}

function Save-Quota {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Quota, [string]$Path = (Get-DefaultQuotaPath))
    Save-State -State $Quota -Path $Path
}

# Integrazione di D51 (2026-11-24): soglia-quota.json, nella cartella dati, accanto a quota.json. L'override che Titolare imposta dalla
# vista, valido solo fino al reset settimanale letto in quel momento: soglia (numero o null), ignoraRiserva (bool), fino (resetsAt, ISO UTC),
# impostata (ISO). Non sta nel repo per non sporcare la copia principale. Che sia valido o scaduto, e cosa puo contenere, lo decide
# Decisioni.psm1 (Get-SogliaQuotaEffettiva, Get-OverrideSogliaQuota): qui solo lettura e scrittura. Un file che manca e un override vuoto; uno che non si
# legge (JSON rotto, blocco oltre i tentativi) non lancia: da @{ errore = ... }, e chi decide lo ignora (vale limiti.json).
# L'unico posto dove si scrive il nome del file: chi ha una cartella dati sua (smistatore, supervisore, vista) la passa.
function Get-DefaultQuotaThresholdPath([string]$Folder = (Get-DataFolder)) {
    Join-Path $Folder 'soglia-quota.json'
}

function Get-QuotaThreshold {
    [CmdletBinding()]
    param([string]$Path = (Get-DefaultQuotaThresholdPath), [int]$Attempts = 10, [int]$HoldMs = 100)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    for ($i = 1; ; $i++) {
        try { $text = [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false)); break }
        catch [System.IO.FileNotFoundException] { return @{} }
        catch [System.IO.IOException] {
            if ($i -ge $Attempts) { return @{ error = "soglia-quota.json non si legge dopo $Attempts tentativi: $($_.Exception.Message)" } }
            Start-Sleep -Milliseconds $HoldMs
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return @{} }
    try { $o = $text | ConvertFrom-StoredJson -AsHashtable } catch { return @{ error = "soglia-quota.json non e un JSON valido: $($_.Exception.Message)" } }
    if ($null -eq $o) { return @{} }
    if ($o -isnot [System.Collections.IDictionary]) { return @{ error = 'soglia-quota.json non e un oggetto JSON' } }
    $o
}

function Save-QuotaThreshold {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Override, [string]$Path = (Get-DefaultQuotaThresholdPath))
    Save-State -State $Override -Path $Path
}

function Remove-QuotaThreshold {
    [CmdletBinding()]
    param([string]$Path = (Get-DefaultQuotaThresholdPath))
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
}

# La quota di una sessione finita (dello smistatore o del supervisore: la quota e una sola): l'ultima lettura delle finestre e, se
# la sessione e finita sul limite, la pausa. Vale la pausa piu lunga.
function Update-QuotaFromOutcome($Outcome, $Now, $Limit, $Margin, [string]$Path = (Get-DefaultQuotaPath)) {
    $q = Get-Quota -Path $Path
    if ($null -ne (Get-Field $Outcome 'Quota')) {
        $q['read'] = $Now.ToString('o')
        foreach ($f in @(@('fiveHour', 'five_hour'), @('sevenDay', 'seven_day'))) {
            $w = (Get-Field $Outcome 'Quota')[$f[1]]
            if ($w) { $q[$f[0]] = @{ utilization = $w.Utilization; resetsAt = $(if ($w.ResetsAt) { ([datetime]$w.ResetsAt).ToUniversalTime().ToString('o') } else { $null }) } }
        }
    }
    if ($null -ne $Limit) {
        # Vale la pausa piu lunga: una sessione che si ferma sulle 5 ore dopo un'altra fermata sulla settimana non deve
        # accorciare la pausa (gli agenti ripartirebbero e si fermerebbero di nuovo).
        $new = ([datetime]$Limit.Reset).ToUniversalTime().AddMinutes($Margin)
        $already = ConvertTo-DataUtc (Get-Field $q 'pauseUntil')
        if ($null -eq $already -or $new -gt $already) {
            $q['pauseUntil'] = $new.ToString('o')
            $q['pauseWindow'] = [string]$Limit.Window
        }
    }
    if ($q.Count -gt 0) { Save-Quota -Quota $q -Path $Path }
}

function Get-CardState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][int]$Id)
    $k = "$Id"
    if (-not $State.Contains($k)) { $State[$k] = New-CardState }
    $areaEntry = $State[$k]
    foreach ($field in (New-CardState).GetEnumerator()) {
        if (-not $areaEntry.Contains($field.Key)) { $areaEntry[$field.Key] = $field.Value }
    }
    $areaEntry
}

function Get-OurReviewFiles($Id, $Path) {
    Join-Path (Join-Path (Split-Path -Parent $Path) 'rev-nostre') "$Id.txt"
}

# Le revisioni scritte da noi stanno in un file per card, a sole aggiunte: card.ps1 gira in un processo diverso
# dallo smistatore e due processi che riscrivono lo stesso file si cancellano le scritture.
function Add-OurReview {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][int]$Revision,
        [string]$Path = (Get-DefaultStatePath)
    )
    $f = Get-OurReviewFiles $Id $Path
    $folder = Split-Path -Parent $f
    if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    [IO.File]::AppendAllText($f, "$Revision`n", [Text.UTF8Encoding]::new($false))
}

function Get-OurReviews {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [string]$Path = (Get-DefaultStatePath))
    $f = Get-OurReviewFiles $Id $Path
    if (-not (Test-Path -LiteralPath $f)) { return }
    @(Get-Content -LiteralPath $f | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Select-Object -Unique)
}


# Il registro dell'apprendimento (D46): una riga JSON per evento, nella cartella dati accanto a registro-sessioni.jsonl (che
# resta dei consumi). Solo aggiunta, come rev-nostre: lo scrivono lo smistatore e il mentore in processi diversi, e due
# processi che riscrivono lo stesso file si cancellano le scritture.
# esito e quello della sessione in cui nasce la riga (lo sa chi la chiude): serve a non contare come lezione che ha evitato un
# blocco una lezione applicata in una sessione finita bloccata.
$script:LearningLogName = 'registro-apprendimento.jsonl'

function Add-LearningLine {
    [CmdletBinding()]
    param(
        [string]$DataFolder = (Get-DataFolder),
        [Parameter(Mandatory)][int]$Card,
        [string]$Repo,
        [Parameter(Mandatory)][ValidateSet('blocco', 'onHold', 'correzione', 'lezioneApplicata')][string]$Type,
        [string]$Role,
        [string]$Reason,
        [string]$Lesson,
        [string]$Outcome
    )
    $line = [ordered]@{ data = [datetime]::UtcNow.ToString('o'); card = $Card; repo = $Repo; type = $Type; role = $Role; reason = $Reason; lesson = $Lesson; outcome = $Outcome }
    Add-LogLine (Join-Path $DataFolder $script:LearningLogName) ($line | ConvertTo-Json -Compress)
}

# Lunghezza e ultima modifica del registro: cambiano se e solo se qualcuno ha aggiunto una riga. Chi ricalcola dal registro (la vista)
# lo fa solo quando cambiano. Senza file, vuota.
function Get-LearningLogFingerprint {
    [CmdletBinding()]
    param([string]$DataFolder = (Get-DataFolder))
    $i = Get-Item -LiteralPath (Join-Path $DataFolder $script:LearningLogName) -ErrorAction SilentlyContinue
    if ($null -eq $i) { return '' }
    "$($i.Length)|$($i.LastWriteTimeUtc.Ticks)"
}

# Una riga che non si legge (scritta a meta, o a mano) non ferma chi legge il registro: si salta.
function Get-LearningLines {
    [CmdletBinding()]
    param([string]$DataFolder = (Get-DataFolder))
    $f = Join-Path $DataFolder $script:LearningLogName
    if (-not (Test-Path -LiteralPath $f)) { return }
    # la vista legge mentre lo smistatore aggiunge, e chi scrive tiene il file aperto: lettura condivisa
    foreach ($line in (Read-SharedLines $f)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $line | ConvertFrom-StoredJson -ErrorAction Stop } catch { }
    }
}

# Un giro alla volta: mutex con nome, valido fra processi. Il prefisso Global\ lo rende uno solo anche fra sessioni di
# Windows diverse (operazione pianificata senza utente connesso e lancio a mano). Lo stesso thread puo' riacquisire un mutex che gia' tiene,
# quindi si tiene a parte l'elenco dei nomi presi da questo processo.
$script:TakenCycles = @{}

# Il nome del lucchetto del giro: uno per cartella dati, perche e lo stato che due giri insieme rovinerebbero. Con un
# nome fisso i test, che lanciano lo smistatore su una cartella temporanea, si scontravano con lo smistatore vero.
function Get-CycleName {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DataFolder)
    $key = [IO.Path]::GetFullPath($DataFolder).Replace('\', '/').TrimEnd('/').ToLowerInvariant()
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($key))
    'Global\DevOps.Agents.Smistatore-' + ([Convert]::ToHexString($hash).Substring(0, 16).ToLowerInvariant())
}

function Enter-Cycle {
    [CmdletBinding()]
    param([string]$Name = 'Global\DevOps.Agents.Smistatore')
    if ($script:TakenCycles.Contains($Name)) { return $false }
    $m = [System.Threading.Mutex]::new($false, $Name)
    $taken = $false
    try { $taken = $m.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $taken = $true }   # il giro precedente e' morto senza rilasciare
    if (-not $taken) { $m.Dispose(); return $false }
    $script:TakenCycles[$Name] = $m
    $true
}

function Exit-Cycle {
    [CmdletBinding()]
    param([string]$Name = 'Global\DevOps.Agents.Smistatore')
    if (-not $script:TakenCycles.Contains($Name)) { return }
    $m = $script:TakenCycles[$Name]
    $script:TakenCycles.Remove($Name)
    try { $m.ReleaseMutex() } finally { $m.Dispose() }
}

# Le card con una sessione aperta, dallo stato: una card ha una sessione quando la voce ha il campo 'sessione' valorizzato. E la sola
# definizione di "sessione in corso": la usano lo smistatore (limite di sessioni), la vista, il supervisore e l'aggiornamento della suite.
function Get-CardIdWithSession($State) {
    @(foreach ($k in $State.Keys) { if ($null -ne $State[$k] -and $null -ne $State[$k]['session']) { [int]$k } }) | Sort-Object
}

# I mentori in corso, dallo stato: ogni card ha in `mentori` quelli lanciati e non ancora chiusi (lo smistatore ne toglie uno alla chiusura).
# Sono sessioni di modelli come quelle di `sessione`, e come quelle tengono ferma la suite quando si aggiorna.
function Get-InProgressMentorCount($State) {
    $n = 0
    foreach ($k in $State.Keys) { if ($null -ne $State[$k] -and $State[$k].ContainsKey('mentors')) { $n += @(@($State[$k]['mentors']) | Where-Object { $null -ne $_ }).Count } }
    $n
}

Export-ModuleMember -Function Get-CardIdWithSession, Get-InProgressMentorCount, Get-State, Save-State, Get-CardState, Get-Quota, Save-Quota, Get-DefaultQuotaThresholdPath, Get-QuotaThreshold, Save-QuotaThreshold, Remove-QuotaThreshold, Update-QuotaFromOutcome, Add-OurReview, Get-OurReviews, Add-LearningLine, Get-LearningLines, Get-LearningLogFingerprint, Get-CycleName, Enter-Cycle, Exit-Cycle
