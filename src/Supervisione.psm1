Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Stato.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Decisioni.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Telegram.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Impostazioni.psm1') -Global

# D51: i controlli del supervisore. Ogni controllo e una funzione pura: riceve l'osservazione (quello che src/Supervisore.ps1 ha
# gia letto: attivita pianificate, log, card, ADO...) e restituisce dei problemi, senza toccare ne la rete ne il disco, cosi si
# prova con osservazioni finte. Un problema e @{ Chiave; Urgente; Testo; Azione; Link; DaDiagnosi }: la chiave lo identifica fra
# un giro e l'altro (e il modo di non avvisare due volte), Azione e il gesto esatto che tocca a Titolare, DaDiagnosi dice che
# nessuna regola lo sa spiegare (la diagnosi con il modello arriva con il passo successivo).
#
# L'osservazione (tutte le date in UTC, ogni sezione ha Letto/Errore: una lettura fallita e un problema, non uno stop):
#   Adesso, AvvioPc, UrlBaseCard, UrlOrganizzazione, UrlVista, TagAttesa, Limiti (limiti.json)
#   Smistatore, VistaAttivita: @{ Letto; Errore; Abilitata; Stato; UltimoGiro; Esito }
#   VistaRisponde: bool, VistaErrore
#   Log: @{ Letto; Errore; Righe }    Quota: @{ Letto; Errore; Dati; Override (soglia-quota.json) }    Pat: @{ Letto; Errore; Scadenza }
#   Card: @{ Letto; Errore; Righe (Get-RigaCoda + Url, Firma); FermaDaOre (id -> ore) }
#   Pipeline: @{ Letto; Errore; Attivi; Orchestratori; AgentiPool; Falliti; Errori; Motivi (id run -> testo) }
#   ProgettiMappa, DefinizioniDeploy: i progetti ADO e le pipeline di deploy di config/mappa.json

# ---- configurazione ----------------------------------------------------------------------------------------------

function Get-SupervisorConfig {
    [CmdletBinding()]
    # D53: supervisore.json si legge con gli override di impostazioni.json (cartella dati).
    param([string]$Root = (Split-Path -Parent $PSScriptRoot), [string]$DataFolder = (Get-DataFolder))
    $settings = Get-Settings $DataFolder
    $c = Read-ConfigConOverride -Root $Root -Name 'supervisore' -DataFolder $DataFolder -TaskSettings $settings
    $overrideKeys = @($settings.Supervisor.PSObject.Properties | ForEach-Object Name)
    try { Test-SupervisorConfig $c }
    catch {
        if ($overrideKeys.Count -gt 0) { throw "$($_.Exception.Message) (override in impostazioni.json: $($overrideKeys -join ', '))" }
        throw
    }
    $c
}

# Le regole di validazione di supervisore.json, applicate al valore finale (file del repo con gli override sopra).
function Test-SupervisorConfig($c) {
    foreach ($n in 'intervalMinutes', 'noCycleMinutes', 'consecutiveErrorsByCard', 'noMovementHours', 'queueMinutes', 'dashboardRestartIntervalMinutes',
        'urgentReminderHours', 'diagnosesPerDay', 'patWarningDays', 'dashboardTimeoutSeconds', 'updatesCheckMinutes', 'updateHoldHours') {
        $v = Get-Field $c $n
        if ($null -eq $v -or $v -isnot [ValueType] -or $v -le 0) { throw "supervisore.json: '$n' manca o non e un numero maggiore di zero" }
    }
    if ([string]::IsNullOrWhiteSpace([string](Get-Field $c 'dashboardUrl'))) { throw "supervisore.json: manca 'dashboardUrl'" }
    $schedules = @(Get-Field $c 'summarySchedules')
    if ($schedules.Count -eq 0) { throw "supervisore.json: 'summarySchedules' deve avere almeno un orario" }
    foreach ($o in $schedules) { if ("$o" -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { throw "supervisore.json: l'orario '$o' non e nel formato HH:mm" } }
    # le sole pipeline che il supervisore puo rilanciare (D51): vuoto di default, le aggiunge una persona
    $retryable = Get-Field $c 'retryablePipelines'
    if ($null -eq $retryable -and -not ($c.PSObject.Properties['retryablePipelines'])) { throw "supervisore.json: manca 'retryablePipelines' (anche vuoto)" }
    foreach ($r in @($retryable)) {
        if ($null -eq $r) { continue }
        if ([string]::IsNullOrWhiteSpace([string](Get-Field $r 'project')) -or ([int](Get-Field $r 'definitionId')) -le 0) { throw "supervisore.json: ogni voce di 'retryablePipelines' vuole 'project' e 'definitionId'" }
    }
    # i rilasci in attesa (D51): quando un'area e oltre soglia (card o giorni), predefinita o per area
    $retryable2 = Get-Field $c 'rilasci'
    $thresholds = @(Get-Field $retryable2 'default') + @(@(Get-Field $retryable2 'perArea') | ForEach-Object { if ($_) { $_.PSObject.Properties | ForEach-Object { $_.Value } } })
    if ($null -eq (Get-Field $retryable2 'default')) { throw "supervisore.json: manca 'rilasci.predefinito'" }
    foreach ($threshold in $thresholds) {
        foreach ($n in 'card', 'days') { $v = Get-Field $threshold $n; if ($null -eq $v -or $v -isnot [ValueType] -or $v -le 0) { throw "supervisore.json: 'rilasci' vuole '$n' maggiore di zero (predefinito e perArea)" } }
    }
    $texts = @(Get-Field $c 'infrastructureTexts')
    foreach ($t in $texts) {
        try { [void][regex]::new("$t") } catch { throw "supervisore.json: il testo '$t' di infrastructureTexts non e un'espressione valida" }
    }
}

# ---- aiuti -------------------------------------------------------------------------------------------------------

function New-Problem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Action,
        [string]$Link, [bool]$Urgent = $false, [bool]$FromDiagnosis = $false,
        # una voce raggruppata (i rilasci in attesa): le sue righe, gli elementi che contiene (per accorgersi di uno nuovo) e se si ricorda ogni giorno
        [string[]]$Lines = @(), [string[]]$Elements = @(), [bool]$Remember = $true)
    [pscustomobject]@{ Key = $Key; Urgent = $Urgent; Text = $Text; Action = $Action; Link = $Link; FromDiagnosis = $FromDiagnosis; Lines = @($Lines); Elements = @($Elements); Remember = $Remember }
}

# "da 20 minuti", "da 3 ore", "da 2 giorni".
function Format-Hold([timespan]$Duration) {
    if ($Duration.TotalMinutes -lt 1) { return 'da meno di un minuto' }
    if ($Duration.TotalHours -lt 1) { return "da $([int][math]::Floor($Duration.TotalMinutes)) minuti" }
    if ($Duration.TotalDays -lt 1) { $o = [int][math]::Floor($Duration.TotalHours); return "da $o " + $(if ($o -eq 1) { 'ora' } else { 'ore' }) }
    $g = [int][math]::Floor($Duration.TotalDays)
    "da $g " + $(if ($g -eq 1) { 'giorno' } else { 'giorni' })
}

# Il testo di un errore in una riga sola e senza lunghezze fuori misura.
function Get-ShortLine([string]$Text, [int]$Max = 200) {
    $t = ([regex]::Replace("$Text", '\s+', ' ')).Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    $t
}

# Le righe del log di oggi: data (UTC), livello, testo. Le righe che non cominciano con la data (code di un errore su piu righe) si saltano.
function ConvertFrom-LogLines($Lines) {
    foreach ($r in @($Lines)) {
        $m = [regex]::Match([string]$r, '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\S+) (.*)$')
        if (-not $m.Success) { continue }
        $d = [datetime]::MinValue
        $ok = [datetime]::TryParseExact($m.Groups[1].Value, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)
        [pscustomobject]@{ When = $(if ($ok) { $d.ToUniversalTime() } else { $null }); Level = $m.Groups[2].Value; Text = $m.Groups[3].Value }
    }
}


# Il supervisore ha girato senza buchi negli ultimi minutiSenzaGiro minuti? Serve a distinguere uno smistatore fermo da un PC
# spento o sospeso (dopo una sospensione l'avvio del PC non cambia, e lo smistatore al risveglio sembrerebbe fermo): se anche il
# supervisore non girava, non e un problema. Vale se c'e almeno un'esecuzione precedente nella finestra e ogni esecuzione
# (l'attuale compresa) dista dalla precedente non piu di due intervalli.
function Test-ContinuousSupervisor {
    [CmdletBinding()]
    param([AllowNull()]$Runs, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)]$Config)
    $da = $Now.AddMinutes(-[double]$Config.noCycleMinutes)
    $nella = @(@($Runs) | ForEach-Object { ConvertTo-DataUtc $_ } | Where-Object { $_ -and $_ -ge $da -and $_ -lt $Now } | Sort-Object)
    if ($nella.Count -eq 0) { return $false }
    $all = @($nella) + @($Now)
    for ($i = 1; $i -lt $all.Count; $i++) {
        if (($all[$i] - $all[$i - 1]).TotalMinutes -gt 2 * [double]$Config.intervalMinutes) { return $false }
    }
    $true
}

# ---- sezioni dell'osservazione ------------------------------------------------------------------------------------
# Un problema nasce da una sezione dell'osservazione. Se la sezione non si e letta (Letto = $false) non si sa se il problema c'e
# ancora: resta com'e, non si chiude e non si aggiorna. Le chiavi dei problemi di ogni sezione stanno qui.
$script:ProblemsSections = [ordered]@{
    dispatcher = '^(smistatore-|lettura-smistatore)'
    log        = '^(errore-card-|lettura-log)'
    card       = '^(card-\d+-|ferma-|validazione-lunga-|rilasci$|deploy-test$|lettura-card)'
    pipeline   = '^(approvazione-|coda-|run-fallito-|lettura-pipeline)'
    agenti     = '^(agente-offline-|lettura-agenti)'
    quota      = '^(quota-|lettura-quota)'
    pat        = '^(pat-|lettura-pat)'
}
function Get-ProblemSection([string]$Key) {
    foreach ($n in $script:ProblemsSections.Keys) { if ($Key -match $script:ProblemsSections[$n]) { return $n } }
    $null
}
# Le sezioni che in questo giro non si sono lette.
function Get-UnreadSections($Observation) {
    $o = $Observation; $n = @()
    if (-not $o.Dispatcher.Read) { $n += 'smistatore' }
    if (-not $o.Log.Read) { $n += 'log' }
    if (-not $o.Card.Read) { $n += 'card' }
    $pl = $o.Pipeline
    # un progetto che non risponde lascia la sezione a meta: meglio non chiudere niente
    if (-not $pl.Read -or @($pl.Errors).Count -gt 0) { $n += 'pipeline' }
    if (-not $pl.Read -or -not [bool](Get-Field $pl 'ReadAgents')) { $n += 'agenti' }
    if (-not $o.Quota.Read) { $n += 'quota' }
    if (-not $o.Pat.Read) { $n += 'pat' }
    $n
}

# ---- 1. lo smistatore --------------------------------------------------------------------------------------------

function Get-DispatcherProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Config)
    $o = $Observation; $s = $o.Dispatcher
    if (-not $s.Read) {
        return @(New-Problem 'lettura-smistatore' "Non riesco a leggere l'attivita pianificata dello smistatore: $(Get-ShortLine $s.Error)" 'controlla in Utilita di pianificazione che DevOps.Agents\Smistatore esista; se manca: pwsh -NoProfile -File setup/Install-Attrezzi.ps1 -Pianificazione')
    }
    if (-not $s.Enabled) {
        return @(New-Problem 'smistatore-disabilitato' 'Lo smistatore e disabilitato: nessuna card avanza.' "se non l'hai fermato tu, riabilitalo da Utilita di pianificazione (DevOps.Agents\Smistatore)")
    }
    $problems = @()
    $minutes = [double]$Config.noCycleMinutes
    # un giro in corso non e un giro fermo, a meno che non duri da piu di silenzioMinuti
    $inExecution = [string]$s.State -eq 'Running'
    $limit = if ($inExecution -and $null -ne (Get-Field $o.Limits 'silenceMinutes')) { [math]::Max($minutes, [double]$o.Limits.silenceMinutes) } else { $minutes }
    # un PC acceso da poco non ha ancora avuto il tempo di fare un giro: uno smistatore che non gira a PC spento non e un problema
    $onPc = if ($o.PcStartup) { ($o.Now - $o.PcStartup).TotalMinutes } else { [double]::MaxValue }
    $fromCycle = if ($s.LastCycle) { ($o.Now - $s.LastCycle).TotalMinutes } else { [double]::MaxValue }
    if ($onPc -gt $minutes -and $fromCycle -gt $limit -and (Test-ContinuousSupervisor $o.PreviousRuns $o.Now $Config)) {
        $when = if ($s.LastCycle) { "ultimo giro alle $($s.LastCycle.ToLocalTime().ToString('HH:mm'))" } else { 'nessun giro registrato' }
        $problems += New-Problem 'smistatore-fermo' "Lo smistatore non gira da piu di $([int]$limit) minuti ($when)." "apri Utilita di pianificazione, controlla DevOps.Agents\Smistatore (stato: $($s.State)) e il log di oggi; avvialo a mano se serve" -Urgent $true
    }
    # Lo smistatore chiude con codice 0 anche quando il giro si interrompe: l'errore a ogni giro si vede nel log, non nel codice.
    # Un 401 ha il suo problema (il PAT): qui non si conta.
    $reInt = Get-LogLineRegex 'GiroInterrotto'; $stopRe = Get-LogLineRegex 'GiroFermato'; $rePat = Get-RejectedPatRegex
    $interrupted = @(ConvertFrom-LogLines $o.Log.Lines | Where-Object {
        $_.When -and ($o.Now - $_.When).TotalMinutes -le $minutes -and ($_.Text -match $reInt -or $_.Text -match $stopRe) -and $_.Text -notmatch $rePat })
    if ($interrupted.Count -ge 2) {
        $last = Get-ShortLine $interrupted[-1].Text 220
        $problems += New-Problem 'smistatore-giro-interrotto' "Il giro dello smistatore si interrompe a ogni giro ($($interrupted.Count) volte negli ultimi $($Config.noCycleMinutes) minuti): $last" 'leggi le righe ERRORE del log di oggi (cartella dati, log/smistatore-AAAA-MM-GG.log) e correggi la causa' -Urgent $true -FromDiagnosis $true
    }
    # il codice di uscita dell'attivita e solo un segnale in piu. 267009 e 267011: in esecuzione e mai partita, non sono errori
    if ($s.LastCycle -and $s.Outcome -ne 0 -and $s.Outcome -notin 267009, 267011) {
        $latestItems = @(ConvertFrom-LogLines $o.Log.Lines | Where-Object { $_.Level -eq 'ERRORE' } | Select-Object -Last 3 | ForEach-Object { Get-ShortLine $_.Text 160 })
        $queue = if ($latestItems.Count -gt 0) { " Ultimi errori: $($latestItems -join ' | ')" } else { '' }
        $problems += New-Problem 'smistatore-errore' "Il giro dello smistatore esce con errore (codice $($s.Outcome)).$queue" 'leggi il log di oggi (cartella dati, log/smistatore-AAAA-MM-GG.log) e correggi la causa' -Urgent $true
    }
    $problems
}

# ---- 2. errore ripetuto su una card ------------------------------------------------------------------------------

# Dal log di oggi: per ogni card, quante volte di fila lo smistatore l'ha saltata per errore (lettura non riuscita o azione fallita)
# senza altro che la riguardasse in mezzo. Le righe dell'on-hold sono la conseguenza di un'azione fallita e non spezzano la serie.
# I testi sono i modelli di Comune.psm1, gli stessi con cui li scrive lo smistatore.
function Get-ConsecutiveErrorsByCard($LogLines) {
    $readingRe = Get-LogLineRegex 'LetturaNonRiuscita'; $actionRe = Get-LogLineRegex 'AzioneFallita'
    $reOnHold = Get-LogLineRegex 'OnHold'; $reOnHoldKo = Get-LogLineRegex 'OnHoldFallito'
    $count = @{}; $last = @{}
    foreach ($r in @(ConvertFrom-LogLines $LogLines)) {
        if ($r.Text -match $readingRe) { $id = $Matches[1]; $msg = "lettura non riuscita: $($Matches[2])" }
        elseif ($r.Text -match $actionRe) { $id = $Matches[1]; $msg = "l'azione $($Matches[2]) e fallita: $($Matches[3])" }
        elseif ($r.Text -match $reOnHold -or $r.Text -match $reOnHoldKo) { continue }
        elseif ($r.Text -match '^card (\d+): ') { $count[$Matches[1]] = 0; continue }
        else { continue }
        $count[$id] = 1 + $(if ($count.ContainsKey($id)) { $count[$id] } else { 0 }); $last[$id] = $msg
    }
    foreach ($id in $count.Keys) { if ($count[$id] -gt 0) { [pscustomobject]@{ Card = [int]$id; Times = $count[$id]; Last = $last[$id] } } }
}

function Get-CardErrorProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Config)
    $o = $Observation
    if (-not $o.Log.Read) { return @(New-Problem 'lettura-log' "Non riesco a leggere il log di oggi: $(Get-ShortLine $o.Log.Error)" 'controlla che la cartella dati e il suo log siano leggibili') }
    foreach ($e in @(Get-ConsecutiveErrorsByCard $o.Log.Lines | Where-Object { $_.Times -ge $Config.consecutiveErrorsByCard } | Sort-Object Card)) {
        New-Problem "errore-card-$($e.Card)" "La card $($e.Card) e stata saltata dallo smistatore per errore in $($e.Times) giri di fila: $(Get-ShortLine $e.Last)" "guarda le righe della card $($e.Card) nel log di oggi e correggi la causa negli attrezzi" "$($o.UrlBaseCard)$($e.Card)" -FromDiagnosis $true
    }
}

# ---- 3. la vista -------------------------------------------------------------------------------------------------

# La vista e "giu" dopo due mancate risposte di fila (VistaMancate, contate in supervisore.json): una sola puo essere un attimo.
# Il gesto (riavviare l'attivita) lo decide Get-GestiSupervisore; il problema resta aperto finche la vista non risponde di nuovo, e non
# si chiude e riapre a ogni riavvio.
function Get-DashboardProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Config)
    $o = $Observation
    if ($o.DashboardResponds -or [int]$o.DashboardMissed -lt 2) { return @() }
    $activity = $o.DashboardActivity
    if ($activity.Read -and -not $activity.Enabled) {
        return @(New-Problem 'vista-giu' "La vista non risponde su $($o.DashboardUrl) e la sua attivita e disabilitata." 'se non l''hai fermata tu, riabilitala da Utilita di pianificazione (DevOps.Agents\Vista)')
    }
    @(New-Problem 'vista-giu' "La vista non risponde su $($o.DashboardUrl) da $($o.DashboardMissed) controlli ($(Get-ShortLine $o.DashboardError 120))." 'avvia a mano l''attivita DevOps.Agents\Vista da Utilita di pianificazione, o lancia pwsh -NoProfile -File src/Vista.ps1 -Html -Segui')
}

# ---- 4. le card ---------------------------------------------------------------------------------------------------

# La firma di una card senza sessione: se non cambia, la card non si e mossa (stato ADO, ultima sessione, motivo dell'attesa, PR).
function Get-CardSignature($Line, $Sc) {
    $us = if ($null -ne $Sc) { Get-Field $Sc 'lastSession' } else { $null }
    $pr = Get-Field $Line 'Pr'
    $prParts = if ($pr) { "$(Get-Field $pr 'Id'):$(Get-Field $pr 'Validation')" } else { '' }
    "$(Get-Field $Line 'State')|$(if ($us) { $us | ConvertTo-Json -Compress -Depth 6 } else { '' })|$(if ($null -ne $Sc) { Get-Field $Sc 'onHoldFor' } else { '' })|$prParts"
}

# Aggiorna le firme (id -> @{ firma; dal }) con le righe di adesso e dice da quante ore ogni card e ferma sulla stessa firma.
# Una card che non c'e piu fra le righe (ha una sessione, e passata a un altro) esce dalle firme.
function Update-CardSignatures {
    [CmdletBinding()]
    param([AllowNull()]$Signatures, [Parameter(Mandatory)][AllowEmptyCollection()]$Lines, [Parameter(Mandatory)][datetime]$Now)
    $new = @{}; $hours = @{}
    foreach ($r in @($Lines | Where-Object { $null -ne $_ })) {
        $k = "$($r.Id)"
        $prima = Get-Field $Signatures $k
        $dal = $Now
        if ($prima -and (Get-Field $prima 'signature') -ceq [string]$r.Signature) { $dal = (ConvertTo-DataUtc (Get-Field $prima 'dal')); if (-not $dal) { $dal = $Now } }
        $new[$k] = @{ signature = [string]$r.Signature; dal = $dal.ToString('o') }
        $hours[$k] = ($Now - $dal).TotalHours
    }
    @{ Signatures = $new; StopsForHours = $hours }
}

# Un on-hold nato da un esito "bloccato" (Titolare, 2026-11-24, card 56): se la sessione finita per ultima sulla card e del
# collaudatore o del responsabile con esito bloccato, chi aveva il contesto ha gia scritto perche e cosa serve. Restituisce
# @{ Ruolo; Righe } con il resoconto ripulito in righe (al piu $Max), $null se l'ultima sessione non e un bloccato di quei due.
# Righe vuote: il resoconto non c'e (la voce va alla diagnosi del modello).
# Un on-hold messo da Close-Sessione (causaAttesa: scritture, silenzio, morta, fallita) non e nato dal bloccato, anche se
# l'ultima sessione ha scritto ESITO=bloccato: lo dice il suo commento, non il resoconto. Le attese di Decisioni, compresa la
# chiusura della passata D42, lasciano causaAttesa vuota. La sessione senza fine conta dal suo inizio, come in Decisioni.
function Get-BlockedReport($Sc, [int]$Max = 12) {
    if (Get-Field $Sc 'holdCause') { return $null }
    $u = Get-LastCardSession $Sc
    $latest = Get-Field $u 'Session'; $last = Get-Field $u 'Role'
    if ($null -eq $latest -or $last -notin 'collaudatore', 'responsabile' -or "$(Get-Field $latest 'outcome')" -ne 'bloccato') { return $null }
    # Via i blocchi di codice recintati (log, stack: non vanno su Telegram) e il markdown di righe e grassetto; il testo fra
    # apici inversi resta intero (nomi di pipeline e parametri sono il cuore dei passi), niente riga ESITO.
    $text = [regex]::Replace([string](Get-Field $latest 'text'), '(?s)(`{3}|~{3}).*?(\1|\z)', "`n")
    $lines = @($text -split '\r?\n' | ForEach-Object {
            $t = $_ -replace '^\s*(#{1,6}\s+|>\s*|[-+*•]\s+)', ''
            $t = [regex]::Replace($t, '`([^`]*)`|\*\*|__', { param($m) $m.Groups[1].Value })
            $t = $t -replace '\[([^\]]+)\]\(([^)]+)\)', '$1 ($2)'
            $t = ([regex]::Replace($t, '\s+', ' ')).Trim()
            if ($t -and $t -notmatch '^ESITO=') { $t }
        } | Select-Object -First $Max)
    @{ Role = $last; Lines = $lines }
}

function Get-CardProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Config)
    $o = $Observation; $c = $o.Card
    # senza il PAT dello smistatore non si legge niente: il problema e il PAT, non le card
    if ([bool](Get-Field $o 'SenzaPat')) { return @() }
    if (-not $c.Read) { return @(New-Problem 'lettura-card' "Non riesco a leggere le card: $(Get-ShortLine $c.Error)" 'controlla l''accesso ad Azure DevOps e il log di oggi') }
    $releases = @(); $deployTest = @(); $closingsInDraft = @{}
    # D57: per ogni card, le card che la aspettano come predecessore (il motivo 'predecessori'): la voce del suo on-hold le nomina
    $wait = @{}
    foreach ($r in @($c.Lines | Where-Object { $null -ne $_ })) {
        $m = Get-Field $r 'Reason'
        if (-not $m -or (Get-Field $m 'Type') -ne 'predecessori') { continue }
        foreach ($p in @(Get-Field $m 'Predecessors') | Where-Object { $null -ne $_ }) {
            $k = "$([int](Get-Field $p 'Id'))"
            if (-not $wait.ContainsKey($k)) { $wait[$k] = @() }
            $wait[$k] += [int]$r.Id
        }
    }
    foreach ($r in @($c.Lines | Where-Object { $null -ne $_ })) {
        $activity = $r.Activity
        $title = Get-ShortLine $r.Title 70
        # D52: la card di chiusura in Draft non la legge nessuno (non e fra le card attive): lo dicono le sorelle In feature branch con il motivo
        # chiusuraInBozza, e una persona deve spostarla in New. Una voce per card di chiusura, qualunque sia il numero di sorelle che lo dicono.
        $reason = Get-Field $r 'Reason'
        if ($reason -and (Get-Field $reason 'Type') -eq 'chiusuraInBozza') {
            $closingId = [int](Get-Field $reason 'Closing')
            if (-not $closingsInDraft.ContainsKey("$closingId")) {
                $closingsInDraft["$closingId"] = $true
                New-Problem "chiusura-$closingId-bozza" "La card di chiusura #$closingId e in Draft e le sorelle della funzionalita sono tutte unite nel ramo: aspetta te." ([string](Get-Field $reason 'ManualAction')) "$($o.UrlBaseCard)$closingId"
            }
            continue
        }
        # un on-hold che lo smistatore sta per togliere da solo non e una cosa per una persona
        if ($activity -and -not [bool](Get-Field $r 'TogliAttesa')) {
            # le card da rilasciare non sono una voce ciascuna: una voce sola per tutte (Get-ProblemaRilasci)
            if ($activity.Activity -eq 'rilascia') { $releases += $r; continue }
            # D61: le card unite che aspettano un deploy di develop in Test: una voce sola, il gesto e uno per tutte
            if ($activity.Activity -eq 'deployTest') { $deployTest += $r; continue }
            # on-hold nato da un bloccato del collaudatore o del responsabile: non la regola generica ("togli il tag", che
            # riprende la sessione e la riblocca) ma il suo resoconto; senza resoconto la diagnosi del modello
            $blocked = Get-Field $r 'Blocked'
            # D57: la sezione "Cosa fare" di Set-InAttesa: il gesto e l'azione, il resto sono le righe, con le card che la aspettano.
            # Un bloccato con resoconto ma senza le righe "Per Titolare:" del ruolo resta al resoconto, che dice piu del predefinito.
            $whatToDo = @(Get-Field $r 'WhatToDo' | Where-Object { $_ })
            $directions = Get-Field $r 'Directions'
            $onlyReport = $blocked -and @($blocked.Lines).Count -gt 0 -and (Get-Field $directions 'Source') -ne 'agente'
            if ($activity.Activity -eq 'sblocca' -and $whatToDo.Count -gt 0 -and -not $onlyReport) {
                $lines = @($whatToDo | Select-Object -Skip 1)
                $dependents = @($wait["$($r.Id)"])
                if ($dependents.Count -gt 0) { $lines += "Tiene ferme anche: $(($dependents | ForEach-Object { "#$_" }) -join ', ')" }
                New-Problem "card-$($r.Id)-sblocca" "Card #$($r.Id) ($title): in on-hold" ([string](Get-Field $directions 'ManualAction')) $r.Url -Lines $lines
                continue
            }
            if ($activity.Activity -eq 'sblocca' -and $blocked) {
                $who = [string]$blocked.Role
                $lines = @($blocked.Lines)
                if ($lines.Count -gt 0) {
                    New-Problem "card-$($r.Id)-bloccato" "Card #$($r.Id) ($title): in on-hold, il $who ha chiuso bloccato e ha scritto cosa serve" "fai i passi del $who (qui sotto e nel suo commento sulla card) e togli il tag $($o.TagOnHold) solo dopo" $r.Url -Lines $lines
                }
                else {
                    # chiave sua: una diagnosi conservata (Sync-DiagnosiConservate) non si riattacca alla voce con il resoconto
                    New-Problem "card-$($r.Id)-bloccato-senza-resoconto" "Card #$($r.Id) ($title): in on-hold, il $who ha chiuso bloccato senza resoconto" "leggi i commenti della card e risolvi la causa prima di togliere il tag $($o.TagOnHold)" $r.Url -FromDiagnosis $true
                }
                continue
            }
            $action = switch ($activity.Activity) {
                'sblocca' { "risolvi la causa e togli il tag $($o.TagOnHold) dalla card" }
                'prova' { 'prova la card in Test e scrivi l''esito in un commento sulla card' }
                'rispondi' { 'rispondi alla domanda del responsabile con un commento sulla card' }
                'rilascia' { 'rilascia la card in produzione' }
                default { 'apri la card' }
            }
            New-Problem "card-$($r.Id)-$($activity.Activity)" "Card #$($r.Id) ($title): $($activity.Text)" $action $r.Url
            continue
        }
        # La validazione della PR in corso da troppo dopo la fine di dev: lo smistatore ne fa un avviso sulla card (Decisioni,
        # validazioneLunga), che non arriva piu su Telegram. Stesso dato: il limite e validazioneMinuti, il punto di partenza la fine
        # dell'ultima sessione.
        $pr = $r.Pr
        $end = Get-Field $r 'EndValidation'
        $valLimit = Get-Field $o.Limits 'validationMinutes'
        if ($pr -and $pr.Validation -eq 'inCorso' -and $end -and $valLimit -and ($o.Now - $end).TotalMinutes -gt [double]$valLimit) {
            New-Problem "validazione-lunga-$($r.Id)" "La validazione della PR della card #$($r.Id) ($title) e in corso da piu di $valLimit minuti dalla fine di dev." 'apri il log della build: e bloccata o l''esito non si legge' $(if ($pr.UrlLog) { [string]$pr.UrlLog } else { $r.Url })
        }
        if ($activity) { continue }
        # senza on-hold, sessione, azioni, motivo ne gesto da una persona: nessuna regola la spiega. Le card che aspettano un
        # motivo noto (predecessori, limiti, quota) hanno un motivo e non arrivano qui.
        $hours = if ($c.StopsForHours -and $c.StopsForHours.ContainsKey("$($r.Id)")) { [double]$c.StopsForHours["$($r.Id)"] } else { 0 }
        # D52: una card In feature branch, o la chiusura che aspetta il resto della funzionalita, sta dove deve (AspettaFunzionalita, da Get-RigaCoda)
        if (-not $r.Error -and -not $r.ManualAction -and -not $r.Reason -and -not [bool](Get-Field $r 'WaitForFeatureGroup') -and [int]$r.Actions -eq 0 -and $hours -ge $Config.noMovementHours) {
            New-Problem "ferma-$($r.Id)" "La card #$($r.Id) ($title) e ferma da $([int][math]::Floor($hours)) ore in $($r.State) e nessuna regola dice perche." 'apri la card e guarda perche non si muove' $r.Url -FromDiagnosis $true
        }
    }
    if ($releases.Count -gt 0) { Get-ReleasesProblem -Lines $releases -Config $Config -Now $o.Now }
    if ($deployTest.Count -gt 0) { Get-DeployTestProblem -Lines $deployTest }
}

# D61: le card unite in develop che aspettano un deploy di develop in Test, come una voce sola (chiave deploy-test): il deploy lo lancia
# Titolare, uno per tutte. Una riga per card; la voce torna quando ne arriva una nuova (Elementi), non si ricorda ogni giorno.
function Get-DeployTestProblem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()]$Lines)
    $card = @($Lines | Where-Object { $null -ne $_ } | Sort-Object { [int]$_.Id })
    $entryLines = @($card | ForEach-Object { "#$($_.Id) $(Get-ShortLine ([string](Get-Field $_ 'Title')) 70)" })
    $n = $card.Count
    $text = if ($n -eq 1) { "La card #$($card[0].Id) e unita in develop e aspetta un deploy di develop in Test." }
             else { "$n card unite in develop aspettano un deploy di develop in Test: $((@($card | ForEach-Object { "#$($_.Id)" })) -join ', ')." }
    New-Problem 'deploy-test' $text 'lancia il deploy di develop in Test: lo smistatore porta le card in Ready to release quando e riuscito' ([string](Get-Field $card[0] 'Url')) `
        -Lines $entryLines -Elements @($card | ForEach-Object { "$($_.Id)" }) -Remember $false
}

# Da quando una card in attesa di rilascio e li: l'ingresso nello stato dalla storia (InStatoDa) se l'istantanea lo ha, altrimenti il
# primo visto del supervisore (rilasciVisti in supervisore.json).
function Set-ReleasesFrom {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][AllowEmptyCollection()]$Lines, [Parameter(Mandatory)][datetime]$Now)
    $see = Get-Field $Supervisor 'seenReleases'
    if ($null -eq $see) { $see = @{} }
    $time = @{}
    foreach ($r in @($Lines | Where-Object { $_ -and (Get-Field (Get-Field $_ 'Activity') 'Activity') -eq 'rilascia' })) {
        $k = "$($r.Id)"
        $seen = if ($see.ContainsKey($k)) { ConvertTo-DataUtc $see[$k] } else { $null }
        if (-not $seen) { $seen = $Now }
        $time[$k] = $seen.ToString('o')
        if (-not (Get-Field $r 'InStateSince')) { Add-Member -InputObject $r -NotePropertyName InStateSince -NotePropertyValue $seen -Force }
    }
    $Supervisor['seenReleases'] = $time
}

# I rilasci in attesa come una voce sola (chiave rilasci): una riga per area, con quante card, i loro numeri e da quanti giorni aspetta
# la piu vecchia. Un'area e oltre soglia se ha almeno `card` card o la piu vecchia aspetta da `giorni` giorni (rilasci.predefinito,
# o rilasci.perArea per quell'area): la riga lo dice ("OLTRE SOGLIA" e il motivo) e va in cima. Non e mai un urgente. La voce si
# ricorda ogni giorno solo se almeno un'area e oltre soglia; una card nuova la fa ricomparire (Elementi).
# Le aree dei rilasci in attesa, con le soglie: per ogni area le sue card (Id, Titolo, Url), da quanti giorni aspetta la piu vecchia e
# se e oltre soglia per numero di card, per giorni o per tutti e due. In ordine: prima le oltre soglia, poi le piu numerose.
function Get-ReleaseGroups {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Lines, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][datetime]$Now)
    $retryable = Get-Field $Config 'rilasci'
    $pre = Get-Field $retryable 'default'
    $preThreshold = @{ card = $(if ($pre) { [int]$pre.card } else { 5 }); days = $(if ($pre) { [int]$pre.days } else { 7 }) }
    $perArea = Get-Field $retryable 'perArea'
    $groups = foreach ($g in @($Lines | Group-Object { [string](Get-Field $_ 'Area') })) {
        $area = if ($g.Name) { $g.Name } else { '(area sconosciuta)' }
        $threshold = if ($g.Name) { Get-Field $perArea $g.Name } else { $null }
        $maxCard = if ($threshold) { [int]$threshold.card } else { $preThreshold.card }
        $maxDays = if ($threshold) { [int]$threshold.days } else { $preThreshold.days }
        $days = 0
        foreach ($r in $g.Group) { $da = Get-Field $r 'InStateSince'; if ($da) { $days = [math]::Max($days, [int][math]::Floor(($Now - $da).TotalDays)) } }
        # D52: le card di una funzionalita sono una voce sola (Id = la Feature, con il numero delle sue card nel titolo): vanno in produzione insieme
        $entries = [System.Collections.Generic.List[object]]::new()
        foreach ($r in $g.Group) {
            $fun = Get-Field $r 'FeatureGroup'
            if ($null -eq $fun) { $entries.Add([pscustomobject]@{ Id = [int]$r.Id; Title = [string](Get-Field $r 'Title'); Url = [string](Get-Field $r 'Url'); FeatureGroup = $false; Numero = 1 }); continue }
            $existing = $entries | Where-Object { $_.FeatureGroup -and $_.Id -eq [int]$fun.Feature } | Select-Object -First 1
            if ($existing) { $existing.Numero++; continue }
            # il link e quello della Feature: se la riga non lo porta resta vuoto, non si ripiega sul link di una sua card
            $entries.Add([pscustomobject]@{ Id = [int]$fun.Feature; Title = [string]$fun.Title; Url = [string](Get-Field $r 'UrlFeature'); FeatureGroup = $true; Numero = 1 })
        }
        foreach ($v in $entries) { if ($v.FeatureGroup) { $v.Title = "$($v.Title) ($($v.Numero) card)" } }
        $card = @($entries | Sort-Object { [int]$_.Id })
        $nCard = 0; foreach ($v in $card) { $nCard += [int]$v.Numero }
        [pscustomobject]@{ Area = $area; Card = $card; CardNumber = $nCard; Days = $days; MaxCard = $maxCard; MaxDays = $maxDays
            OltreCard = ($card.Count -ge $maxCard); BeyondDays = ($days -ge $maxDays) }
    }
    $ordered = @($groups | ForEach-Object { Add-Member -InputObject $_ -NotePropertyName Oltre -NotePropertyValue ($_.OltreCard -or $_.BeyondDays) -PassThru } |
        Sort-Object @{ Expression = { -[int]$_.Oltre } }, @{ Expression = { -$_.Card.Count } }, Area)
    $ordered
}

# I rilasci in attesa come una voce sola (chiave rilasci): una riga per area, con quante card, i loro numeri e da quanti giorni aspetta
# la piu vecchia. Un'area e oltre soglia se ha almeno `card` card o la piu vecchia aspetta da `giorni` giorni (rilasci.predefinito,
# o rilasci.perArea per quell'area): la riga lo dice ("OLTRE SOGLIA" e il motivo) e va in cima. Non e mai un urgente. La voce si
# ricorda ogni giorno solo se almeno un'area e oltre soglia; una card nuova la fa ricomparire (Elementi). Le righe sono per il log e
# per -WhatIf: il messaggio nel topic Rilasci si compone da Get-GruppiRilasci (Format-RilasciTelegram).
function Get-ReleasesProblem {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Lines, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][datetime]$Now)
    $ordered = @(Get-ReleaseGroups -Lines $Lines -Config $Config -Now $Now)
    $entryLines = foreach ($g in $ordered) {
        $da = if ($g.Days -eq 0) { 'da meno di un giorno' } elseif ($g.Days -eq 1) { 'da 1 giorno' } else { "da $($g.Days) giorni" }
        $line = "$($g.Area): $($g.Card.Count) card ($(($g.Card | ForEach-Object { if ($_.FeatureGroup) { "funzionalita #$($_.Id) ($($_.Numero) card)" } else { "#$($_.Id)" } }) -join ', ')), la piu vecchia aspetta $da"
        if ($g.Oltre) {
            $reasons = @(); if ($g.OltreCard) { $reasons += "$($g.Card.Count) card (soglia $($g.MaxCard))" }; if ($g.BeyondDays) { $reasons += "$($g.Days) giorni (soglia $($g.MaxDays))" }
            $line = "OLTRE SOGLIA - $line - $($reasons -join ' e ')"
        }
        $line
    }
    $oltre = @($ordered | Where-Object Oltre).Count
    $all = 0; $entries = 0; foreach ($g in $ordered) { $all += [int]$g.CardNumber; $entries += @($g.Card).Count }
    $text = "Rilasci in attesa: $all card in $(@($ordered).Count) " + $(if (@($ordered).Count -eq 1) { 'area' } else { 'aree' }) + $(
        # le voci si dicono solo quando non sono le card (una funzionalita e una voce con piu card)
        $parts = @(); if ($entries -ne $all) { $parts += "$entries $(if ($entries -eq 1) { 'voce' } else { 'voci' })" }; if ($oltre -gt 0) { $parts += "$oltre oltre soglia" }
        if ($parts.Count -gt 0) { " ($($parts -join ', '))" } else { '' })
    $prima = @($Lines)[0]
    $url = if (Get-Field $prima 'FeatureGroup') { Get-Field $prima 'UrlFeature' } else { Get-Field $prima 'Url' }
    # Gruppi non finisce in supervisore.json: serve al giro che sta girando, per il messaggio nel topic Rilasci
    $p = New-Problem 'rilasci' $text 'rilascia in produzione le card pronte, a partire dalle aree oltre soglia' ([string]$url) -Lines @($entryLines) -Elements @($ordered | ForEach-Object { $_.Card } | ForEach-Object { if ($_.FeatureGroup) { "f$($_.Id)" } else { "$($_.Id)" } }) -Remember ($oltre -gt 0)
    Add-Member -InputObject $p -NotePropertyName Groups -NotePropertyValue @($ordered) -PassThru
}
# ---- 5. le pipeline ----------------------------------------------------------------------------------------------

function Test-InfrastructureFailure([string]$Reason, $Config) {
    if ([string]::IsNullOrWhiteSpace($Reason)) { return $false }
    foreach ($t in @($Config.infrastructureTexts)) { if ($Reason -match "(?i)$t") { return $true } }
    $false
}

# I run falliti che il supervisore guarda: pipeline dei repo della mappa, solo esito failed, mai una validazione di PR (le
# gestisce D38), mai un rilascio o una pipeline di deploy (nessuno tocca il deploy), mai un ramo di una card (feature/, fix/).
function Select-FailuresToExamine {
    [CmdletBinding()]
    param([AllowNull()]$Failed, [Parameter(Mandatory)]$MapProjects, $DeployDefinitions = @())
    @(@($Failed) | Where-Object {
        $null -ne $_ -and $_.Outcome -eq 'failed' -and $_.Project -in @($MapProjects) -and
        $_.Type -notin 'pr', 'rilascio' -and [int]$_.DefinitionId -notin @($DeployDefinitions | ForEach-Object { [int]$_ }) -and
        $_.Pipeline -notmatch '(?i)orchestrator|deploy|release|rilascio' -and $_.Branch -notmatch '^(feature|fix)/'
    })
}

# La chiave con cui l'osservazione ricorda l'ultimo run di una definizione su un ramo.
function Get-LastRunKey($Run) { "$($Run.Project)|$($Run.DefinitionId)|$($Run.Branch)" }

# Come stanno i run falliti che il supervisore guarda (Select-FallitiDaEsaminare):
#   Rilanciabili   fallito per infrastruttura, definizione in pipelineRilanciabili, ramo develop (mai main), ed e l'ultimo run di quella
#                  definizione e di quel ramo; non gia rilanciato, e non e esso stesso un nostro rilancio
#   DaConfigurare  fallito per infrastruttura, ma non rilanciabile: si potrebbe rilanciare (aggiungere la pipeline a pipelineRilanciabili)
#                  o va fatto a mano (altro ramo)
#   Ripetuti       un nostro rilancio fallito di nuovo per infrastruttura
#   SenzaCausa     fallito senza una causa che si riconosca: da diagnosi
#   Superati       un run piu recente della stessa definizione e dello stesso ramo e riuscito: non c'e piu niente da dire
#   GiaRilanciati  rilanciati da noi (una volta per run)
function Get-InfrastructureFailures {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Config)
    $p = $Observation.Pipeline
    $retried = Get-Field $Supervisor.remedies 'retried'
    if ($null -eq $retried) { $retried = @{} }
    $newOur = @(@($retried.Keys) | ForEach-Object { "$(Get-Field $retried[$_] 'fresh')" } | Where-Object { $_ })
    $last = Get-Field $p 'Last'
    $list = @(Get-Field $Config 'retryablePipelines' | Where-Object { $null -ne $_ })
    $r = [ordered]@{ Retryable = @(); ToConfigure = @(); Repeated = @(); WithoutCause = @(); Exceeded = @(); AlreadyRetried = @() }
    foreach ($f in @(Select-FailuresToExamine $p.Failed $Observation.MapProjects $Observation.DeployDefinitions)) {
        $lastOne = if ($last) { Get-Field $last (Get-LastRunKey $f) } else { $null }
        if ($lastOne -and [int]$lastOne.Id -gt [int]$f.Id -and [string]$lastOne.Outcome -eq 'succeeded') { $r.Exceeded += $f; continue }
        $reason = if ($p.Reasons -and $p.Reasons.ContainsKey("$($f.Id)")) { [string]$p.Reasons["$($f.Id)"] } else { $null }
        if (-not (Test-InfrastructureFailure $reason $Config)) { $r.WithoutCause += $f; continue }
        if ($retried.Contains("$($f.Id)")) { $r.AlreadyRetried += $f; continue }
        if ("$($f.Id)" -in $newOur) { $r.Repeated += $f; continue }
        $inList = @($list | Where-Object { [string]$_.project -eq [string]$f.Project -and [int]$_.definitionId -eq [int]$f.DefinitionId }).Count -gt 0
        $branchLast = $lastOne -and [int]$lastOne.Id -eq [int]$f.Id
        if ($inList -and [string]$f.Branch -eq 'develop' -and $branchLast) { $r.Retryable += $f } else { $r.ToConfigure += $f }
    }
    [pscustomobject]$r
}

function Get-PipelineProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Config)
    $o = $Observation; $p = $o.Pipeline
    if ([bool](Get-Field $o 'SenzaPat')) { return @() }
    if (-not $p.Read) { return @(New-Problem 'lettura-pipeline' "Non riesco a leggere le pipeline di Azure DevOps: $(Get-ShortLine $p.Error)" 'controlla l''accesso ad Azure DevOps e il log di oggi') }
    if (@($p.Errors).Count -gt 0) {
        New-Problem 'lettura-pipeline-progetti' "Non riesco a leggere le pipeline di alcuni progetti: $(Get-ShortLine (@($p.Errors) | Select-Object -First 2 | Out-String) 240)" 'controlla l''accesso ad Azure DevOps e il log di oggi'
    }
    if (-not [bool](Get-Field $p 'ReadAgents')) {
        New-Problem 'lettura-agenti' "Non riesco a leggere gli agenti dei pool interni: $(Get-ShortLine (@(Get-Field $p 'AgentsErrors') | Select-Object -First 2 | Out-String) 240)" 'controlla che il PAT dello smistatore abbia il permesso sui pool di agenti'
    }
    $all = @(@($p.Active) + @($p.Orchestrators) | Where-Object { $null -ne $_ })
    foreach ($r in @($all | Where-Object { $_.State -eq 'inAttesa' })) {
        $phase = if ($r.Phase) { " (fase $($r.Phase))" } else { '' }
        New-Problem "approvazione-$($r.Id)" "Il run $($r.Pipeline) sul ramo $($r.Branch) aspetta la tua approvazione$phase." 'apri il run e approvalo o rifiutalo' $r.Url -Urgent $true
    }
    foreach ($pool in @($p.PoolAgents)) {
        foreach ($a in @($pool.Agents | Where-Object { $_.Enabled -and -not $_.Online })) {
            New-Problem "agente-offline-$($pool.Pool)-$($a.Name)" "L'agente $($a.Name) del pool $($pool.Pool) e offline." "riavvia il servizio dell'agente $($a.Name) sul suo server (pool $($pool.Pool))" "$($o.OrganizationUrl)/_settings/agentpools" -Urgent $true
        }
    }
    foreach ($r in @($all | Where-Object { $_.State -eq 'inCoda' -and $_.Start -and ($o.Now - $_.Start).TotalMinutes -gt $Config.queueMinutes })) {
        New-Problem "coda-$($r.Id)" "Il run $($r.Pipeline) ($($r.Branch)) e in coda $(Format-Hold ($o.Now - $r.Start))." 'controlla gli agenti del pool: se sono occupati o offline sbloccali' $r.Url
    }
    $f = Get-InfrastructureFailures $o $Supervisor $Config
    foreach ($r in @($f.Repeated)) {
        New-Problem "run-fallito-$($r.Id)" "Il run $($r.Pipeline) ($($r.Branch)) e fallito di nuovo per infrastruttura dopo il rilancio automatico." 'controlla l''agente e rilancia a mano il run' $r.Url
    }
    foreach ($r in @($f.ToConfigure)) {
        $action = if ([string]$r.Branch -eq 'develop') { "si potrebbe rilanciare: aggiungi la pipeline (progetto $($r.Project), definitionId $($r.DefinitionId)) a retryablePipelines in config/supervisore.json, oppure rilancialo a mano" } else { 'rilancialo a mano (il supervisore rilancia solo develop)' }
        New-Problem "run-fallito-$($r.Id)" "Il run $($r.Pipeline) ($($r.Branch)) e fallito per un guasto dell'infrastruttura." $action $r.Url
    }
    foreach ($r in @($f.WithoutCause)) {
        New-Problem "run-fallito-$($r.Id)" "Il run $($r.Pipeline) ($($r.Branch)) e fallito e il motivo non e un guasto noto dell'infrastruttura." 'apri il run, leggi l''errore e decidi se rilanciarlo o correggere il codice' $r.Url -FromDiagnosis $true
    }
    # un rilancio che non e partito (o di cui non si sa): una volta per run, per un giorno
    $retried = Get-Field $Supervisor.remedies 'retried'
    foreach ($id in @($retried.Keys | Sort-Object)) {
        $e = $retried[$id]
        $when = ConvertTo-DataUtc (Get-Field $e 'when')
        if ($null -eq (Get-Field $e 'fresh') -and $when -and ($o.Now - $when).TotalHours -le 24) {
            New-Problem "rilancio-fallito-$id" "Il rilancio automatico del run $id non e riuscito (o non si sa se sia partito)." "guarda il run $id e le righe del log del supervisore, e rilancialo a mano se serve" "$($o.OrganizationUrl)"
        }
    }
}

# ---- 6. la quota -------------------------------------------------------------------------------------------------

function Get-QuotaProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Config)
    $o = $Observation
    if (-not $o.Quota.Read) { return @(New-Problem 'lettura-quota' "Non riesco a leggere quota.json: $(Get-ShortLine $o.Quota.Error)" 'controlla il file quota.json nella cartella dati') }
    # la stessa regola dello smistatore: il cancello e Get-BloccoQuota. Mai urgente: D51 non mette la quota fra gli urgenti
    $b = Get-QuotaBlock @{ Quota = $o.Quota.Dati; Now = $o.Now.ToString('o'); Limits = $o.Limits; OverrideQuota = (Get-Field $o.Quota 'Override') }
    if (-not $b) { return @() }
    $when = (ConvertTo-DataUtc $b.Fino).ToLocalTime().ToString('dd/MM HH:mm')
    if ($b.Cause -eq 'limite') {
        return @(New-Problem 'quota-pausa' "Gli agenti sono fermi per il limite di token fino al $when." 'niente da fare: riprendono da soli dopo il reset')
    }
    $usage = [math]::Round([double]$b.Usage * 100)
    # D60: la soglia delle 5 ore e un freno voluto, che passa da solo a ogni reset della finestra: non e un problema da segnalare
    if ($b.Cause -eq 'cinqueOre') { return @() }
    @(New-Problem 'quota-riserva' "Riserva settimanale raggiunta ($usage% di token usati): gli agenti non partono fino al $when." 'alza la soglia o ignora la riserva dalla vista')
}

# ---- 7. il PAT ---------------------------------------------------------------------------------------------------

function Get-PatProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Config)
    $o = $Observation
    $command = 'pwsh -NoProfile -File setup/Install-Attrezzi.ps1 -Pat'
    $problems = @()
    # Il supervisore usa solo pat-smistatore.txt (mai pat.txt, che e di una persona): senza, niente chiamate ad Azure DevOps.
    if ([bool](Get-Field $o 'SenzaPat')) {
        $problems += New-Problem 'pat-mancante' 'Manca il PAT dello smistatore (pat-smistatore.txt): il supervisore non puo leggere Azure DevOps.' $command $o.OrganizationUrl -Urgent $true
    }
    # un PAT rifiutato si vede nel log del giro (riga "PAT scaduto o revocato", o un 401) e nelle nostre stesse letture. Nel log
    # contano solo le righe recenti: a PAT rinnovato il giro non le scrive piu, e la riga di stamattina resta nel file di oggi.
    $recent = @(ConvertFrom-LogLines $o.Log.Lines | Where-Object { $_.When -and ($o.Now - $_.When).TotalMinutes -le $Config.noCycleMinutes } | ForEach-Object { $_.Text })
    $our = @($o.Card.Error, $o.Pipeline.Error) + @($o.Pipeline.Errors)
    $re = Get-RejectedPatRegex
    if (@(@($recent) + @($our) | Where-Object { $_ -and "$_" -match $re }).Count -gt 0) {
        $problems += New-Problem 'pat-rifiutato' 'Azure DevOps rifiuta il PAT dello smistatore (scaduto o revocato): le card non avanzano.' $command $o.OrganizationUrl -Urgent $true
    }
    if (-not $o.Pat.Read) { return @($problems) + @(New-Problem 'lettura-pat' "Non riesco a leggere pat-info.json: $(Get-ShortLine $o.Pat.Error)" 'controlla il file pat-info.json in ~/.claude') }
    $sc = $o.Pat.Expiry
    if ($sc -and $sc -le $o.Now.AddDays($Config.patWarningDays)) {
        $data = $sc.ToLocalTime().ToString('dd/MM/yyyy')
        $text = if ($sc -le $o.Now) { "Il PAT dello smistatore e scaduto il $data." } else { "Il PAT dello smistatore scade il $data." }
        $problems += New-Problem 'pat-scadenza' $text $command $o.OrganizationUrl
    }
    $problems
}

# ---- tutti i controlli -------------------------------------------------------------------------------------------

# Un controllo che lancia non ferma gli altri: diventa un problema "il controllo X non e riuscito".
function Get-SupervisorProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Config)
    $o = $Observation
    $checks = [ordered]@{
        dispatcher = { Get-DispatcherProblems $o $Config }
        cardErrors = { Get-CardErrorProblems $o $Config }
        vista      = { Get-DashboardProblems $o $Supervisor $Config }
        card       = { Get-CardProblems $o $Config }
        pipeline   = { Get-PipelineProblems $o $Supervisor $Config }
        quota      = { Get-QuotaProblems $o $Config }
        pat        = { Get-PatProblems $o $Config }
    }
    $all = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $checks.Keys) {
        try { foreach ($p in @(& $checks[$name])) { if ($null -ne $p) { $all.Add($p) } } }
        catch { $all.Add((New-Problem "controllo-$name" "Il controllo '$name' del supervisore non e riuscito: $(Get-ShortLine $_.Exception.Message)" 'guarda il log del supervisore (cartella dati, log/supervisore-AAAA-MM-GG.log)')) }
    }
    @($all)
}

# ---- i gesti -----------------------------------------------------------------------------------------------------

# Cosa il supervisore fa da solo, e solo questo: riavviare la vista e rilanciare un run fallito per infrastruttura (solo le pipeline
# in pipelineRilanciabili, solo develop). Niente deploy, approvazioni, merge, e un'attivita disabilitata non si riattiva.
function Get-SupervisorRemedies {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observation, [Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Config)
    $o = $Observation
    $remedies = @()
    # la vista e giu dopo due mancate risposte di fila
    if (-not $o.DashboardResponds -and [int]$o.DashboardMissed -ge 2) {
        $activity = $o.DashboardActivity
        $disabled = $activity.Read -and -not $activity.Enabled
        $last = @(@($Supervisor.remedies.dashboardRestarts) | ForEach-Object { ConvertTo-DataUtc $_ } | Where-Object { $_ } | Sort-Object) | Select-Object -Last 1
        if (-not $disabled -and (-not $last -or ($o.Now - $last).TotalMinutes -ge $Config.dashboardRestartIntervalMinutes)) {
            # se l'attivita risulta in esecuzione ma non risponde e bloccata: si ferma e si riavvia
            $remedies += [pscustomobject]@{ Type = 'RiavviaVista'; Stops = ($activity.Read -and [string]$activity.State -eq 'Running') }
        }
    }
    if ($o.Pipeline -and $o.Pipeline.Read -and -not [bool](Get-Field $o 'SenzaPat')) {
        foreach ($r in @((Get-InfrastructureFailures $o $Supervisor $Config).Retryable)) { $remedies += [pscustomobject]@{ Type = 'RilanciaRun'; Run = $r } }
    }
    $remedies
}

# ---- supervisore.json --------------------------------------------------------------------------------------------

function Get-DefaultSupervisorPath { Join-Path (Get-DataFolder) 'supervisore.json' }

# Problemi aperti per chiave, gesti fatti, riepiloghi mandati, ultima esecuzione, firme delle card. Il file che manca e uno stato vuoto.
function Get-SupervisorState {
    [CmdletBinding()]
    param([string]$Path = (Get-DefaultSupervisorPath))
    $s = Get-State -Path $Path
    foreach ($c in @{ problems = { @{} }; summaries = { @() }; lastExecution = { $null }; firme = { @{} }; remedies = { @{} }
            runs = { @() }; diagnosisSessions = { @() }; dayDiagnosis = { @{ data = ''; n = 0 } }; dashboardMissed = { 0 }; events = { @() }
            keptDiagnoses = { @{} }; seenReleases = { @{} } }.GetEnumerator()) {
        if (-not $s.Contains($c.Key) -or $null -eq $s[$c.Key]) { $s[$c.Key] = & $c.Value }
    }
    if (-not $s.remedies.Contains('dashboardRestarts') -or $null -eq $s.remedies['dashboardRestarts']) { $s.remedies['dashboardRestarts'] = @() }
    if (-not $s.remedies.Contains('retried') -or $null -eq $s.remedies['retried']) { $s.remedies['retried'] = @{} }
    $s
}

function Save-SupervisorState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State, [string]$Path = (Get-DefaultSupervisorPath))
    Save-State -State $State -Path $Path
}

# ---- gli avvisi --------------------------------------------------------------------------------------------------

# I problemi di adesso sui problemi aperti: uno gia aperto conserva primo visto, ultimo avviso e diagnosi; uno nuovo comincia
# adesso; uno che non si vede piu sparisce, senza messaggi.
function Update-OpenProblems {
    [CmdletBinding()]
    param([AllowNull()]$OpenTasks, [Parameter(Mandatory)][AllowEmptyCollection()]$Problems, [Parameter(Mandatory)][datetime]$Now,
        [string[]]$SectionsNotRead = @(), [int]$MaxAbsences = 2)
    $new = @{}
    foreach ($p in @($Problems | Where-Object { $null -ne $_ })) {
        $prima = Get-Field $OpenTasks $p.Key
        $new[$p.Key] = @{
            firstSeen = $(if ($prima -and (Get-Field $prima 'firstSeen')) { (ConvertTo-DataUtc (Get-Field $prima 'firstSeen')).ToString('o') } else { $Now.ToString('o') })
            lastSeen = $Now.ToString('o'); absences = 0
            lastNotice = $(if ($prima -and (Get-Field $prima 'lastNotice')) { (ConvertTo-DataUtc (Get-Field $prima 'lastNotice')).ToString('o') } else { $null })
            urgent = [bool]$p.Urgent; text = [string]$p.Text; azione = [string]$p.Action; link = [string]$p.Link
            fromDiagnosis = [bool]$p.FromDiagnosis; diagnosi = $(if ($prima) { [string](Get-Field $prima 'diagnosi') } else { '' })
            lines = @($p.Lines); elements = @($p.Elements); remember = [bool]$p.Remember
            notified = $(if ($prima -and $null -ne (Get-Field $prima 'notified')) { @(Get-Field $prima 'notified') } else { @() })
        }
    }
    # Un problema che non si vede si chiude dopo $AssenzeMax giri senza vederlo (una lettura andata male per un giro non lo chiude e
    # lo riapre); se la sua sezione non si e letta non si sa niente: resta com'e.
    if ($null -ne $OpenTasks) {
        foreach ($k in @($OpenTasks.Keys)) {
            if ($new.ContainsKey($k)) { continue }
            $e = $OpenTasks[$k]
            if ((Get-ProblemSection $k) -in $SectionsNotRead -and $null -ne (Get-ProblemSection $k)) { $new[$k] = $e; continue }
            $a = 1 + [int](Get-Field $e 'absences')
            if ($a -ge $MaxAbsences) { continue }
            $copy = @{}; foreach ($c in $e.Keys) { $copy[$c] = $e[$c] }
            $copy['absences'] = $a
            $new[$k] = $copy
        }
    }
    $new
}

# Cosa mandare adesso. Urgenti: appena compaiono e poi ogni oreRicordoUrgente. Riepilogo: se e passato un orario (feriali) non ancora
# servito oggi, o il PC e appena stato acceso (anche nel weekend), e c'e almeno una voce nuova o da ricordare (una volta al
# giorno); alla ripartenza del PC invece tutto cio che e aperto e non urgente. Una fascia senza voci si consuma lo stesso: una voce
# che compare alle 9 aspetta le 14, non parte a un orario che non e il suo.
function Get-NoticePlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)]$Config, $PcStartup = $null)
    $local = $Now.ToLocalTime()
    $areaEntry = {
        param($k, $e, $remembered)
        $first = ConvertTo-DataUtc (Get-Field $e 'firstSeen')
        [pscustomobject]@{ Key = $k; Text = [string]$e.text; Action = [string]$e.azione; Link = [string]$e.link; Urgent = [bool]$e.urgent
            Remembered = $remembered; Hold = $(if ($remembered -and $first) { Format-Hold ($Now - $first) } else { '' }); FromDiagnosis = [bool](Get-Field $e 'fromDiagnosis'); Diagnosis = [string](Get-Field $e 'diagnosi'); Lines = @(Get-Field $e 'lines') }
    }
    $urgent = @(); $entries = @()
    foreach ($k in @($Supervisor.problems.Keys | Sort-Object)) {
        $e = $Supervisor.problems[$k]
        # un problema che non si vede da un giro e ancora aperto ma non si dice: o torna, o si chiude
        if ([int](Get-Field $e 'absences') -gt 0) { continue }
        $last = ConvertTo-DataUtc (Get-Field $e 'lastNotice')
        if ([bool]$e.urgent) {
            if (-not $last -or ($Now - $last).TotalHours -ge $Config.urgentReminderHours) { $urgent += (& $areaEntry $k $e ([bool]$last)) }
            continue
        }
        # una voce raggruppata (i rilasci): torna quando contiene un elemento nuovo rispetto all'ultimo avviso; il ricordo di ogni giorno
        # solo se la voce lo vuole (Ricorda: per i rilasci, solo con un'area oltre soglia)
        $elements = @(Get-Field $e 'elements' | ForEach-Object { "$_" })
        $new = @($elements | Where-Object { $_ -notin @(Get-Field $e 'notified' | ForEach-Object { "$_" }) })
        if (-not $last) { $entries += (& $areaEntry $k $e $false) }
        elseif ($elements.Count -gt 0 -and $new.Count -gt 0) { $entries += (& $areaEntry $k $e $false) }
        elseif ($elements.Count -gt 0 -and -not [bool](Get-Field $e 'remember')) { continue }
        elseif ($last.ToLocalTime().Date -lt $local.Date) { $entries += (& $areaEntry $k $e $true) }
    }
    $weekday = $local.DayOfWeek -notin [DayOfWeek]::Saturday, [DayOfWeek]::Sunday
    $done = @($Supervisor.summaries | ForEach-Object { "$_" })
    $bands = @()
    if ($weekday) {
        foreach ($timeOfDay in @($Config.summarySchedules)) {
            $h = [timespan]::Parse($timeOfDay)
            $key = '{0:yyyy-MM-dd} {1}' -f $local, $timeOfDay
            if ($local.TimeOfDay -ge $h -and $key -notin $done) { $bands += $key }
        }
    }
    $lastExec = ConvertTo-DataUtc $Supervisor.lastExecution
    $startup = ConvertTo-DataUtc $PcStartup
    # appena acceso: l'ultima esecuzione e prima dell'avvio del PC, oppure (dopo una sospensione l'avvio non cambia) e piu vecchia
    # di tre intervalli
    $pcJustTurnedOn = [bool](($startup -and (-not $lastExec -or $lastExec -lt $startup)) -or ($lastExec -and ($Now - $lastExec).TotalMinutes -gt 3 * [double]$Config.intervalMinutes))
    $due = $bands.Count -gt 0 -or $pcJustTurnedOn
    # anche alla ripartenza solo le voci non ancora avvisate oggi (nuove o da ricordare): il resto l'hai gia letto
    $list = $entries
    [pscustomobject]@{
        Urgent = $urgent; Summary = $(if ($due) { @($list) } else { @() }); SendSummary = ($due -and @($list).Count -gt 0)
        Bands = $bands; PcJustTurnedOn = $pcJustTurnedOn; Pending = @($entries).Count
    }
}

# Segna come avvisate le voci mandate e le fasce servite; tiene solo le fasce degli ultimi giorni.
function Register-SentNotices {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Keys, [AllowEmptyCollection()][string[]]$Bands = @(), [Parameter(Mandatory)][datetime]$Now)
    foreach ($k in $Keys) {
        if (-not $Supervisor.problems.Contains($k)) { continue }
        $Supervisor.problems[$k]['lastNotice'] = $Now.ToString('o')
        # gli elementi di una voce raggruppata che ora sono detti: uno nuovo la fara ricomparire
        $Supervisor.problems[$k]['notified'] = @(Get-Field $Supervisor.problems[$k] 'elements')
    }
    $Supervisor.summaries = @(@($Supervisor.summaries) + @($Bands) | Select-Object -Unique | Select-Object -Last 20)
}

# ---- la diagnosi con il modello ----------------------------------------------------------------------------------
# Il supervisore lancia una sessione del ruolo "supervisore" solo per un problema con DaDiagnosi che nessuna regola sa spiegare.
# La decisione e qui (pura); il lancio, la lettura dell'esito e lo stop stanno in src/Supervisore.ps1.

# La chiave del problema da diagnosticare adesso, o $null: una sessione per volta, al piu diagnosiAlGiorno al giorno (data
# locale, contate in supervisore.json), mai con la quota che blocca, e un problema una volta sola (la diagnosi, anche "non
# riuscita", resta scritta e non si ripete finche il problema e aperto).
function Get-DiagnosisToLaunch {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)]$Config, [bool]$BlockedQuota = $false,
        [int]$ActiveSessions = 0, [int]$SessionsLimit = 0)
    if ($BlockedQuota) { return $null }
    # la diagnosi e una sessione come le altre: se quelle dello smistatore sono gia al limite non se ne aggiunge una
    if ($SessionsLimit -gt 0 -and $ActiveSessions -ge $SessionsLimit) { return $null }
    if (@(@($Supervisor.diagnosisSessions) | Where-Object { $null -ne $_ }).Count -gt 0) { return $null }
    $today = $Now.ToLocalTime().ToString('yyyy-MM-dd')
    $g = $Supervisor.dayDiagnosis
    if ("$(Get-Field $g 'data')" -eq $today -and [int](Get-Field $g 'n') -ge [int]$Config.diagnosesPerDay) { return $null }
    foreach ($k in @($Supervisor.problems.Keys | Sort-Object)) {
        $e = $Supervisor.problems[$k]
        if ([bool](Get-Field $e 'fromDiagnosis') -and [string]::IsNullOrWhiteSpace([string](Get-Field $e 'diagnosi'))) { return $k }
    }
    $null
}

# Una diagnosi in lancio conta nel tetto del giorno, prima ancora di sapere se la sessione e partita: se poi il giro va in errore
# il conteggio resta (meglio una diagnosi in meno che una in piu).
function Add-DiagnosisCount {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now)
    $today = $Now.ToLocalTime().ToString('yyyy-MM-dd')
    $n = if ("$(Get-Field $Supervisor.dayDiagnosis 'data')" -eq $today) { [int](Get-Field $Supervisor.dayDiagnosis 'n') } else { 0 }
    $Supervisor.dayDiagnosis = @{ data = $today; n = $n + 1 }
}

# La sessione lanciata si ricorda (per leggerne l'esito dopo), con l'impronta di cio che non deve cambiare mentre lavora.
function Add-DiagnosisSession {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Session, [Parameter(Mandatory)][datetime]$Now, $Fingerprint = $null, $CycleAtLaunch = $null)
    $Supervisor.diagnosisSessions = @(@($Supervisor.diagnosisSessions) | Where-Object { $null -ne $_ }) + @(, @{
        id = [string]$Session.Id; pid = [int]$Session.Pid; startup = [string]$Session.Startup; key = $Key; start = $Now.ToString('o'); folder = [string]$Session.Folder
        fingerprint = $Fingerprint; cycleAtLaunch = $(if ($CycleAtLaunch) { ([datetime]$CycleAtLaunch).ToUniversalTime().ToString('o') } else { $null }) })
}

function Register-LaunchedDiagnosis {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Session, [Parameter(Mandatory)][datetime]$Now)
    Add-DiagnosisCount -Supervisor $Supervisor -Now $Now
    Add-DiagnosisSession -Supervisor $Supervisor -Key $Key -Session $Session -Now $Now
}

# Il testo della diagnosi come va nel riepilogo: senza la riga ESITO, senza codice ne tag (le regole di Telegram), su una riga.
$script:DiagnosisMaxCharacters = 600
$script:FailedDiagnosis = 'diagnosi non riuscita'
function ConvertTo-DiagnosisText([AllowNull()][string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $senza = [regex]::Replace($Text, '(?m)^[\s`*]*ESITO=\S+[\s`*]*$', '')
    ConvertTo-TelegramPreview -Text $senza -Max $script:DiagnosisMaxCharacters
}

# Dalla fase della sessione (Get-FaseSessione di Sessioni.psm1, la stessa dello smistatore) e dal suo esito: che ne e della diagnosi.
#   inCorso   si aspetta
#   finita    ESITO=diagnosi: Testo e la diagnosi
#   fallita   finita senza esito o con errore, processo sparito senza result, o in silenzio oltre silenzioMinuti
function ConvertTo-DiagnosisOutcome {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Phase, $Outcome)
    if ($Phase.Phase -eq 'inCorso') { return [pscustomobject]@{ State = 'inCorso'; Text = $null } }
    if ($Phase.Phase -eq 'finita' -and $null -ne $Outcome -and -not [bool](Get-Field $Outcome 'Error') -and [string](Get-Field $Outcome 'Outcome') -eq 'diagnosi') {
        $t = ConvertTo-DiagnosisText ([string](Get-Field $Outcome 'Text'))
        if ($t) { return [pscustomobject]@{ State = 'finita'; Text = $t } }
    }
    [pscustomobject]@{ State = 'fallita'; Text = $script:FailedDiagnosis }
}

# Cosa e cambiato per mano di una sessione di diagnosi, che e di sola lettura: HEAD e git status della copia principale degli
# attrezzi sempre; gli hash di stato.json e quota.json solo se nessun giro dello smistatore e passato nel frattempo (che li riscrive
# per mestiere). Limite: un giro dello smistatore a meta sessione ci fa perdere il controllo sui due file (resta git); e una modifica
# fatta da una persona alla copia principale mentre la sessione lavora sembra della sessione (D39, stesso principio e stesso limite).
function Compare-DiagnosisFingerprint {
    [CmdletBinding()]
    param($Prima, $Dopo, [bool]$MidCycle = $false)
    $d = @()
    if ($null -eq $Prima -or $null -eq $Dopo) { return $d }
    if ([string](Get-Field $Prima 'head') -ne [string](Get-Field $Dopo 'head')) { $d += 'il commit di testa della copia principale degli attrezzi' }
    if ([string](Get-Field $Prima 'gitState') -ne [string](Get-Field $Dopo 'gitState')) { $d += 'i file della copia principale degli attrezzi (git status)' }
    if (-not $MidCycle) {
        if ([string](Get-Field $Prima 'state') -ne [string](Get-Field $Dopo 'state')) { $d += 'stato.json' }
        if ([string](Get-Field $Prima 'quota') -ne [string](Get-Field $Dopo 'quota')) { $d += 'quota.json' }
    }
    $d
}

# Chiude una sessione di diagnosi: esce dall'elenco e, se il problema e ancora aperto, ne prende la diagnosi. Un problema chiuso
# nel frattempo non c'e piu: il risultato si scarta. La voce gia detta in un riepilogo torna "nuova", cosi la diagnosi arriva alla
# prossima fascia invece che fra un giorno.
function Complete-Diagnosis {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Text)
    $id = [string](Get-Field $Session 'id')
    $Supervisor.diagnosisSessions = @(@($Supervisor.diagnosisSessions) | Where-Object { $null -ne $_ -and [string](Get-Field $_ 'id') -ne $id })
    $k = [string](Get-Field $Session 'key')
    if (-not $Supervisor.problems.Contains($k)) { return $false }
    $Supervisor.problems[$k]['diagnosi'] = $Text
    $Supervisor.problems[$k]['lastNotice'] = $null
    $true
}

# Le esecuzioni recenti (per Test-SupervisoreContinuo): si tiene un'ora.
function Add-SupervisorExecution {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now)
    $Supervisor.runs = @(@($Supervisor.runs) + $Now.ToString('o') | Where-Object { $d = ConvertTo-DataUtc $_; $d -and $d -ge $Now.AddMinutes(-60) } | Select-Object -Last 30)
}

# ---- eventi, diagnosi conservate, rilanci vecchi ---------------------------------------------------------------------------

# Un problema che nasce da un fatto e non da una condizione che si rilegge (la diagnosi che ha scritto, per esempio): entra subito fra
# i problemi aperti e resta fra quelli di ogni giro per 24 ore, cosi non si chiude prima di essere detto.
function Add-SupervisorEvent {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)]$Problem, [Parameter(Mandatory)][datetime]$Now)
    $Supervisor.events = @(@($Supervisor.events) | Where-Object { $null -ne $_ -and (Get-Field $_ 'key') -ne $Problem.Key }) + @(, @{
        key = $Problem.Key; text = $Problem.Text; azione = $Problem.Action; link = $Problem.Link; urgent = [bool]$Problem.Urgent
        fromDiagnosis = [bool]$Problem.FromDiagnosis; expires = $Now.AddHours(24).ToString('o') })
    $prima = Get-Field $Supervisor.problems $Problem.Key
    $t = Update-OpenProblems $(if ($prima) { @{ $Problem.Key = $prima } } else { @{} }) @($Problem) $Now
    $Supervisor.problems[$Problem.Key] = $t[$Problem.Key]
}

function Get-EventsProblems {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now)
    $alive = @(@($Supervisor.events) | Where-Object { $null -ne $_ -and (ConvertTo-DataUtc (Get-Field $_ 'expires')) -gt $Now })
    $Supervisor.events = $alive
    foreach ($e in $alive) { New-Problem ([string]$e.key) ([string]$e.text) ([string]$e.azione) ([string]$e.link) -Urgent ([bool]$e.urgent) -FromDiagnosis ([bool]$e.fromDiagnosis) }
}

# Una diagnosi si tiene 24 ore dopo la chiusura del problema: se lo stesso problema riappare (a mezzanotte, dopo un giro andato male)
# non si rilancia una sessione per lo stesso testo. $Prima sono i problemi aperti prima dell'aggiornamento di questo giro.
function Sync-KeptDiagnosis {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [AllowNull()]$Prima, [Parameter(Mandatory)][datetime]$Now)
    $c = $Supervisor.keptDiagnoses
    if ($null -ne $Prima) {
        foreach ($k in @($Prima.Keys)) {
            if ($Supervisor.problems.Contains($k)) { continue }
            $d = [string](Get-Field $Prima[$k] 'diagnosi')
            if (-not [string]::IsNullOrWhiteSpace($d)) { $c[$k] = @{ diagnosi = $d; when = $Now.ToString('o') } }
        }
    }
    foreach ($k in @($c.Keys)) { if (-not (ConvertTo-DataUtc (Get-Field $c[$k] 'when')) -or ($Now - (ConvertTo-DataUtc (Get-Field $c[$k] 'when'))).TotalHours -gt 24) { $c.Remove($k) } }
    foreach ($k in @($Supervisor.problems.Keys)) {
        $e = $Supervisor.problems[$k]
        if ([string]::IsNullOrWhiteSpace([string](Get-Field $e 'diagnosi')) -and $c.Contains($k)) { $e['diagnosi'] = [string]$c[$k]['diagnosi'] }
    }
    $Supervisor.keptDiagnoses = $c
}

# I rilanci vecchi escono da supervisore.json dopo qualche giorno.
function Remove-OldRetried {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Supervisor, [Parameter(Mandatory)][datetime]$Now, [int]$Days = 3)
    $r = $Supervisor.remedies.retried
    foreach ($k in @($r.Keys)) {
        $q = ConvertTo-DataUtc (Get-Field $r[$k] 'when')
        if (-not $q -or ($Now - $q).TotalDays -gt $Days) { $r.Remove($k) }
    }
}

Export-ModuleMember -Function Set-ReleasesFrom, Get-ReleasesProblem, Get-DeployTestProblem, Get-ReleaseGroups, Get-ShortLine, Get-ProblemSection, Get-UnreadSections, Get-LastRunKey, Add-DiagnosisCount, Add-DiagnosisSession, ConvertTo-DiagnosisOutcome,
    Compare-DiagnosisFingerprint, Add-SupervisorEvent, Get-EventsProblems, Sync-KeptDiagnosis, Remove-OldRetried,
    Test-ContinuousSupervisor, Get-DiagnosisToLaunch, Register-LaunchedDiagnosis, ConvertTo-DiagnosisText, Complete-Diagnosis, Add-SupervisorExecution, Get-SupervisorConfig, New-Problem, Format-Hold, ConvertFrom-LogLines, Get-ConsecutiveErrorsByCard,
    Get-DispatcherProblems, Get-CardErrorProblems, Get-DashboardProblems, Get-CardSignature, Update-CardSignatures, Get-BlockedReport, Get-CardProblems,
    Test-InfrastructureFailure, Select-FailuresToExamine, Get-InfrastructureFailures, Get-PipelineProblems, Get-QuotaProblems,
    Get-PatProblems, Get-SupervisorProblems, Get-SupervisorRemedies, Get-DefaultSupervisorPath, Get-SupervisorState,
    Save-SupervisorState, Update-OpenProblems, Get-NoticePlan, Register-SentNotices
