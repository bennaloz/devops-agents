#requires -Version 7
# Il supervisore (D51): controlla al posto di Titolare lo smistatore, la vista, le card, le pipeline, la quota e il PAT, e lo avvisa
# su Telegram solo per cio che serve a lui. Gira in un'attivita pianificata a parte (DevOps.Agents\Supervisore, ogni
# intervalloMinuti di config/supervisore.json) perche deve vedere anche uno smistatore che non gira. Il modello serve solo per la
# diagnosi dei problemi che nessuna regola sa spiegare (Invoke-DiagnosiProblemi).
#   pwsh -NoProfile -File src/Supervisore.ps1 [-WhatIf]
# Con -WhatIf stampa problemi, gesti e messaggi che manderebbe e non scrive da nessuna parte (supervisore.json, log, Telegram,
# attivita pianificate, Azure DevOps, sessioni).
# La raccolta (I/O) sta qui; i controlli sono funzioni pure in Supervisione.psm1, provate senza rete.
# Cosa fa da solo: riavviare l'attivita della vista; rilanciare un run fallito per infrastruttura, solo per le pipeline di
# pipelineRilanciabili e solo su develop. Mai: riattivare un'attivita disabilitata, spegnere il PC, usare pat.txt (il PAT e solo
# pat-smistatore.txt), scrivere sulle card, toccare deploy, approvazioni o merge.
# Lo stato (supervisore.json) si salva subito dopo ogni gesto, ogni lancio di diagnosi e ogni invio: se non si riesce a salvare il
# giro si ferma, perche un gesto non ricordato si rifarebbe a ogni giro.
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
[CmdletBinding()]
param(
    [switch]$WhatIf,
    [Alias('CartellaDati')][string]$DataFolder,
    [Alias('Radice')][string]$Root,
    # La cartella dei PAT e di pat-info.json (la scadenza, non segreta): serve ai test.
    [string]$ClaudeDir = (Join-Path $HOME '.claude'),
    [Alias('PercorsoPatInfo')][string]$PatInfoPath = (Join-Path $ClaudeDir 'pat-info.json')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
foreach ($m in 'Comune', 'StoredData', 'Config', 'Ado', 'Stato', 'Decisioni', 'Sessioni', 'Telegram', 'Worktree', 'Supervisione', 'Impostazioni', 'Aggiornamento') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global
}
if (-not $DataFolder) { $DataFolder = Get-DataFolder }
$script:StatePath = Join-Path $DataFolder 'stato.json'
$script:QuotaPath = Join-Path $DataFolder 'quota.json'
$script:ThresholdPath = Get-DefaultQuotaThresholdPath $DataFolder
$script:SupervisorPath = Join-Path $DataFolder 'supervisore.json'
$script:DeadSign = Join-Path $DataFolder 'supervisore-morto'
# Come Get-FaseSessione (Sessioni.psm1) chiede se un processo e vivo: da qui, dove i test sostituiscono Test-SessioneViva.
# La chiave del problema "dai al bot il permesso Gestisci topic": non sta in supervisore.json come gli altri, si ricostruisce dal file dei topic.
$script:TopicPermissionKey = 'telegram-topic-permesso'
$script:LivenessTest = { param($ProcessId, $Startup) Test-AliveSession -ProcessId $ProcessId -Startup $Startup }
. (Join-Path $PSScriptRoot 'Istantanea.ps1')

# ---- log ---------------------------------------------------------------------------------------------------------

function Write-Log([string]$Level, [string]$Message) {
    $line = '{0} {1} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($WhatIf) { return }
    $dir = Join-Path $DataFolder 'log'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::AppendAllText((Join-Path $dir ('supervisore-{0}.log' -f (Get-Date -Format 'yyyy-MM-dd'))), $line + "`n", [Text.UTF8Encoding]::new($false))
}

function Write-Test([string]$Message) { Write-Host "[WhatIf] $Message" }

# Salva supervisore.json. Se non si riesce lancia: il giro si ferma (nessun altro gesto, lancio o invio), perche quello che e
# appena successo non e ricordato e al giro dopo si rifarebbe.
function Save-Supervisor($Supervisor) {
    if ($WhatIf) { return }
    try { Save-SupervisorState -State $Supervisor -Path $script:SupervisorPath }
    catch { throw "supervisore.json non si salva: $($_.Exception.Message)" }
}

# ---- la raccolta (tutto l'I/O) -----------------------------------------------------------------------------------

# Una lettura che fallisce non ferma il giro: la sezione dice Letto = $false e l'errore, e il controllo ne fa un problema.
function Read-Section([scriptblock]$Reading) {
    try { $r = & $Reading; $r['Read'] = $true; $r['Error'] = $null; $r }
    catch { @{ Read = $false; Error = $_.Exception.Message } }
}

function Read-Activity([string]$Name) {
    Read-Section {
        $path = (Get-ScheduledTaskLocation).Path
        $t = Get-ScheduledTask -TaskPath $path -TaskName $Name -ErrorAction Stop
        $i = Get-ScheduledTaskInfo -TaskPath $path -TaskName $Name -ErrorAction Stop
        $last = if ($i.LastRunTime -and $i.LastRunTime.Year -gt 2000) { $i.LastRunTime.ToUniversalTime() } else { $null }
        @{ Enabled = ([string]$t.State -ne 'Disabled'); State = [string]$t.State; LastCycle = $last; Outcome = [int]$i.LastTaskResult }
    }
}

function Read-Card($Cfg, $State) {
    Read-Section {
        $io = Get-AdoCurrentUser
        $userId = [string]$io.Id
        $activeSessions = @(Get-ActiveAdoCards)
        # D60: le Feature aperte, perche le card in pausa risultino ferme come le vede lo smistatore
        $ctx = New-CycleContext $Cfg $activeSessions $userId $script:QuotaPath $script:ThresholdPath @(Get-OpenAdoFeatures)
        Update-ContextSessions $ctx $State
        $lines = [System.Collections.Generic.List[object]]::new()
        foreach ($c in $activeSessions) {
            if (-not (Test-CardIsMine $c $userId)) { continue }
            $areaEntry = Find-MapEntry -Map $Cfg.Map -Area $c.Area
            if (-not $areaEntry) { continue }
            $sc = Get-CardState -State $State -Id $c.Id
            # una card con la sessione non ha una riga in coda: lavora un agente
            if ($null -ne $sc['session']) { continue }
            # la stessa lettura della vista: Get-Decisione, Get-AttivitaOperatore
            $line = Get-QueueLine $Cfg $c $areaEntry $sc $State $script:StatePath $ctx
            $line['Url'] = Get-AdoUrlCard -Id $c.Id
            $line['Area'] = [string]$c.Area
            # D52: il link alla Feature, per la voce dei rilasci (una funzionalita e una voce sola)
            $line['UrlFeature'] = if ($line['FeatureGroup']) { Get-AdoUrlCard -Id ([int]$line['FeatureGroup'].Feature) } else { $null }
            $line['Signature'] = Get-CardSignature $line $sc
            # il punto da cui Decisioni misura la validazione in corso da troppo: la fine dell'ultima sessione
            $latest = Get-Field (Get-Field $sc 'lastSession') ([string](Get-Field $sc 'lastRole'))
            $line['EndValidation'] = ConvertTo-DataUtc (Get-Field $latest 'end')
            # un on-hold nato da un bloccato del collaudatore o del responsabile: il loro resoconto (Get-ProblemiCard)
            $line['Blocked'] = Get-BlockedReport $sc
            $lines.Add([pscustomobject]$line)
        }
        @{ Lines = @($lines); StopsForHours = @{} }
    }
}

function Read-Pipeline($Cfg) {
    Read-Section {
        $b = Get-AdoBuildPipeline
        $projects = @($Cfg.Map.areas | ForEach-Object { [string]$_.adoProject } | Select-Object -Unique)
        $deploy = @($Cfg.Map.areas | ForEach-Object { Get-Field $_ 'pipelineDeploy' } | Where-Object { $_ })
        # il motivo e l'ultimo run di quella definizione e ramo si leggono solo per i falliti che il supervisore guarda, e al piu per
        # i dieci piu recenti: poche letture ciascuno
        $reasons = @{}; $last = @{}
        foreach ($f in @(Select-FailuresToExamine $b.Failed $projects $deploy | Select-Object -First 10)) {
            try { $reasons["$($f.Id)"] = Get-AdoFailureReason -Project $f.Project -BuildId $f.Id }
            catch { $reasons["$($f.Id)"] = '' }
            $k = Get-LastRunKey $f
            if (-not $last.ContainsKey($k) -and $f.Branch -notmatch '^PR #') {
                try { $u = Get-AdoLastRun -Project $f.Project -DefinitionId $f.DefinitionId -Branch $f.Branch; if ($u) { $last[$k] = @{ Id = $u.Id; State = $u.State; Outcome = $u.Outcome } } } catch { }
            }
        }
        @{ Active = @($b.Active); Orchestrators = @($b.Orchestrators); PoolAgents = @($b.PoolAgents); ReadAgents = [bool](Get-Field $b 'ReadAgents'); AgentsErrors = @(Get-Field $b 'AgentsErrors')
            Failed = @($b.Failed); Errors = @($b.Errors); Reasons = $reasons; Last = $last }
    }
}

function Read-Observation($Cfg, $SupervisorCfg, [datetime]$Now) {
    $o = @{
        Now = $Now; PcStartup = $null; OrganizationUrl = (Get-AdoOrganizationUrl); DashboardUrl = [string]$SupervisorCfg.dashboardUrl
        UrlBaseCard = ((Get-AdoUrlCard -Id 1 -Project ([string]$Cfg.Map.boardProject)) -replace '/1$', '/')
        TagOnHold = [string]$Cfg.States.tagOnHold; Limits = $Cfg.Limits
        MapProjects = @($Cfg.Map.areas | ForEach-Object { [string]$_.adoProject } | Select-Object -Unique)
        DeployDefinitions = @($Cfg.Map.areas | ForEach-Object { Get-Field $_ 'pipelineDeploy' } | Where-Object { $_ })
        SenzaPat = $false; ActiveSessions = 0; DashboardMissed = 0
    }
    try { $o.PcStartup = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime() } catch { }
    $names = Get-ScheduledTaskNames
    $o.Dispatcher = Read-Activity $names.Dispatcher
    $o.DashboardActivity = Read-Activity $names.Dashboard
    $o.DashboardResponds = $false; $o.DashboardError = $null
    try { $r = Invoke-WebRequest -Uri $SupervisorCfg.dashboardUrl -TimeoutSec ([int]$SupervisorCfg.dashboardTimeoutSeconds) -UseBasicParsing; $o.DashboardResponds = ([int]$r.StatusCode -eq 200); if (-not $o.DashboardResponds) { $o.DashboardError = "HTTP $($r.StatusCode)" } }
    catch { $o.DashboardError = $_.Exception.Message }
    $o.Log = Read-Section {
        $f = Get-FileLog $DataFolder (Get-Date)
        @{ Lines = $(if (Test-Path -LiteralPath $f) { @(Get-Content -LiteralPath $f -Encoding UTF8) } else { @() }) }
    }
    if (-not $o.Log.Read) { $o.Log.Lines = @() }
    $o.Quota = Read-Section { @{ Dati = (Get-Quota -Path $script:QuotaPath); Override = (Get-QuotaThreshold -Path $script:ThresholdPath) } }
    $o.Pat = Read-Section {
        $sc = $null
        if (Test-Path -LiteralPath $PatInfoPath) {
            $info = Get-Content -LiteralPath $PatInfoPath -Raw | ConvertFrom-StoredJson
            $sc = ConvertTo-DataUtc ([string](Get-Field (Get-Field $info 'dispatcher') 'validTo'))
        }
        @{ Expiry = $sc }
    }
    $cardEmpty = { @{ Read = $false; Error = $null; Lines = @(); StopsForHours = @{} } }
    $pipeEmpty = { @{ Read = $false; Error = $null; Active = @(); Orchestrators = @(); PoolAgents = @(); ReadAgents = $false; AgentsErrors = @(); Failed = @(); Errors = @(); Reasons = @{}; Last = @{} } }
    # Il supervisore usa solo il PAT dello smistatore, mai pat.txt (di una persona): senza, nessuna chiamata ad Azure DevOps.
    if (-not (Test-Path -LiteralPath (Join-Path $ClaudeDir 'pat-smistatore.txt'))) {
        $o.SenzaPat = $true
        $o.Card = & $cardEmpty; $o.Card.Error = 'manca pat-smistatore.txt'
        $o.Pipeline = & $pipeEmpty; $o.Pipeline.Error = 'manca pat-smistatore.txt'
        return $o
    }
    $state = $null
    try { $state = Get-State -Path $script:StatePath } catch { $o.Card = & $cardEmpty; $o.Card.Error = $_.Exception.Message }
    if ($null -ne $state) {
        # le sessioni vive dello smistatore (card e mentori): la diagnosi non le supera
        $o.ActiveSessions = @(Get-CardIdWithSession $state).Count
        $o.Card = Read-Card $Cfg $state
    }
    if (-not $o.Card.Read) { $o.Card.Lines = @(); $o.Card.StopsForHours = @{} }
    $o.Pipeline = Read-Pipeline $Cfg
    if (-not $o.Pipeline.Read) { foreach ($k in 'Active', 'Orchestrators', 'PoolAgents', 'Failed', 'Errors', 'AgentsErrors') { $o.Pipeline[$k] = @() }; $o.Pipeline.ReadAgents = $false; $o.Pipeline.Reasons = @{}; $o.Pipeline.Last = @{} }
    $o
}

# ---- i gesti -----------------------------------------------------------------------------------------------------

# Esegue un gesto e lo ricorda subito in supervisore.json; restituisce $null se e andato, altrimenti il testo dell'errore. Con
# -WhatIf lo dice soltanto. Un errore di salvataggio lancia: il giro si ferma.
function Invoke-Remedy($Remedy, $Supervisor, [datetime]$Now) {
    $names = Get-ScheduledTaskNames
    switch ($Remedy.Type) {
        'RiavviaVista' {
            if ($WhatIf) { Write-Test "gesto: $(if ($Remedy.Stops) { 'fermo e ' })avvio l'attivita pianificata della Vista (non risponde), chiudo prima le pwsh della vista di questa radice ($(@(Get-RootDashboardProcesses $Root).Count) ora)"; return $null }
            $path = (Get-ScheduledTaskLocation).Path
            try {
                if ($Remedy.Stops) { Stop-ScheduledTask -TaskPath $path -TaskName $names.Dashboard -ErrorAction Stop }
                # Stop-ScheduledTask chiude solo conhost: le pwsh della vista vecchia restano vive e tengono la porta.
                $old = @(Get-RootDashboardProcesses $Root)
                foreach ($p in $old) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
                Write-Log 'INFO' "vista: chiusi $($old.Count) processi della vista vecchia"
                Start-ScheduledTask -TaskPath $path -TaskName $names.Dashboard -ErrorAction Stop
                $failure = $null
                Write-Log 'INFO' "la vista non risponde: ho $(if ($Remedy.Stops) { 'fermato e ' })avviato la sua attivita pianificata"
            }
            catch { Write-Log 'ERRORE' "riavvio della vista non riuscito: $($_.Exception.Message)"; $failure = $_.Exception.Message }
            # anche un tentativo fallito conta: non si riprova a ogni giro
            $Supervisor.remedies.dashboardRestarts = @(@($Supervisor.remedies.dashboardRestarts) + $Now.ToString('o') | Select-Object -Last 10)
            Save-Supervisor $Supervisor
            $failure
        }
        'RilanciaRun' {
            $r = $Remedy.Run
            if ($WhatIf) { Write-Test "gesto: rilancio il run $($r.Id) ($($r.Pipeline), ramo $($r.Branch)): fallito per infrastruttura"; return $null }
            # Si ricorda PRIMA di rilanciare: se il salvataggio non riesce non si rilancia, e se dopo il rilancio qualcosa va storto il run
            # non si rilancia una seconda volta (una volta per run).
            $Supervisor.remedies.retried["$($r.Id)"] = @{ when = $Now.ToString('o'); fresh = $null }
            Save-Supervisor $Supervisor
            try {
                $new = Start-AdoRunRetry -Project $r.Project -DefinitionId $r.DefinitionId -Branch $r.Branch -SourceVersion $r.SourceVersion -TemplateParameters $r.TemplateParameters
                $Supervisor.remedies.retried["$($r.Id)"] = @{ when = $Now.ToString('o'); fresh = $new }
                Write-Log 'INFO' "run $($r.Id) ($($r.Pipeline), ramo $($r.Branch)) fallito per infrastruttura: rilanciato come $new"
                Save-Supervisor $Supervisor
                $null
            }
            catch {
                if ($_.Exception.Message -like 'supervisore.json non si salva*') { throw }
                Write-Log 'ERRORE' "rilancio del run $($r.Id) non riuscito: $($_.Exception.Message)"; $_.Exception.Message
            }
        }
    }
}

# ---- la diagnosi con il modello ----------------------------------------------------------------------------------

# Le righe del log che riguardano il problema: per l'errore di una card (chiave errore-card-N) le righe di quella card, altrimenti
# le ultime di errore e di avviso. Vanno alla sessione in un allegato (la riga di comando ha un limite).
function Get-ProblemLogLines([string]$Key, $Lines) {
    $all = @($Lines | Where-Object { $_ })
    if ($Key -match '^errore-card-(\d+)$') {
        $n = $Matches[1]
        return @($all | Where-Object { $_ -match "^\S+ \S+ \S+ card ${n}:" } | Select-Object -Last 15)
    }
    @($all | Where-Object { $_ -match '^\S+ \S+ (ERRORE|WARN|AVVISO) ' } | Select-Object -Last 15)
}

function Get-HashFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } catch { '?' }
}

# Cio che una sessione di diagnosi (di sola lettura) non deve cambiare: stato.json e quota.json, HEAD e git status della copia
# principale degli attrezzi. $null se git non si legge: allora si controlla solo il resto.
function Get-DiagnosisFingerprint {
    $i = @{ state = (Get-HashFile $script:StatePath); quota = (Get-HashFile $script:QuotaPath); head = ''; gitState = '' }
    try { $w = Get-WorktreeFingerprint -Folder $Root; $i.head = [string]$w['head']; $i.gitState = [string]$w['state'] }
    catch { Write-Log 'WARN' "diagnosi: la copia principale non si legge con git, controllo solo i file dati: $($_.Exception.Message)" }
    $i
}

# Scrive quota.json dentro il mutex del giro dello smistatore (che lo riscrive a fine sessione), con una breve attesa. Se non lo
# ottiene salta: non e grave, la quota si rilegge alla prossima sessione.
function Save-DiagnosisQuota($Outcome, [datetime]$Now, $Cfg) {
    $name = Get-CycleName -DataFolder $DataFolder
    $taken = $false
    for ($t = 0; $t -lt 10 -and -not $taken; $t++) { $taken = Enter-Cycle -Name $name; if (-not $taken) { Start-Sleep -Milliseconds 300 } }
    if (-not $taken) { Write-Log 'WARN' 'diagnosi: lo smistatore ha il giro in corso, la quota di questa sessione non si scrive'; return }
    try { Update-QuotaFromOutcome -Outcome $Outcome -Now $Now -Limit $Outcome.Limit -Margin ([double](Get-Field $Cfg.Limits 'quotaMarginMinutes')) -Path $script:QuotaPath }
    catch { Write-Log 'ERRORE' "diagnosi: quota.json non scritto: $($_.Exception.Message)" }
    finally { Exit-Cycle -Name $name }
}

# D51: per i problemi con DaDiagnosi che non hanno ancora una diagnosi lancia una sessione del ruolo supervisore (Sonnet, sola
# lettura), una per problema, al piu una alla volta e diagnosiAlGiorno al giorno, mai con la quota che blocca o con le sessioni dello
# smistatore al limite. Le sessioni lanciate stanno in supervisore.json: a ogni esecuzione se ne legge l'esito. Con ESITO=diagnosi
# il testo va nel campo diagnosi del problema; senza esito, fallita o in silenzio oltre silenzioMinuti (e allora si ferma) la
# diagnosi e "diagnosi non riuscita" e non si riprova. Un problema chiuso nel frattempo: la sessione finisce lo stesso e il risultato
# si scarta. Con -WhatIf dice soltanto cosa lancerebbe. La sessione non e di una card: Card 0, una cartella sua e vuota. Prima e dopo
# si prende l'impronta di stato.json, quota.json e della copia principale (Compare-ImprontaDiagnosi): se la sessione ha scritto
# qualcosa e un problema urgente e la diagnosi si scarta (D39).
function Invoke-ProblemsDiagnosis($Supervisor, $Cfg, $SupervisorCfg, $Observation, [datetime]$Now) {
    if (-not $WhatIf) {
        foreach ($sess in @(@($Supervisor.diagnosisSessions) | Where-Object { $null -ne $_ })) {
            try {
                $outcome = Get-SessionOutcome -Id ([string]$sess['id']) -DataFolder $DataFolder
                $phase = Get-SessionPhase $Cfg $sess $outcome $script:LivenessTest $Now
            }
            catch { Write-Log 'ERRORE' "diagnosi $($sess['id']): esito non leggibile, riprovo al prossimo giro: $($_.Exception.Message)"; continue }
            $r = ConvertTo-DiagnosisOutcome -Phase $phase -Outcome $outcome
            if ($r.State -eq 'inCorso') { continue }
            if ($phase.Phase -eq 'senzaRisultato' -and $phase.Alive) {
                try { Stop-Session -ProcessId ([int]$sess['pid']) -Startup $sess['startup'] } catch { Write-Log 'ERRORE' "diagnosi $($sess['id']): sessione non fermata: $($_.Exception.Message)" }
            }
            # sola lettura: prima della quota, che la scriviamo noi
            $midCycle = $true
            if ($Observation.Dispatcher.Read -and -not [bool](Get-Field $sess 'cycleInProgress') -and [string]$Observation.Dispatcher.State -ne 'Running') {
                $first = ConvertTo-DataUtc (Get-Field $sess 'cycleAtLaunch'); $time = $Observation.Dispatcher.LastCycle
                $midCycle = -not (($null -eq $first -and $null -eq $time) -or ($first -and $time -and [math]::Abs(($time - $first).TotalSeconds) -le 1))
            }
            $changed = @(Compare-DiagnosisFingerprint -Prima (Get-Field $sess 'fingerprint') -Dopo (Get-DiagnosisFingerprint) -MidCycle $midCycle)
            if ($changed.Count -gt 0) {
                $what = $changed -join ', '
                Add-SupervisorEvent -Supervisor $Supervisor -Problem (New-Problem "diagnosi-ha-scritto-$($sess['id'])" "La diagnosi ha scritto: $what. Una sessione di sola lettura non deve cambiare niente." 'guarda che cosa e cambiato (git status e git log nella copia principale degli attrezzi) e annulla a mano se serve' '' -Urgent $true) -Now $Now
                $r = [pscustomobject]@{ State = 'scartata'; Text = 'diagnosi scartata' }
                Write-Log 'ERRORE' "diagnosi $($sess['id']) ($($sess['key'])): ha scritto: $what; scartata"
            }
            # la quota e una sola: la sessione di diagnosi ne consuma come le altre, e se trova il limite la pausa vale per tutti
            if ($outcome.Finished -or $null -ne $outcome.Quota) { Save-DiagnosisQuota $outcome $Now $Cfg }
            # il registro dei consumi, come per le altre sessioni (card 0: non e di una card)
            try {
                $s = @{ role = 'supervisore'; model = $sess['model']; effort = $sess['effort']; id = $sess['id']; isResumed = $false; start = $sess['start'] }
                $data = if ($outcome.Finished) { $outcome } else { [pscustomobject]@{ Turns = 0; TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0 } }
                $et = if ($r.State -eq 'finita') { 'diagnosi' } elseif ($outcome.Finished -and $outcome.Limit) { 'limite' } elseif ($outcome.Finished -and $outcome.Error) { 'errore' } else { [string]$r.State }
                Write-SessionLog -DataFolder $DataFolder -Line (New-LogLine 0 $null $s $data $Now.ToString('o') $et)
            }
            catch { Write-Log 'WARN' "diagnosi $($sess['id']): riga del registro non scritta: $($_.Exception.Message)" }
            $applied = Complete-Diagnosis -Supervisor $Supervisor -Session $sess -Text $r.Text
            if ($sess['folder'] -and (Test-Path -LiteralPath $sess['folder'])) { try { Remove-Item -LiteralPath $sess['folder'] -Recurse -Force } catch { } }
            Write-Log $(if ($r.State -eq 'finita') { 'INFO' } else { 'WARN' }) "diagnosi $($sess['id']) ($($sess['key'])): $($r.State)$(if (-not $applied) { ', il problema e chiuso: scartata' })"
            # appena pronta, nel suo topic (anche "diagnosi non riuscita": la voce del riepilogo rimanda li)
            if ($applied) { Send-Diagnosis ([string]$Supervisor.problems[[string]$sess['key']]['text']) ([string]$r.Text) $Now }
            Save-Supervisor $Supervisor
        }
    }
    $blocked = $true   # se la quota non si legge non si lancia niente
    try { $quota = Get-Quota -Path $script:QuotaPath; $blocked = $null -ne (Get-QuotaBlock @{ Quota = $quota; Now = $Now.ToString('o'); Limits = $Cfg.Limits; OverrideQuota = (Get-QuotaThreshold -Path $script:ThresholdPath) }) }
    catch { Write-Log 'WARN' "diagnosi: quota.json non si legge, non lancio niente: $($_.Exception.Message)" }
    $key = Get-DiagnosisToLaunch -Supervisor $Supervisor -Now $Now -Config $SupervisorCfg -BlockedQuota $blocked -ActiveSessions ([int]$Observation.ActiveSessions) -SessionsLimit ([int](Get-Field $Cfg.Limits 'activeSessions'))
    if (-not $key) { return }
    if ($WhatIf) { Write-Test "diagnosi: lancerei una sessione del ruolo supervisore per [$key]"; return }
    # conta nel tetto del giorno prima di partire: se poi il giro va in errore il conteggio resta
    Add-DiagnosisCount -Supervisor $Supervisor -Now $Now
    Save-Supervisor $Supervisor
    $e = $Supervisor.problems[$key]
    $fingerprint = Get-DiagnosisFingerprint
    $cycleInProgress = $Observation.Dispatcher.Read -and [string]$Observation.Dispatcher.State -eq 'Running'
    $folder = Join-Path (Join-Path $DataFolder 'diagnosi') ([guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $lines = @("Problema: $($e['text'])", "Chiave: $key", "Link: $($e['link'])",
            "Cartella dati (log in log/smistatore-<data>.log, stato.json, quota.json): $DataFolder",
            "Copia principale degli attrezzi (da leggere solo con git -C): $Root")
        $log = @(Get-ProblemLogLines $key $Observation.Log.Lines) -join "`n"
        $r = Start-RoleSession -Card 0 -Role 'supervisore' -Message ($lines -join "`n") -Folder $folder -Config $Cfg -Root $Root -DataFolder $DataFolder -Attachment "Righe di log del problema:`n$log"
    }
    catch {
        try { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        Write-Log 'ERRORE' "diagnosi di [$key] non partita: $($_.Exception.Message)"; return
    }
    $rc = $Cfg.Roles.supervisore
    Add-DiagnosisSession -Supervisor $Supervisor -Key $key -Session ([pscustomobject]@{ Id = $r.Id; Pid = $r.Pid; Startup = $r.Startup; Folder = $folder }) -Now $Now -Fingerprint $fingerprint -CycleAtLaunch $(if ($cycleInProgress) { $null } else { Get-Field $Observation.Dispatcher 'LastCycle' })
    $Supervisor.diagnosisSessions[-1]['model'] = $rc.model; $Supervisor.diagnosisSessions[-1]['effort'] = $rc.effort; $Supervisor.diagnosisSessions[-1]['cycleInProgress'] = [bool]$cycleInProgress
    Write-Log 'INFO' "diagnosi: lanciata la sessione $($r.Id) per [$key]"
    Save-Supervisor $Supervisor
}

# ---- gli avvisi --------------------------------------------------------------------------------------------------

# Come Telegram dice al log che un topic non si crea o non esiste piu.
$script:LogTelegram = { param($Message) Write-Log 'WARN' $Message }

# Manda un messaggio nel topic indicato. $true se e partito (o se Telegram non e configurato: resta nel log), $false se l'invio e fallito.
function Send-Message([string]$Topic, [string]$Text, [string]$Description, [bool]$Configured) {
    if ($WhatIf) { Write-Test "Telegram [topic $Topic] $Description`:`n$Text"; return $true }
    Write-Log 'AVVISO' $Description
    if (-not $Configured) { return $true }
    try { [void](Send-TelegramMessage -Text $Text -Topic $Topic -DataFolder $DataFolder -Log $script:LogTelegram); $true }
    catch { Write-Log 'ERRORE' "Telegram, $Description`: $($_.Exception.Message)"; $false }
}

# Il link di una voce che non ne ha: la pagina dell'organizzazione.
function Send-Urgent($AreaEntry, [string]$DefaultLink, [bool]$Configured, [datetime]$Now) {
    $text = Format-TelegramUrgent -AreaEntry $AreaEntry -Now $Now -DefaultLink $DefaultLink
    $link = if ($AreaEntry.Link) { $AreaEntry.Link } else { $DefaultLink }
    Send-Message 'urgenti' $text "urgente $($AreaEntry.Key): $($AreaEntry.Text) Cosa fare: $($AreaEntry.Action) $link" $Configured
}

function Send-Summary($Entries, [bool]$Configured, [datetime]$Now) {
    $text = Format-TelegramSummary -Entries $Entries -Now $Now
    Send-Message 'riepilogo' $text "riepilogo di $(@($Entries).Count) voci" $Configured
}

# I rilasci in attesa: un messaggio a se nel topic Rilasci. Per ogni area il link alla pipeline orchestrator del suo progetto ADO, trovata
# come la trova la vista (D44: Get-AdoBuildPipeline, Orchestratori), cioe la pipeline con "orchestrator" nel nome.
function Send-Releases($Groups, $Cfg, $Observation, [bool]$Configured, [datetime]$Now) {
    foreach ($g in @($Groups)) {
        $areaEntry = Find-MapEntry -Map $Cfg.Map -Area ([string]$g.Area)
        $project = if ($areaEntry) { [string]$areaEntry.adoProject } else { '' }
        $orch = @(@($Observation.Pipeline.Orchestrators) | Where-Object { $_ -and [string]$_.Project -eq $project -and [string]$_.Pipeline -match 'orchestrator' -and [int]$_.DefinitionId -gt 0 }) | Select-Object -First 1
        $link = if ($orch) { "$($Observation.OrganizationUrl.TrimEnd('/'))/$([uri]::EscapeDataString($project))/_build?definitionId=$([int]$orch.DefinitionId)" } else { '' }
        Add-Member -InputObject $g -NotePropertyName Project -NotePropertyValue $project -Force
        Add-Member -InputObject $g -NotePropertyName ReleaseLink -NotePropertyValue $link -Force
    }
    $text = Format-TelegramReleases -Groups $Groups -Now $Now
    Send-Message 'rilasci' $text "rilasci in attesa: $(@($Groups | ForEach-Object { @($_.Card).Count } | Measure-Object -Sum).Sum) card in $(@($Groups).Count) aree" $Configured
}

# La diagnosi appena pronta: un messaggio per diagnosi nel topic Diagnosi. Se non parte resta in supervisore.json e nel log.
function Send-Diagnosis([string]$Problem, [string]$Diagnosis, [datetime]$Now) {
    if ($WhatIf -or -not (Test-TelegramConfigured -DataFolder $DataFolder)) { return }
    try { [void](Send-TelegramMessage -Text (Format-TelegramDiagnosis -Problem $Problem -Diagnosis $Diagnosis -Now $Now) -Topic 'diagnosi' -DataFolder $DataFolder -Log $script:LogTelegram) }
    catch { Write-Log 'ERRORE' "Telegram, diagnosi: $($_.Exception.Message)" }
}
# ---- l'aggiornamento della suite (D53) ---------------------------------------------------------------------------

# I messaggi dell'aggiornamento, nel topic Aggiornamenti: la forma del testo e di Telegram.psm1, qui solo l'invio. Il lancio lo ricorda il
# modulo (aggiornamento.json): se l'invio fallisce lo dice il log e non ferma il giro.
function Send-Update([string]$Type, $Data, [datetime]$Now) {
    $parameters = @{ Type = $Type; Now = $Now }
    $topic = 'aggiornamenti'
    switch ($Type) {
        'aggiornato' { $parameters.Da = [string]$Data.From; $parameters.A = [string]$Data.To; $parameters.Pr = @($Data.Pr); $d = "suite aggiornata: $($Data.From) -> $($Data.To), $(@($Data.Pr).Count) PR" }
        'fallito' { $parameters.A = [string]$Data.To; $parameters.Failure = [string]$Data.Error; $d = "aggiornamento della suite fallito, tornato indietro: $($Data.Error)" }
        'attesa' { $parameters.A = [string]$Data.To; $parameters.Hours = [int]$Data.Hours; $d = "aggiornamento della suite in attesa da oltre $($Data.Hours) ore" }
        # la copia non e tornata com'era: e urgente, nel topic degli urgenti (le altre voci stanno nel topic Aggiornamenti)
        'copiaRotta' { $parameters.Type = 'copiaRotta'; $parameters.A = [string]$Data.Hash; $parameters.Failure = [string]$Data.Error; $d = "aggiornamento della suite: copia lasciata a meta: $($Data.Error)"; $topic = 'urgenti' }
    }
    $ok = Send-Message $topic (Format-TelegramUpdate @parameters) $d (Test-TelegramConfigured -DataFolder $DataFolder)
    if (-not $ok) { throw 'invio su Telegram non riuscito' }
}

# Un giro dell'aggiornamento (le regole sono in Aggiornamento.psm1). Mai fatale per il giro del supervisore: una copia senza git (non si
# aggiorna) non fa niente, un errore si scrive nel log.
function Invoke-SupervisorUpdate($SupervisorCfg, [datetime]$Now) {
    if (-not (Test-Path -LiteralPath (Join-Path $Root '.git'))) { return }
    try {
        # uno scriptblock semplice (non una chiusura): una chiusura non vede le funzioni di questo script
        $script:UpdateNow = $Now
        $send = { param($Type, $Data) Send-Update $Type $Data $script:UpdateNow }
        [void](Invoke-SuiteUpdate -Root $Root -DataFolder $DataFolder -SupervisorConfig $SupervisorCfg -Now $Now -DryRun:$WhatIf `
            -Log { param($Level, $Message) Write-Log $Level $Message } -Test { param($Message) Write-Test $Message } -Send $send)
    }
    catch { Write-Log 'ERRORE' "aggiornamento della suite non riuscito: $($_.Exception.Message)" }
}

# ---- il giro -----------------------------------------------------------------------------------------------------

function Invoke-Supervisor {
    $cfg = Get-Config -Root $Root -DataFolder $DataFolder
    $cs = Get-SupervisorConfig -Root $Root -DataFolder $DataFolder
    $now = (Get-Date).ToUniversalTime()
    $supervisor = Get-SupervisorState -Path $script:SupervisorPath
    $observation = Read-Observation $cfg $cs $now
    # le esecuzioni di prima di questa: dicono se il supervisore girava (un PC sospeso non e uno smistatore fermo)
    $observation.PreviousRuns = @($supervisor.runs)
    # la vista e giu dopo due mancate risposte di fila
    $supervisor.dashboardMissed = if ($observation.DashboardResponds) { 0 } else { 1 + [int]$supervisor.dashboardMissed }
    $observation.DashboardMissed = [int]$supervisor.dashboardMissed
    Remove-OldRetried -Supervisor $supervisor -Now $now

    $notRead = @(Get-UnreadSections $observation)
    # le firme si aggiornano solo se le card si sono lette: un giro senza lettura non e un giro in cui nessuna card si e mossa
    if ($observation.Card.Read) {
        $f = Update-CardSignatures $supervisor.firme $observation.Card.Lines $now
        $supervisor.firme = $f.Signatures
        $observation.Card.StopsForHours = $f.StopsForHours
    }

    # i rilasci in attesa: da quando, se la storia della card non lo dice, dal primo visto del supervisore
    if ($observation.Card.Read) { Set-ReleasesFrom -Supervisor $supervisor -Lines $observation.Card.Lines -Now $now }
    $problems = @(Get-SupervisorProblems $observation $supervisor $cs) + @(Get-EventsProblems -Supervisor $supervisor -Now $now)
    # i topic non si creano (al bot manca il permesso, o la chat non e un forum): una voce nel riepilogo, una volta sola
    $topic = Get-TelegramTopicProblem -DataFolder $DataFolder
    if ($topic -and -not $topic.Notified) {
        $problems += New-Problem $script:TopicPermissionKey 'Telegram: il bot non riesce a creare i topic del gruppo, e tutti i messaggi vanno nel topic generale.' 'dai al bot il permesso "Gestisci topic" nel gruppo (impostazioni del gruppo, amministratori)' '' -Elements @('permesso') -Remember $false
    }
    # i rilasci hanno un messaggio a parte nel topic Rilasci: i gruppi per area si prendono dalla voce di questo giro
    $releasesGroups = @(@($problems | Where-Object { $_.Key -eq 'rilasci' } | Select-Object -First 1) | ForEach-Object { Get-Field $_ 'Groups' })

    # i gesti, e solo quelli, ricordati subito: un gesto che non riesce e un problema in piu
    foreach ($g in @(Get-SupervisorRemedies $observation $supervisor $cs)) {
        $failure = Invoke-Remedy $g $supervisor $now
        if ($failure) { $problems += New-Problem "gesto-$($g.Type)" "Il gesto automatico '$($g.Type)' non e riuscito: $failure" 'controlla l''attivita pianificata o il run a mano' }
    }

    $prima = $supervisor.problems
    $supervisor.problems = Update-OpenProblems $prima $problems $now -SectionsNotRead $notRead
    Sync-KeptDiagnosis -Supervisor $supervisor -Prima $prima -Now $now
    if ($WhatIf) {
        foreach ($k in @($supervisor.problems.Keys | Sort-Object)) {
            $e = $supervisor.problems[$k]
            if ([int]$e.absences -gt 0) { continue }
            Write-Test "problema $(if ($e.urgent) { 'URGENTE' } else { 'riepilogo' })$(if ($e.fromDiagnosis) { ' (da diagnosi)' }) [$k]: $($e.text) -> $($e.azione) $($e.link)"
        }
        if (@($supervisor.problems.Values | Where-Object { [int]$_.absences -eq 0 }).Count -eq 0) { Write-Test 'nessun problema aperto' }
    }
    Save-Supervisor $supervisor

    # prima degli avvisi: una diagnosi appena arrivata finisce nel riepilogo
    Invoke-ProblemsDiagnosis $supervisor $cfg $cs $observation $now

    $plan = Get-NoticePlan -Supervisor $supervisor -Now $now -Config $cs -PcStartup $observation.PcStartup
    $configured = Test-TelegramConfigured -DataFolder $DataFolder
    if (-not $configured) { Write-Log 'WARN' 'Telegram non configurato: gli avvisi vanno solo nel log' }
    # ogni invio si ricorda subito: un salvataggio che non riesce non deve far rispedire gli urgenti a ogni giro
    foreach ($u in @($plan.Urgent)) {
        if (Send-Urgent $u $observation.OrganizationUrl $configured $now) {
            Register-SentNotices -Supervisor $supervisor -Keys @($u.Key) -Now $now
            Save-Supervisor $supervisor
        }
    }
    if ($plan.SendSummary) {
        # i rilasci escono dal riepilogo e vanno nel loro topic, con lo stesso ritmo (stesse regole di ricordo, stessa fascia)
        $releases = @($plan.Summary | Where-Object { $_.Key -eq 'rilasci' })
        $others = @($plan.Summary | Where-Object { $_.Key -ne 'rilasci' })
        $startedAll = $true
        if ($others.Count -gt 0) {
            if (Send-Summary $others $configured $now) {
                Register-SentNotices -Supervisor $supervisor -Keys @($others | ForEach-Object { $_.Key }) -Now $now
                if ($configured -and -not $WhatIf -and $script:TopicPermissionKey -in @($others | ForEach-Object { $_.Key })) {
                    try { Set-TelegramNotifiedPermission -DataFolder $DataFolder } catch { Write-Log 'ERRORE' "telegram-topic.json non si salva: $($_.Exception.Message)" }
                }
                Save-Supervisor $supervisor
            }
            else { $startedAll = $false }
        }
        if ($releases.Count -gt 0) {
            if ($releasesGroups.Count -eq 0) { Write-Log 'WARN' 'rilasci in attesa: le card non si sono lette in questo giro, il messaggio aspetta' ; $startedAll = $false }
            elseif (Send-Releases $releasesGroups $cfg $observation $configured $now) {
                Register-SentNotices -Supervisor $supervisor -Keys @('rilasci') -Now $now
                Save-Supervisor $supervisor
            }
            else { $startedAll = $false }
        }
        # la fascia si consuma solo se tutto e partito: quello che non e partito si rimanda, il resto e gia ricordato come detto
        if ($startedAll) {
            Register-SentNotices -Supervisor $supervisor -Keys @() -Bands @($plan.Bands) -Now $now
            Save-Supervisor $supervisor
        }
    }
    else {
        # niente da dire: la fascia si consuma lo stesso, senza messaggio
        if ($WhatIf) { Write-Test "riepilogo non dovuto ora o vuoto ($($plan.Pending) voci da dire alla prossima fascia)" }
        Register-SentNotices -Supervisor $supervisor -Keys @() -Bands @($plan.Bands) -Now $now
    }
    $supervisor.lastExecution = $now.ToString('o')
    Add-SupervisorExecution -Supervisor $supervisor -Now $now
    Save-Supervisor $supervisor

    # D53: in fondo, dopo tutti i controlli e gli avvisi di questo giro: una suite che si aggiorna cambia il codice sotto i piedi
    Invoke-SupervisorUpdate $cs $now
}

# Il supervisore stesso si e fermato: lo dice, una volta, finche il giro non torna a funzionare (il segno su file). Prima prova
# l'invio, poi scrive il segno: se Telegram non c'e o fallisce, resta solo il log e si riprova al giro dopo.
function Send-DeadSupervisor([string]$Failure) {
    try {
        if (Test-Path -LiteralPath $script:DeadSign) { return }
        $areaEntry = [pscustomobject]@{ Text = "Il supervisore si è fermato: il giro è finito in errore. $Failure"; Action = 'guarda il log del supervisore (cartella dati, log/supervisore-AAAA-MM-GG.log) e lancia src/Supervisore.ps1 -WhatIf'; Link = ''; Remembered = $false; Hold = '' }
        $url = Get-AdoOrganizationUrl
        $text = Format-TelegramUrgent -AreaEntry $areaEntry -Now ([datetime]::UtcNow) -DefaultLink $url
        if ($WhatIf) { Write-Test "Telegram [topic urgenti] il supervisore si e fermato:`n$text"; return }
        if (-not (Test-TelegramConfigured -DataFolder $DataFolder)) { return }
        [void](Send-TelegramMessage -Text $text -Topic 'urgenti' -DataFolder $DataFolder -Log $script:LogTelegram)
        [IO.File]::WriteAllText($script:DeadSign, [datetime]::UtcNow.ToString('o'), [Text.UTF8Encoding]::new($false))
    }
    catch { Write-Log 'ERRORE' "avviso del supervisore fermo non mandato: $($_.Exception.Message)" }
}

try {
    Invoke-Supervisor
    # il giro e tornato a funzionare: un prossimo guasto si dira di nuovo
    if (-not $WhatIf) { Remove-Item -LiteralPath $script:DeadSign -Force -ErrorAction SilentlyContinue }
}
catch {
    Write-Log 'ERRORE' "giro del supervisore interrotto: $($_.Exception.Message)"
    Send-DeadSupervisor (Get-ShortLine ([string]$_.Exception.Message) 250)
    # D53: come lo smistatore, un giro a vuoto (-WhatIf) che si interrompe esce con un codice che la verifica dell'aggiornamento vede
    if ($WhatIf) { exit 1 }
}
