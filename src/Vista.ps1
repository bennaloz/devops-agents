#requires -Version 7
# La vista di cosa fanno gli agenti, da lasciare aperta in un terminale. Solo lettura: non scrive ne lo stato, ne il log,
# ne Azure DevOps, e non lancia ne ferma sessioni.
#   pwsh -NoProfile -File src/Vista.ps1             # stampa una volta
#   pwsh -NoProfile -File src/Vista.ps1 -Segui      # ridisegna ogni -Secondi (10)
#   pwsh -NoProfile -File src/Vista.ps1 -Html -Segui -Apri   # la stessa vista come pagina HTML (vedi sotto)
# Nel terminale tre blocchi: In corso (le sessioni aperte, con le ultime azioni dell'agente), In coda / ferme (le card senza
# sessione e il perche, con il ruolo a cui andranno) e Da fare tu (i gesti che aspettano una persona). Nella pagina HTML una
# kanban per agente: una colonna per ruolo (sessioni in corso in cima, coda sotto), la colonna dell'operatore e quella della
# pipeline. Il perche e il ruolo li decide Decisioni.psm1, la stessa funzione che usa lo smistatore: qui non c'e nessuna regola.
# La parte locale (stato, uscita delle sessioni) si rilegge a ogni disegno; Azure DevOps ogni -SecondiAdo, per non
# interrogarlo a ogni disegno. Se non risponde, la vista mostra la parte locale con un avviso.
# Sotto la kanban la sezione "Pipeline di build": i run di tutti i progetti dell'organizzazione (in corso, in coda, in attesa di
# approvazione, falliti nelle ultime 24 ore) con il link a ogni run, e un link alle PR di tutti i progetti. Stessa lettura e stesso
# ritmo di Azure DevOps (-SecondiAdo), ma indipendente: se non risponde la sezione lo dice e gli agenti restano.
# Nella scheda Agenti, sotto kanban e catene, la sezione "Apprendimento" (D46): per ruolo e per settimana i blocchi, gli on-hold, le correzioni
# e le lezioni applicate (dal registro dello smistatore: un file, e il riassunto si ricalcola solo se il file e cambiato), le lezioni che
# hanno evitato un blocco finora e le lezioni in prova in attesa di conferma. Le lezioni sono git piu Azure DevOps, una lettura per ruolo
# e per repo (dentro MemoriaRepo fetch e PR si pagano una volta ogni pochi minuti): hanno il loro timer (-SecondiMemoria, piu lento di
# -SecondiAdo) e si leggono solo con -Html. Con -Segui il primo disegno non le aspetta (la sezione dice "lettura in corso"). Se una lettura
# fallisce la sezione lo dice e il resto della pagina si disegna.
# Su ogni scheda con una PR c'e una riga: numero col link, stato della validazione (verde, rossa, in corso, in conflitto, assente) e,
# se rossa o in corso, il link al log della build. Sono gli stessi dati dello smistatore (Get-AdoPr); senza PR niente riga.
# Con -Segui, a ogni giro la vista guarda se src/*.ps1, src/*.psm1 o config/*.json sono cambiati dall'avvio: se lo stesso cambio si
# vede in due giri di fila (un pull a meta scrittura no) esce con il codice 75: il supervisore (il processo dell'utente, che con
# -Segui non disegna) lo rilancia nella stessa finestra con gli stessi parametri, -Apri solo la prima volta.
# I dati e il disegno sono separati: Get-ModelloVista costruisce il modello (oggetti), Get-TestoVista lo disegna nel
# terminale e New-PaginaVista (VistaHtml.psm1) in una pagina. Con -Html la pagina e scritta in <cartella dati>ista.html
# (-PercorsoHtml per cambiarlo) con un file temporaneo e un rename, cosi il browser non ne legge mai meta; si ricarica da
# sola ogni -Secondi. -Apri la apre nel browser predefinito alla prima scrittura.
# Con -Html accanto a vista.html la vista scrive ufficio.html e ufficio.json: l'ufficio come mini videogioco su canvas (personaggi alla scrivania,
# in pausa, in fila alla porta di Titolare, consegne fra ruoli), letto dagli stessi dati. Il dato vero lo traduce Get-ModelloUfficio
# (VistaUfficio.psm1), il gioco sta in src/ufficio/ e lo compone VistaUfficioPagina.psm1; la pagina rilegge ufficio.json da sola.
# Sempre con -Html, accanto a vista.html la vista scrive una pagina sessione-<id>.html per ogni sessione in corso: lo stream
# dell'agente (testo, strumenti, risultati, esito), linkata dalla sua scheda. Quando la sessione finisce la pagina resta, con
# "sessione finita" in cima (scritta all'ultimo disegno); le pagine piu vecchie di 7 giorni si cancellano.
# Scrive anche una pagina brief-<ruolo>.html per ogni ruolo di config/ruoli.json: il brief (il Markdown che la sessione riceve
# come istruzioni) convertito in HTML, linkata dall'intestazione della colonna del ruolo. Si riscrive solo se il file del brief
# e piu recente della pagina o se la pagina manca. Sono i soli file che la vista scrive: dati e stato dello smistatore non si toccano.
# Con -Html -Segui la vista e anche un server locale (VistaServer.psm1, HttpListener solo su http://localhost:<-Porta>/, default
# 18799): serve vista.html, sessione-*.html e brief-*.html dalla cartella dove li scrive (e li scrive su disco come sempre), e
# ha due comandi. POST /giro: il pulsante "Avvia smistatore" in testa alla pagina avvia l'attivita pianificata dello smistatore. POST
# /aggiorna: il pulsante "Aggiorna agenti e card" fa rileggere subito Azure DevOps (di solito ogni -SecondiAdo). Lo smistatore
# parte con Start-ScheduledTask; se gira gia lo dice e non ne avvia un altro. Ogni avvio della vista genera un token casuale,
# scritto nella pagina, che i due POST vogliono in un header (senza: 403). Il server vive nel processo figlio e si serve fra un disegno e
# l'altro (Invoke-RichiesteVista), senza fermare il ciclo; prima del riavvio per codice cambiato la porta si libera.
# POST /soglia (D51, integrazione 2026-11-24): i comandi della riga quota alzano la soglia o ignorano la riserva fino al reset settimanale
# (soglia-quota.json nella cartella dati, scritto da Vista.ps1 con Get-OverrideSogliaQuota); la riga quota e il banner di blocco ci sono anche senza server.
# POST /aggiorna-suite e POST /automatico?attivo=0|1 (D53): il riquadro Suite della scheda Agenti ha "Aggiorna adesso" (scrive la richiesta
# aggiorna-suite.richiesta e avvia l'attivita del supervisore, che e chi aggiorna) e l'interruttore dell'aggiornamento automatico
# (impostazioni.json). La vista legge soltanto aggiornamento.json; non aggiorna mai.
# -Apri apre http://localhost:<porta>/vista.html. Senza server (porta occupata, o senza -Segui) la pagina si apre da file, senza
# pulsante. Il testo nel terminale non cambia e non ha server.
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
[CmdletBinding()]
param(
    [Alias('Segui')][switch]$Follow,
    [switch]$Html,
    [Alias('Apri')][switch]$Open,
    [Alias('PercorsoHtml')][string]$HtmlPath,
    [Alias('Secondi')][int]$Seconds = 10,
    [Alias('SecondiAdo')][int]$AdoSeconds = 60,
    [Alias('SecondiMemoria')][int]$MemorySeconds = 300,
    [Alias('Porta')][int]$Port,
    [Alias('CartellaDati')][string]$DataFolder,
    [Alias('Radice')][string]$Root
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
Import-Module (Join-Path $PSScriptRoot 'VistaCodice.psm1') -Global
# Con -Segui il processo dell'utente e solo un supervisore: lancia la vista come figlio (VISTA_FIGLIO lo segna) e lo rilancia
# finche esce col codice di riavvio. Cosi i processi sono sempre due, e il terminale resta quello. Senza -Segui niente supervisore.
if ($Follow -and -not $env:VISTA_FIGLIO) {
    # Se un'altra vista -Segui di questa radice e gia viva (non io, non i miei figli) non ne parte una seconda: tengono la stessa porta.
    Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
    $others = @(Get-RootDashboardProcesses $Root -DifferentFrom $PID)
    if ($others.Count -gt 0) { Write-Host "Una vista di questa radice e gia in esecuzione (pid $($others[0].ProcessId)): esco."; exit 0 }
    $env:VISTA_FIGLIO = '1'
    $pwsh = (Get-Process -Id $PID).Path
    $copy = $PSBoundParameters
    $self = $PSCommandPath
    $launch = { param($first) & $pwsh -NoProfile -File $self @(Get-ChildArguments $copy $first) | Out-Host; $LASTEXITCODE }.GetNewClosure()
    $code = Invoke-DashboardSupervisor $launch
    exit $code
}
# Le date del codice si fissano prima di caricarlo: quello che cambia dopo e quello che la vista non ha ancora.
$startupCodeDate = Get-CodeDate $Root
foreach ($m in 'Comune', 'Config', 'Ado', 'Stato', 'Decisioni', 'Sessioni', 'Memoria', 'MemoriaRepo', 'Supervisione', 'Impostazioni', 'Aggiornamento', 'VistaSuite', 'VistaUfficioPannello', 'VistaHtml', 'VistaRitmo', 'VistaServer', 'VistaUfficio', 'VistaUfficioPagina') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global
}
. (Join-Path $PSScriptRoot 'Istantanea.ps1')
if (-not $DataFolder) { $DataFolder = Get-DataFolder }
$script:StatePath = Join-Path $DataFolder 'stato.json'
$script:QuotaPath = Join-Path $DataFolder 'quota.json'
$script:ThresholdPath = Get-DefaultQuotaThresholdPath $DataFolder
if (-not $HtmlPath) { $HtmlPath = Join-Path $DataFolder 'vista.html' }
if (-not $Port) { $Port = Get-DashboardPort }

# ---- Azure DevOps ------------------------------------------------------------------------------------------------

# Per ogni card mia della board: il titolo e, se non ha una sessione, cosa ne pensa Decisioni (azioni, motivo, gesto) e il
# ruolo a cui andra (quello del primo LanciaSessione, o quello che porta il motivo).
# Lo stato e una copia in memoria: le voci nuove che Get-StatoCard vi crea non vengono mai salvate.
function Get-AdoData($Cfg, $State) {
    $io = Get-AdoCurrentUser
    $userId = [string]$io.Id
    $activeSessions = @(Get-ActiveAdoCards)
    # D60: le Feature aperte, per la sezione delle priorita e perche la coda dica le card in pausa come le vede lo smistatore
    $feature = @(Get-OpenAdoFeatures)
    $ctx = New-CycleContext $Cfg $activeSessions $userId $script:QuotaPath $script:ThresholdPath $feature
    Update-ContextSessions $ctx $State
    $titles = @{}; $taskTitles = @{}; $states = @{}; $progress = @{}; $prSessions = @{}; $queue = @(); $links = [System.Collections.Generic.List[object]]::new(); $featureGroup = @{}
    foreach ($c in $activeSessions) {
        $titles["$($c.Id)"] = [string]$c.Title
        $states["$($c.Id)"] = [string]$c.State
        if (-not (Test-CardIsMine $c $userId)) { continue }
        $areaEntry = Find-MapEntry -Map $Cfg.Map -Area $c.Area
        if (-not $areaEntry) { continue }
        $sc = Get-CardState -State $State -Id $c.Id
        # D52: la funzionalita della card, per raggruppare le card sotto la Feature e per le catene. Get-FunzionalitaCard legge una volta per
        # Feature (la cache e quella del contesto, che la riga della card riusa); una card isolata non legge niente. Se non si legge niente.
        $fun = $null
        try { $fun = New-DashboardFeatureGroup (Get-CardFeatureGroup $Cfg $c $ctx $areaEntry) } catch { }
        if ($fun -and -not $featureGroup.ContainsKey("$($fun.Feature)")) { $featureGroup["$($fun.Feature)"] = $fun }
        if ($null -ne $sc['session']) {
            # una card con la sessione non ha una riga in coda: i suoi predecessori si leggono qui, per le catene
            try { $pc = @(Get-CardPredecessors $c $State); if ($pc.Count -gt 0) { $links.Add([pscustomobject]@{ Id = [int]$c.Id; State = [string]$c.State; Predecessors = $pc; FeatureId = $(if ($fun) { $fun.Feature } else { $null }) }) } } catch { }
            # l'istantanea per le card con sessione non si costruisce: la PR si legge sul ramo salvato; se non si legge, niente riga
            if ($sc['branch']) {
                try { $p = New-PrDashboard (Get-AdoPr -Project $areaEntry.adoProject -Repo $areaEntry.repo -Branch ([string]$sc['branch']) -Destination (Get-CardDestination $sc)) $areaEntry; if ($p) { $prSessions["$($c.Id)"] = $p } } catch { }
            }
            $task = Get-Field $sc['session'] 'task'
            if ($task) {
                try {
                    $children = @(Get-AdoTaskChildren -CardId $c.Id)
                    foreach ($t in $children) { $taskTitles["$($t.Id)"] = [string]$t.Title }
                    $progress["$($c.Id)"] = Get-TaskProgress $Cfg $children
                } catch { }
            }
            continue
        }
        $line = Get-QueueLine $Cfg $c $areaEntry $sc $State $script:StatePath $ctx $links
        $queue += [pscustomobject]$line
    }
    # le card con una sessione che la board non elenca (altro assegnatario, area uscita dalla mappa): il titolo si prova a leggere
    foreach ($k in $State.Keys) {
        if ($null -eq $State[$k] -or $null -eq $State[$k]['session'] -or $titles.ContainsKey($k)) { continue }
        try { $titles[$k] = [string](Get-AdoCard -Id ([int]$k)).Title } catch { }
    }
    $priority = @(Get-DashboardPriority $feature $activeSessions $Cfg.States)
    [pscustomobject]@{ Titles = $titles; TaskTitles = $taskTitles; States = $states; Progress = $progress; Prs = $prSessions; Queue = $queue; Links = @($links); FeatureGroup = @(Get-OrderedFeatureGroups $featureGroup $priority); Repo = (Get-RepoPerCard $Cfg $activeSessions)
        # le card col tag on-hold in questa lettura: la lista bianca di POST /togli-attesa (D37) e il segno sulla voce
        OnHold = @($activeSessions | Where-Object { @($_.Tag) -contains [string]$Cfg.States.tagOnHold } | ForEach-Object { [int]$_.Id })
        # D60: le Feature aperte in ordine di priorita, con le card attive di ognuna; anche la lista bianca di POST /ordine e /pausa
        Priority = $priority }
}

# D60: le funzionalita della vista, una per Feature aperta, nell'ordine di priorita: le D52 come le legge Get-FunzionalitaCard, le altre
# (senza card di chiusura) con le card attive figlie. Ognuna dice se e in pausa. Le D52 che non sono fra le aperte lette vanno in fondo, per id.
function Get-OrderedFeatureGroups($D52, $Priority) {
    $done = @{}
    $list = foreach ($p in @($Priority)) {
        $f = if ($D52.ContainsKey("$($p.Id)")) { $D52["$($p.Id)"] }
             else { [pscustomobject]@{ Feature = [int]$p.Id; Title = [string]$p.Title; FeatureState = [string]$p.State; Closing = $null; ClosingTitle = $null; ClosingState = $null; IsClosing = $false; Siblings = @($p.Children) } }
        $f | Add-Member -NotePropertyName Pause -NotePropertyValue ([bool]$p.Pause) -Force
        $done["$($p.Id)"] = $true
        $f
    }
    @($list) + @($D52.Values | Where-Object { -not $done.ContainsKey("$($_.Feature)") } | Sort-Object Feature)
}

# D60: le Feature aperte nell'ordine del backlog (Get-OrdineFeature), ognuna con stato, pausa e quante card attive ha (e quante in pausa da sole).
function Get-DashboardPriority($Feature, $ActiveSessions, $States) {
    $tag = [string]$States.tagPaused
    @(foreach ($f in (Get-FeatureOrder $Feature)) {
        $children = @($ActiveSessions | Where-Object { "$(Get-Field $_ 'ParentId')" -eq "$($f.Id)" })
        [pscustomobject]@{
            Id = [int]$f.Id; Title = [string]$f.Title; State = [string]$f.State; UrlCard = (Get-DashboardCardUrl $f.Id)
            Pause = [bool]($tag -and @($f.Tag) -contains $tag); Card = $children.Count
            CardInPause = @($children | Where-Object { $tag -and @($_.Tag) -contains $tag }).Count
            Children = @($children | ForEach-Object { [pscustomobject]@{ Id = [int]$_.Id; Title = [string]$_.Title; State = [string]$_.State; Tag = @($_.Tag) } })
        }
    })
}

# Le lezioni in prova di ogni ruolo, per comune e per ogni repo della mappa: Get-MemoriaDelRuolo legge git e la PR della memoria e
# non lancia mai, dice nei Motivi cosa ha dovuto saltare. Una chiamata per ruolo e repo la da gia con comune: comune si tiene una
# volta per ruolo. Se una lettura lancia (non dovrebbe) si lascia salire: la sezione dice l'errore e le lezioni restano non lette.
# Ritorna Lezioni (le sole in prova: Id, Ruolo, Repo = comune o il repo, Situazione, Testo = il blocco intero), Stabili (le gia
# confermate, stessi campi: stessa lettura, nessun file in piu), Conosciute (id -> card d'origine di tutte le
# lezioni lette, stabili comprese: serve a dire quali hanno evitato un blocco) e Avvisi (i motivi distinti: lo stesso fetch fallito
# lo dicono tutti i ruoli e si mostra una volta).
function Get-DashboardLessonsInTrial($Cfg, [string]$Root) {
    $project = Get-MemoryProject; $repoAdo = Get-MemoryAdoRepo
    $repos = @($Cfg.Map.areas | ForEach-Object { [string]$_.repo } | Select-Object -Unique)
    if ($repos.Count -eq 0) { $repos = @('comune') }
    $lessons = [System.Collections.Generic.List[object]]::new(); $stable = [System.Collections.Generic.List[object]]::new(); $all = [System.Collections.Generic.List[object]]::new(); $notices = [System.Collections.Generic.List[string]]::new(); $seen = @{}
    foreach ($role in @($Cfg.Roles.PSObject.Properties.Name)) {
        foreach ($repo in $repos) {
            $m = Get-RoleMemory -Root $Root -Role $role -Repo $repo -Project $project -RepoAdo $repoAdo
            foreach ($reason in @($m.Reasons)) { if ([string]$reason -notin $notices) { $notices.Add([string]$reason) } }
            foreach ($f in @($m.File)) {
                if ($seen.ContainsKey("$role|$($f.Name)")) { continue }
                $seen["$role|$($f.Name)"] = $true
                foreach ($l in @(Get-LessonsWithLabel -Develop $f.Develop -InTrial $f.InTrial)) {
                    $all.Add($l)
                    $areaEntry = [pscustomobject]@{ Id = $l.Id; Role = $role; Repo = [string]$f.Name; Situation = $l.Situation; Text = [string]$l.Text }
                    if ($l.InTrial) { $lessons.Add($areaEntry) } else { $stable.Add($areaEntry) }
                }
            }
        }
    }
    [pscustomobject]@{ Lessons = @($lessons); Stable = @($stable); Known = (ConvertTo-KnownLessons $all); Notices = @($notices) }
}

# Il repo di ogni card attiva, dalla mappa: serve a dire dove lavora una sessione.
function Get-RepoPerCard($Cfg, $ActiveSessions) {
    $r = @{}
    foreach ($c in @($ActiveSessions)) {
        $v = Find-MapEntry -Map $Cfg.Map -Area $c.Area
        if ($v) { $r["$($c.Id)"] = [string]$v.repo }
    }
    $r
}

# ---- il modello --------------------------------------------------------------------------------------------------
# Oggetti, non stringhe: i due disegnatori (testo e HTML) leggono da qui e non decidono niente.

function Format-Token([int64]$N) {
    if ($N -lt 1000) { return "$N token" }
    "$(([double]$N / 1000).ToString('0.0', [cultureinfo]::InvariantCulture))k token"
}

# Il link alla card sulla board, o null se non si sa calcolare (config illeggibile): il numero resta testo.
function Get-DashboardCardUrl($Id) {
    try { Get-AdoUrlCard -Id ([int]$Id) } catch { $null }
}

function Get-DashboardSessions($State, $Data) {
    foreach ($k in @(Get-CardIdWithSession $State | ForEach-Object { [string]$_ })) {
        $s = $State[$k]['session']
        $task = Get-Field $s 'task'
        $start = ConvertTo-DataUtc (Get-Field $s 'start')
        $p = Get-SessionProgress -Id ([string](Get-Field $s 'id')) -DataFolder $DataFolder
        [pscustomobject]@{
            Id = [int]$k
            UrlCard = (Get-DashboardCardUrl $k)
            SessionId = [string](Get-Field $s 'id')
            Title = if ($Data -and $Data.Titles.ContainsKey($k)) { $Data.Titles[$k] } else { $null }
            Repo = if ($Data -and $Data.Repo.ContainsKey($k)) { $Data.Repo[$k] } else { $null }
            AdoState = if ($Data -and $Data.States.ContainsKey($k)) { $Data.States[$k] } else { $null }
            Role = [string](Get-Field $s 'role')
            Task = if ($task) { $task } else { $null }
            TaskTitle = if ($task -and $Data -and $Data.TaskTitles.ContainsKey("$task")) { $Data.TaskTitles["$task"] } else { $null }
            Minutes = if ($start) { [int][math]::Floor(((Get-Now) - $start).TotalMinutes) } else { $null }
            Alive = [bool](Test-AliveSession -ProcessId ([int](Get-Field $s 'pid')) -Startup (Get-Field $s 'startup'))
            Token = [int64]$p.Token
            TokenText = if ($p.Token -gt 0) { Format-Token $p.Token } else { $null }
            Actions = @($p.Actions)
            Progress = if ($Data -and $Data.Progress.ContainsKey($k)) { $Data.Progress[$k] } else { $null }
            Pr = if ($Data -and $Data.Prs.ContainsKey($k)) { $Data.Prs[$k] } else { $null }
        }
    }
}

# Il gruppo in cui sta una card in coda: il tipo del motivo che ha deciso Decisioni, poi i casi senza motivo.
function Get-QueueType($R) {
    if ($R.Error) { return 'altro' }
    if ($R.Reason) { return [string](Get-Field $R.Reason 'Type') }
    'altro'
}

# La fase del flusso in cui sta una card, dallo stato sulla board: e solo il nome mostrato accanto al verbo dell'operatore.
function Get-FlowPhase($States, $R) {
    switch (Get-StateKey $States ([string]$R.State)) {
        { $_ -in 'draft', 'new', 'needsClarification' } { return 'analisi' }
        { $_ -in 'readyToDevelop', 'inDevelopment' } { return 'sviluppo' }
        { $_ -in 'inReview', 'readyToMerge' } { return 'revisione' }
        'deployingToTest' { return 'deploy in Test' }
        'automatedTest' { return 'collaudo' }
        'humanTest' { return 'prova in Test' }
        'inFeatureBranch' { return 'feature branch' }
        'readyToDeployTest' { return 'deploy di develop' }
        { $_ -in 'readyToRelease', 'releasing' } { return 'rilascio' }
        default { return $null }
    }
}

# Il verbo mostrato per ogni attivita dell'operatore (quale attivita e lo decide Get-AttivitaOperatore in Decisioni).
$script:ActivityVerbs = @{ sblocca = 'Sblocca'; rispondi = 'Rispondi'; prova = 'Prova in Test'; rilascia = 'Rilascia'; deployTest = 'Deploy di develop in Test' }

function Get-QueueText($R) {
    if ($R.Error) { "non letta: $($R.Error)" }
    elseif ($R.Reason) { Format-QueueReason $R.Reason }
    elseif ($R.Actions -gt 0) { 'pronta al prossimo giro' }
    elseif ($R.ManualAction) { 'aspetta la prova in Test del richiedente' }
    else { 'nessuna azione prevista' }
}

# Cosa deve fare una persona perche una predecessora non ancora unita si muova; $null se avanza da sola. Una card in Draft
# non la prende nessuno (le card create dagli agenti nascono li: va spostata in New), una in New senza il tag agenti
# nemmeno, e una rimossa tiene ferma la dipendente finche non si toglie il link (Test-PredecessoreUnito).
function Get-PredecessorManualAction($States, $P, [int]$Dependent) {
    $tag = @(Get-Field $P 'Tag')
    # D57: una predecessora in on-hold aspetta una persona come la dipendente: il suo gesto, da indicazioniAttesa
    if ($States.tagOnHold -and [string]$States.tagOnHold -in $tag) { return Format-PredecessorManualActionOnHold (Get-Field $P 'HoldDirections') }
    switch (Get-StateKey $States ([string]$P.State)) {
        'draft' { return 'spostala in New' }
        'new' { if ($States.tagAgents -notin $tag) { return "dalle il tag $($States.tagAgents)" } }
        'removed' { return "togli il link Predecessor dalla #$Dependent" }
    }
    $null
}

# Le predecessore che tengono ferma la card (il motivo 'predecessori' di Decisioni), ognuna con link, stato e il gesto
# che tocca a una persona. Nessuna se la card non aspetta predecessori.
function Get-PredecessorHolds($States, $R) {
    if (-not $R.Reason -or (Get-Field $R.Reason 'Type') -ne 'predecessori') { return @() }
    @(foreach ($p in @(Get-Field $R.Reason 'Predecessors')) {
        if ($null -eq $p) { continue }
        [pscustomobject]@{ Id = [int]$p.Id; UrlCard = (Get-DashboardCardUrl $p.Id); State = [string]$p.State; Key = (Get-StateKey $States ([string]$p.State)); ManualAction = (Get-PredecessorManualAction $States $p ([int]$R.Id)) }
    })
}

# Come sta una card nella catena: unita (il suo lavoro e in develop, lo dice Decisioni), in lavorazione (ha un ramo che
# avanza verso develop o una sessione), in coda.
# FeatureId (D52): la Feature della card che aspetta, per cui una predecessora In feature branch della stessa Feature vale come unita.
function Get-ChainNodeState($States, $P, $WithSession, $FeatureId = $null) {
    if (Test-MergedPredecessor $States $P $FeatureId) { return 'unita' }
    if ([int]$P.Id -in $WithSession) { return 'lavorazione' }
    if ((Get-StateKey $States ([string]$P.State)) -in (Get-StatesWithBranch)) { return 'lavorazione' }
    'coda'
}

# Le card collegate da predecessori formano una catena: i suoi nodi in ordine di profondita (prima i predecessori).
# $Righe: per ogni card mia con predecessori, in qualunque stato e con o senza sessione, Id, Stato e Predecessori (Get-DatiAdo).
# Una card unita resta nella catena; la catena sparisce solo quando non ha piu nessuna card aperta (tutti i nodi sono uniti).
# $Dove: per id, dove sta la stessa card nella kanban (chi ce l'ha adesso o chi la prendera); le card fuori dalle righe lette
# mostrano solo lo stato sulla board.
# $StatoLocale: lo stato dello smistatore, da cui una card con riga prende prId e cartella (servono a dire se Ready to release e unita).
function Get-DashboardChains($Lines, $Data, $States, $WithSession, $Where, $LocalState = @{}) {
    $nodes = @{}; $boardState = @{}; $edges = [System.Collections.Generic.List[object]]::new(); $inFeatureNotUnit = @{}
    foreach ($r in $Lines) {
        if (@($r.Predecessors).Count -eq 0) { continue }
        $boardState["$($r.Id)"] = [string]$r.State
        $local = if ($LocalState.ContainsKey("$($r.Id)")) { $LocalState["$($r.Id)"] } else { $null }
        $own = Get-ChainNodeState $States ([pscustomobject]@{ Id = $r.Id; State = $r.State; prId = $(if ($local) { $local['prId'] } else { $null }); folder = $(if ($local) { $local['folder'] } else { $null }) }) $WithSession
        # un nodo gia segnato unita (da un'altra riga che lo ha come predecessore) non si declassa: l'esito non dipende dall'ordine
        if (-not ($nodes.ContainsKey("$($r.Id)") -and $nodes["$($r.Id)"] -eq 'unita')) { $nodes["$($r.Id)"] = $own }
        foreach ($p in @($r.Predecessors)) {
            $state = Get-ChainNodeState $States $p $WithSession (Get-Field $r 'FeatureId')
            # D52: In feature branch e unita per la dipendente della stessa Feature e non per le altre: basta una dipendente per cui non lo e
            if ($state -ne 'unita' -and (Get-StateKey $States ([string]$p.State)) -eq 'inFeatureBranch') { $inFeatureNotUnit["$($p.Id)"] = $true }
            if (-not $boardState.ContainsKey("$($p.Id)")) { $boardState["$($p.Id)"] = [string]$p.State }
            if (-not $nodes.ContainsKey("$($p.Id)") -or $state -eq 'unita') { $nodes["$($p.Id)"] = $state }
            $edges.Add(@([int]$p.Id, [int]$r.Id))
        }
    }
    if ($nodes.Count -eq 0) { return @() }
    # un nodo In feature branch e unita solo se lo e per tutte le sue dipendenti (l'unita di un altro stato non dipende da chi guarda)
    foreach ($k in $inFeatureNotUnit.Keys) { if ($nodes[$k] -eq 'unita') { $nodes[$k] = 'lavorazione' } }
    $group = @{}; foreach ($k in $nodes.Keys) { $group[$k] = [int]$k }
    do {
        $changed = $false
        foreach ($e in $edges) {
            $m = [math]::Min($group["$($e[0])"], $group["$($e[1])"])
            foreach ($i in 0, 1) { if ($group["$($e[$i])"] -ne $m) { $group["$($e[$i])"] = $m; $changed = $true } }
        }
    } while ($changed)
    $depth = @{}; foreach ($k in $nodes.Keys) { $depth[$k] = 0 }
    for ($cycle = 0; $cycle -lt $nodes.Count; $cycle++) {
        foreach ($e in $edges) { $depth["$($e[1])"] = [math]::Max($depth["$($e[1])"], $depth["$($e[0])"] + 1) }
    }
    foreach ($g in @($group.Values | Sort-Object -Unique)) {
        $ids = @($nodes.Keys | Where-Object { $group[$_] -eq $g } | Sort-Object { $depth[$_] }, { [int]$_ })
        if (@($ids | Where-Object { $nodes[$_] -ne 'unita' }).Count -eq 0) { continue }
        [pscustomobject]@{
            Nodes = @($ids | ForEach-Object {
                [pscustomobject]@{
                    Id = [int]$_; UrlCard = (Get-DashboardCardUrl $_); State = $nodes[$_]
                    Title = $(if ($Data -and $Data.Titles.ContainsKey($_)) { $Data.Titles[$_] } else { $null })
                    BoardState = $boardState[$_]
                    Where = $(if ($nodes[$_] -eq 'unita') { 'unita' } elseif ($Where.ContainsKey($_)) { $Where[$_] } else { $null })
                }
            })
        }
    }
}

# D52: le funzionalita, ognuna con la sua Feature, la card di chiusura (con il suo stato) e le sorelle. $Funzionalita: le funzionalita lette
# da Get-DatiAdo (New-FunzionalitaVista, una per Feature). Lo stato di ogni card e quello della board se la card e fra le attive, altrimenti
# quello letto con le figlie della Feature; $Dove dice dove sta adesso nella kanban (come per le catene). La card di chiusura e la prima.
function Get-DashboardFeatureGroup($FeatureGroup, $Data, $States, $Where) {
    $areaEntry = {
        param($Id, $Title, $ReadState, [bool]$IsClosing)
        $k = "$Id"
        $state = if ($Data -and $Data.States.ContainsKey($k)) { [string]$Data.States[$k] } else { [string]$ReadState }
        [pscustomobject]@{
            Id = [int]$Id; UrlCard = (Get-DashboardCardUrl $Id); IsClosing = $IsClosing
            Title = $(if ($Data -and $Data.Titles.ContainsKey($k)) { $Data.Titles[$k] } elseif ($Title) { $Title } else { $null })
            State = $state; Key = (Get-StateKey $States $state)
            Where = $(if ($Where.ContainsKey($k)) { $Where[$k] } else { $null })
        }
    }
    # D60: nell'ordine in cui arrivano (quello di priorita); una Feature senza card di chiusura ha solo le sue card
    foreach ($f in @($FeatureGroup | Where-Object { $null -ne $_ })) {
        $siblings = @(foreach ($s in @($f.Siblings | Sort-Object Id)) { & $areaEntry $s.Id $s.Title $s.State $false })
        $closing = if ($f.Closing) { & $areaEntry $f.Closing $null $f.ClosingState $true } else { $null }
        [pscustomobject]@{
            Feature = [int]$f.Feature; UrlCard = (Get-DashboardCardUrl $f.Feature); Title = [string]$f.Title; FeatureState = [string]$f.FeatureState
            Closing = $closing; Card = @(@($closing) + $siblings | Where-Object { $null -ne $_ })
            Pause = [bool]$(if ($f.PSObject.Properties['Pause']) { $f.Pause } else { $false })
        }
    }
}

# Il prossimo giro di un'attivita pianificata ($Operazione = @{ Percorso; Nome }): lo stesso calcolo per lo smistatore e per il supervisore.
function Get-NextActivityCycle($ScheduledTask) {
    $n = try { (Get-ScheduledTaskInfo -TaskPath $ScheduledTask.Path -TaskName $ScheduledTask.Name -ErrorAction Stop).NextRunTime }
    catch { $null }
    $readable = $n -and $n.Year -gt 1999
    # Iso (con il fuso) serve al contatore della pagina, che lo confronta con l'ora del browser
    [pscustomobject]@{ Next = $(if ($readable) { $n.ToString('yyyy-MM-dd HH:mm') } else { 'non leggibile' })
        Iso = $(if ($readable) { ([datetimeoffset]$n).ToString('o') } else { $null }) }
}

# Lo smistatore sta girando adesso? Lo dice l'attivita pianificata: $true o $false, $null se non si sa (attivita non trovata, cmdlet assenti).
function Get-DispatcherInCycle {
    try {
        $o = Get-ScheduledTaskLocation
        "$((Get-ScheduledTask -TaskPath $o.Path -TaskName $o.Name -ErrorAction Stop).State)" -eq 'Running'
    }
    catch { $null }
}

# La quota per l'ufficio: il riepilogo della riga quota della vista (lo stesso dato) piu il quota.json letto, da cui l'ufficio sa di quale
# finestra e la pausa per il limite (5 ore o settimana). Senza riepilogo (quota non letta) niente.
function Get-QuotaForOffice($Summary, $Read) {
    if ($null -eq $Summary) { return $null }
    $q = @{ Read = $Read }
    foreach ($p in $Summary.PSObject.Properties) { $q[$p.Name] = $p.Value }
    $q
}

function Get-CycleData {
    $f = Get-FileLog $DataFolder (Get-Date)
    $last = if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Tail 1 -Encoding UTF8 } else { $null }
    $when = if ($last -and "$last" -match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d') { $Matches[0] } else { 'nessun log di oggi' }
    $p = Get-NextActivityCycle (Get-ScheduledTaskLocation)
    [pscustomobject]@{ Last = $when; Next = $p.Next; NextIso = $p.Iso }
}

# Il supervisore (D51) e un agente a parte: gira ogni pochi minuti come attivita pianificata e tiene i suoi problemi in supervisore.json,
# che la vista legge e non scrive mai. Un file che manca o che il supervisore sta riscrivendo (Get-Stato lancia dopo i tentativi) e
# "stato non leggibile": la pagina si disegna lo stesso, col prossimo giro che viene dalla pianificazione e non dal file.
function Get-SupervisorData {
    $names = Get-ScheduledTaskNames
    $next = Get-NextActivityCycle @{ Path = (Get-ScheduledTaskLocation).Path; Name = $names.Supervisor }
    $data = [pscustomobject]@{ Read = $false; Last = $null; Next = $next.Next; NextIso = $next.Iso; Problems = @(); Diagnosis = @(); Brief = $null }
    # il nome del file viene da Supervisione, la cartella e quella della vista (-CartellaDati)
    $path = Join-Path $DataFolder (Split-Path -Leaf (Get-DefaultSupervisorPath))
    if (-not (Test-Path -LiteralPath $path)) { return $data }
    try {
        # Get-Stato da @{} per un file vuoto o sparito nel frattempo: non e uno stato, e il supervisore lo salva sempre con tutti i campi
        $supervisor = Get-State -Path $path
        if ($supervisor.Count -eq 0) { return $data }
        $latest = ConvertTo-DataUtc (Get-Field $supervisor 'lastExecution')
        $openTasks = Get-Field $supervisor 'problems'
        # con assenze > 0 il problema e aperto ma non si dice (Get-PianoAvvisi): la vista non lo conta ne lo mostra
        $problems = @(if ($openTasks) { foreach ($k in $openTasks.Keys) {
            $p = $openTasks[$k]
            if ([int](Get-Field $p 'absences') -gt 0) { continue }
            [pscustomobject]@{ Key = [string]$k; Text = [string](Get-Field $p 'text'); Urgent = [bool](Get-Field $p 'urgent'); FirstSeen = (ConvertTo-DataUtc (Get-Field $p 'firstSeen')) }
        } })
        $diagnosis = @(foreach ($d in @(Get-Field $supervisor 'diagnosisSessions' | Where-Object { $null -ne $_ })) {
            $key = [string](Get-Field $d 'key')
            $opened = $problems | Where-Object { $_.Key -eq $key } | Select-Object -First 1
            [pscustomobject]@{ Key = $key; Text = $(if ($opened -and $opened.Text) { $opened.Text } else { $key }) }
        })
    }
    catch { return $data }
    $data.Read = $true
    $data.Last = if ($latest) { $latest.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') } else { 'nessuna esecuzione' }
    # gli urgenti in cima, poi dal piu vecchio
    $data.Problems = @($problems | Sort-Object @{ Expression = { -not $_.Urgent } }, FirstSeen, Key)
    $data.Diagnosis = $diagnosis
    $data
}

# D53: la suite. Lo stato dell'aggiornamento e di aggiornamento.json, che scrive il supervisore: la vista lo legge e basta. L'interruttore
# dell'aggiornamento automatico e in impostazioni.json, che la vista scrive solo dal suo comando POST /automatico (cosi il pulsante mostra
# subito il valore nuovo, senza aspettare il giro del supervisore). Un file che non si legge non ferma la pagina.
function Get-SuiteData {
    $automatic = $true
    try { $automatic = [bool](Get-Settings $DataFolder).Automatic } catch { }
    ConvertTo-SuiteModel (Read-UpdateState $DataFolder) $automatic
}

# $Lezioni sono le lezioni in prova gia lette (Get-LezioniInProvaVista, $null se non ancora) e $ErroreLezioni cosa e andato storto leggendole.
# $Conosciute sono le origini delle lezioni (Get-LezioniInProvaVista), $LetturaLezioni quando sono state lette, $null se non ancora, e $Stabili le lezioni gia confermate.
# Il registro invece e un file, e serve solo alla pagina HTML ($ConApprendimento): il riassunto si ricalcola solo se il file e cambiato,
# se sono arrivate lezioni nuove o se e cambiato il giorno (la finestra si sposta), non a ogni disegno.
function Get-DashboardModel($State, $Data, $AdoError, $States, $Build = $null, [string]$BuildError = '', $Lessons = $null, [string]$LessonsError = '', [bool]$WithLearning = $false, $Known = $null, $LessonsReading = $null, $Stable = $null) {
    $inProgress = @(Get-DashboardSessions $State $Data)
    # la chiave dello stato sulla board colora l'etichetta "Stato:" della scheda
    foreach ($s in $inProgress) { $s | Add-Member -NotePropertyName Key -NotePropertyValue (Get-StateKey $States ([string]$s.AdoState)) -Force }
    $withSession = @($inProgress | ForEach-Object { $_.Id })
    $queue = @(); $chains = @(); $featureGroup = @(); $roleQueue = @(); $stop = @(); $notStop = @(); $pipeline = @()
    $columnsRoles = Get-FlowRoles
    # dove sta ogni card nella kanban, per le catene
    $where = @{}
    foreach ($s in $inProgress) { $where["$($s.Id)"] = "$($s.Role) al lavoro" }
    # una sessione con un ruolo che non e una colonna non sparisce: sta in Pipeline, col ruolo scritto
    foreach ($s in @($inProgress | Where-Object { $_.Role -notin $columnsRoles })) {
        $pipeline += [pscustomobject]@{ Id = $s.Id; UrlCard = $s.UrlCard; Title = $s.Title; State = $s.AdoState; Key = (Get-StateKey $States ([string]$s.AdoState)); Text = "sessione di $($s.Role)"; Pr = $s.Pr }
        $where["$($s.Id)"] = 'pipeline'
    }
    if (-not $AdoError) {
        # una card che nel frattempo ha aperto una sessione e gia fra quelle in corso
        $lines = @($Data.Queue | Where-Object { $_.Id -notin $withSession })
        $queue = @(foreach ($r in $lines) {
            [pscustomobject]@{
                Id = $r.Id; UrlCard = (Get-DashboardCardUrl $r.Id); Title = $r.Title; State = $r.State; Key = (Get-StateKey $States ([string]$r.State)); Type = (Get-QueueType $r); Role = $r.Role; Text = (Get-QueueText $r)
                Progress = $r.Progress; Pr = $r.Pr; Predecessors = @(@($r.Predecessors) | ForEach-Object { [int]$_.Id })
            }
        })

        # La kanban: ogni card finisce in un posto solo. Prima l'operatore, poi la coda del ruolo, poi la pipeline.
        $closingsInDraft = @{}
        foreach ($r in $lines) {
            $activity = $r.Activity
            $holds = @(Get-PredecessorHolds $States $r)
            # una predecessora ferma su una persona (Draft, New senza tag, rimossa) e una cosa da sbloccare, come un on-hold
            if (-not $activity -and @($holds | Where-Object { $_.ManualAction }).Count -gt 0) {
                $activity = [pscustomobject]@{ Activity = 'sblocca'; Text = 'aspetta le card precedenti, ferme su una persona'; Stops = $true }
            }
            # D52: la card di chiusura in Draft non e fra le card attive (nessuno la legge): lo dice una sorella In feature branch, con il motivo
            # chiusuraInBozza di Decisioni. La voce per l'operatore e una sola per card di chiusura, qualunque sia il numero di sorelle che lo dicono.
            $mc = $r.Reason
            if ($mc -and (Get-Field $mc 'Type') -eq 'chiusuraInBozza' -and -not $closingsInDraft.ContainsKey("$(Get-Field $mc 'Closing')")) {
                $closingId = [int](Get-Field $mc 'Closing')
                $fc = Get-Field $r 'FeatureGroup'
                $closingState = [string](Get-Field $fc 'ClosingState')
                $closingsInDraft["$closingId"] = $true
                $stop += [pscustomobject]@{ Id = $closingId; UrlCard = (Get-DashboardCardUrl $closingId); Title = [string](Get-Field $fc 'ClosingTitle'); Activity = 'sblocca'; Verb = $script:ActivityVerbs['sblocca']
                    Phase = (Get-FlowPhase $States ([pscustomobject]@{ State = $closingState })); State = $closingState; Key = (Get-StateKey $States $closingState)
                    Text = (Format-QueueReason $mc); Pr = $null; Wait = @(); ManualAction = [string](Get-Field $mc 'ManualAction') }
                $where["$closingId"] = "tocca a te: $($script:ActivityVerbs['sblocca'])"
            }
            if ($activity) {
                $verb = $script:ActivityVerbs["$($activity.Activity)"]
                $text = if ($activity.Activity -eq 'rispondi' -and $r.Question) { $r.Question } else { $activity.Text }
                $areaEntry = [pscustomobject]@{ Id = $r.Id; UrlCard = (Get-DashboardCardUrl $r.Id); Title = $r.Title; Activity = $activity.Activity; Verb = $verb; Phase = (Get-FlowPhase $States $r); State = $r.State; Key = (Get-StateKey $States ([string]$r.State)); Text = $text; Pr = $r.Pr; Wait = $holds; ManualAction = $null; OnHold = (@($Data.OnHold) -contains [int]$r.Id); WhatToDo = @(Get-Field $r 'WhatToDo') }
                if ($activity.Stops) { $stop += $areaEntry } else { $notStop += $areaEntry }
                $where["$($r.Id)"] = "tocca a te: $verb"
            }
            elseif ($r.Role -and -not $r.Error -and $r.Role -in $columnsRoles) {
                $text = if ($r.Reason) { Format-QueueReason $r.Reason } else { 'parte al prossimo giro' }
                $roleQueue += [pscustomobject]@{ Id = $r.Id; UrlCard = (Get-DashboardCardUrl $r.Id); Title = $r.Title; State = $r.State; Key = (Get-StateKey $States ([string]$r.State)); Role = $r.Role; Text = $text; Progress = $r.Progress; Pr = $r.Pr; Wait = $holds }
                $where["$($r.Id)"] = "in coda per $($r.Role)"
            }
            else {
                # nessun agente la prende e non tocca a te: aspetta una pipeline, un blocco senza ruolo o un ruolo fuori elenco
                $text = if ($r.Error) { "non letta: $($r.Error)" }
                    elseif ($r.Role) { "$($r.Role): $(if ($r.Reason) { Format-QueueReason $r.Reason } else { 'parte al prossimo giro' })" }
                    elseif ($r.Reason) { Format-QueueReason $r.Reason }
                    else { $null }
                $pipeline += [pscustomobject]@{ Id = $r.Id; UrlCard = (Get-DashboardCardUrl $r.Id); Title = $r.Title; State = $r.State; Key = (Get-StateKey $States ([string]$r.State)); Text = $text; Pr = $r.Pr; Wait = $holds }
                $where["$($r.Id)"] = 'pipeline'
            }
        }
        $chains = @(Get-DashboardChains $Data.Links $Data $States $withSession $where $State)
        $featureGroup = @(Get-DashboardFeatureGroup @(Get-Field $Data 'FeatureGroup') $Data $States $where)
    }
    $agents = @(foreach ($role in $columnsRoles) {
        [pscustomobject]@{
            Role = $role
            Sessions = @($inProgress | Where-Object { $_.Role -eq $role })
            Queue = @($roleQueue | Where-Object { $_.Role -eq $role })
            Brief = $null   # il nome della pagina del brief: lo mette il ciclo se l'ha scritta
        }
    })
    $learning = $null
    if ($WithLearning) {
        $digest = $null; $logError = ''
        $key = '{0}|{1:yyyy-MM-dd}|{2}' -f (Get-LearningLogFingerprint -DataFolder $DataFolder), (Get-Date).ToUniversalTime(), $(if ($LessonsReading) { ([datetime]$LessonsReading).Ticks } else { '' })
        $compute = { param($folder, $known) Get-LearningDigest -Lines @(Get-LearningLines -DataFolder $folder) -KnownLessons $known }
        try { $digest = Get-DigestFromCache $script:DigestCache $key $compute @($DataFolder, $Known) }
        catch { $logError = $_.Exception.Message; $digest = Get-LearningDigest -Lines @() }
        $learning = [pscustomobject]@{ Weeks = $digest.Weeks; Window = $digest.Window; Lines = $digest.Lines; Avoided = $digest.Avoided; LogError = $logError; Lessons = $Lessons; Stable = $Stable; LessonsError = $LessonsError; LessonsReading = $LessonsReading }
    }
    $cycle = Get-CycleData
    [pscustomobject]@{
        Generated = Get-Date; AdoError = $AdoError; InProgress = $inProgress; Queue = $queue; Chains = $chains; FeatureGroup = $featureGroup
        Priority = @(if ($Data -and $Data.PSObject.Properties['Priority']) { $Data.Priority })
        Agents = $agents; Operator = [pscustomobject]@{ Stop = $stop; NotStop = $notStop }; Pipeline = $pipeline
        Supervisor = (Get-SupervisorData); Suite = (Get-SuiteData)
        # D60: la pausa di tutto il sistema (impostazioni.json); se il file non si legge la pagina non la dice
        SystemInPause = $(try { [bool](Get-Settings $DataFolder).Pause } catch { $false })
        LastCycle = $cycle.Last; NextCycle = $cycle.Next; NextCycleIso = $cycle.NextIso
        BuildAdo = $Build; BuildError = $BuildError; UrlPullRequest = ((Get-AdoOrganizationUrl) + '/_pulls'); Learning = $learning
    }
}

# ---- il testo nel terminale --------------------------------------------------------------------------------------

function Get-InProgressLines($Model) {
    foreach ($s in @($Model.InProgress)) {
        $title = if ($s.Title) { " $($s.Title)" } else { '' }
        $repo = if ($s.Repo) { " [$($s.Repo)]" } else { '' }
        "#$($s.Id)$title$repo"
        $parts = [System.Collections.Generic.List[string]]::new()
        $parts.Add($s.Role)
        if ($s.Task) {
            $tt = if ($s.TaskTitle) { " `"$($s.TaskTitle)`"" } else { '' }
            $parts.Add("task $($s.Task)$tt")
        }
        if ($null -ne $s.Minutes) { $parts.Add("$($s.Minutes) min") }
        $parts.Add($(if ($s.Alive) { 'processo vivo' } else { 'processo non attivo' }))
        if ($s.TokenText) { $parts.Add($s.TokenText) }
        '    ' + ($parts -join ', ')
        foreach ($a in $s.Actions) { "    - $a" }
    }
}

function Get-DashboardText($Model) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $inProgress = @(Get-InProgressLines $Model)
    $lines.Add("== In corso ($(@($Model.InProgress).Count)) ==")
    if ($inProgress.Count -eq 0) { $lines.Add('(nessuna sessione aperta)') } else { $lines.AddRange([string[]]$inProgress) }
    $lines.Add('')

    if ($Model.AdoError) {
        $lines.Add("ATTENZIONE: Azure DevOps non risponde ($($Model.AdoError)): le card in coda e da fare non si vedono, resta la parte locale.")
        $lines.Add('')
    }
    else {
        $lines.Add("== In coda / ferme ($(@($Model.Queue).Count)) ==")
        if (@($Model.Queue).Count -eq 0) { $lines.Add('(nessuna)') }
        foreach ($r in @($Model.Queue)) {
            $role = if ($r.Role) { " $([char]0x2192) $($r.Role)" } else { '' }
            $lines.Add("#$($r.Id) $($r.Title) ($($r.State))${role}: $($r.Text)")
        }
        $lines.Add('')

        $do = @(@($Model.Operator.Stop) + @($Model.Operator.NotStop))
        $lines.Add("== Da fare tu ($($do.Count)) ==")
        if ($do.Count -eq 0) { $lines.Add('(niente)') }
        foreach ($f in $do) { $lines.Add("#$($f.Id) $($f.Title): $($f.Verb) - $($f.Text)") }
        $lines.Add('')
    }
    $lines.Add("Ultimo giro dello smistatore: $($Model.LastCycle) | prossimo giro: $($Model.NextCycle)")
    $supervisor = $Model.Supervisor
    if ($supervisor.Read) {
        $urgent = @($supervisor.Problems | Where-Object { $_.Urgent }).Count
        $lines.Add("Ultimo giro del supervisore: $($supervisor.Last) | prossimo giro: $($supervisor.Next) | problemi aperti: $(@($supervisor.Problems).Count) ($urgent urgenti) | diagnosi in corso: $(@($supervisor.Diagnosis).Count)")
    }
    else { $lines.Add("Ultimo giro del supervisore: stato non leggibile | prossimo giro: $($supervisor.Next)") }
    if ($Model.PSObject.Properties['Suite'] -and $Model.Suite.Read) {
        $s = $Model.Suite
        $lines.Add("Suite: installata $($s.Installed) | disponibile $(if ($s.Available) { $s.Available } else { 'nessuna' }) | ultimo controllo $($s.LastCheck) | automatico $(if ($s.Automatic) { 'acceso' } else { 'spento' }) | $($s.State)")
    }
    $lines
}

# ---- la pagina HTML ----------------------------------------------------------------------------------------------

# Scrive in un file temporaneo accanto alla destinazione e lo rinomina: il browser legge la pagina vecchia o la nuova.
function Save-HtmlPage([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($tmp, $Path, $true)
    }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
}

# Le pagine dello stream: una per sessione in corso, piu un ultimo disegno "sessione finita" per quelle uscite dal modello dopo
# il disegno precedente ($Precedenti ricorda l'ultima scheda vista di ciascuna). Il nome del file viene dall'id della sessione:
# se non e un nome sicuro la pagina non si scrive.
function Write-SessionsPages($Model, [string]$Folder, [int]$Seconds, [hashtable]$Previous) {
    $time = @{}
    foreach ($s in @($Model.InProgress)) { if ("$($s.SessionId)" -match '^[\w.-]+$') { $time[[string]$s.SessionId] = $s } }
    foreach ($id in @($Previous.Keys | Where-Object { -not $time.ContainsKey($_) })) {
        $ev = Get-SessionEvents -Id $id -DataFolder $DataFolder
        Save-HtmlPage (Join-Path $Folder "sessione-$id.html") (New-SessionPage $Previous[$id] $ev.Events $ev.Skipped $true $Seconds)
        $Previous.Remove($id)
    }
    foreach ($id in $time.Keys) {
        $ev = Get-SessionEvents -Id $id -DataFolder $DataFolder
        Save-HtmlPage (Join-Path $Folder "sessione-$id.html") (New-SessionPage $time[$id] $ev.Events $ev.Skipped $false $Seconds)
        $Previous[$id] = $time[$id]
    }
    # Le pagine delle sessioni finite restano a lungo ma non per sempre: sono file della vista, non dati dello smistatore.
    $limit = (Get-Date).AddDays(-7)
    foreach ($f in @(Get-ChildItem -LiteralPath $Folder -File -Filter 'sessione-*.html' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $limit })) {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
    }
}

# Le pagine dei brief: una per ruolo, dal file indicato da `brief` in ruoli.json (nella radice da cui gira la vista). Ritorna
# i ruoli con la pagina pronta (ruolo -> nome del file). Un brief che non c'e o non si converte non ha pagina ne link: nessun
# errore, la vista va avanti. La pagina si riscrive solo se manca o se il file e piu recente.
function Write-BriefPages($Cfg, [string]$Root, [string]$Folder) {
    $ready = @{}
    foreach ($r in $Cfg.Roles.PSObject.Properties) {
        $role = [string]$r.Name
        if ($role -notmatch '^[\w.-]+$') { continue }
        try {
            $source = Join-Path $Root ([string]$r.Value.brief)
            $name = "brief-$role.html"
            $page = Join-Path $Folder $name
            $file = Get-Item -LiteralPath $source -ErrorAction Stop
            if ($file -isnot [IO.FileInfo]) { continue }
            if (-not (Test-Path -LiteralPath $page) -or $file.LastWriteTimeUtc -gt (Get-Item -LiteralPath $page).LastWriteTimeUtc) {
                $md = ConvertFrom-Markdown -LiteralPath $file.FullName -ErrorAction Stop
                Save-HtmlPage $page (New-BriefPage (Get-RoleTitle $role) ([string]$r.Value.brief) $md.Html)
            }
            $ready[$role] = $name
        }
        catch { }
    }
    $ready
}

# ---- il ciclo ----------------------------------------------------------------------------------------------------

$cfg = Get-Config -Root $Root -DataFolder $DataFolder
$HtmlPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($HtmlPath)
$data = $null; $adoError = $null; $adoReading = $null; $build = $null; $buildError = ''; $buildReading = $null; $buildAttempt = $null; $lessons = $null; $known = $null; $stable = $null; $lessonsError = ''; $lessonsReading = $null; $lessonsAttempt = $null; $firstDrawing = $true; $script:DigestCache = @{}; $previousPages = @{}
$holdCode = $null
$state = $null; $stateError = $null
# Il server locale solo con -Html -Segui: il token nasce qui, a ogni avvio del processo (anche dopo un riavvio per codice cambiato).
# Se la porta e occupata o la pagina non si chiama vista.html la vista va avanti da file, senza pulsante.
$server = $null; $dashboardToken = ''
if ($Html -and $Follow) {
    if ((Split-Path -Leaf $HtmlPath) -ne 'vista.html') {
        Write-Host "ATTENZIONE: il server serve vista.html e la pagina si chiama $(Split-Path -Leaf $HtmlPath): niente server, pagina da file."
    }
    else {
        try {
            $dashboardToken = New-DashboardToken
            $tagOnHold = [string]$cfg.States.tagOnHold
            $pauseTag = [string]$cfg.States.tagPaused
            $server = Start-DashboardServer $Port (Split-Path -Parent $HtmlPath) $dashboardToken { Start-ScheduledCycle } -RemoveHold { param($Id) [void](Set-AdoCard -Id $Id -RemoveTag @($tagOnHold)) }.GetNewClosure() -SetThreshold {
                # POST /soglia: la regola e in Decisioni (Get-OverrideSogliaQuota), qui solo i file
                param($Parameters)
                $r = Get-QuotaThresholdOverride $Parameters (Get-Quota -Path $script:QuotaPath) (Get-QuotaThreshold -Path $script:ThresholdPath) (Get-Now)
                if ($r.Outcome -eq 'ok') {
                    if ($null -eq $r.Override) { Remove-QuotaThreshold -Path $script:ThresholdPath } else { Save-QuotaThreshold -Override $r.Override -Path $script:ThresholdPath }
                }
                $r
            } -UpdateSuite {
                # POST /aggiorna-suite (D53): la vista non aggiorna, scrive la richiesta e fa partire il supervisore, che e chi aggiorna
                Write-UpdateRequest -DataFolder $script:DataFolder
                $s = Start-ScheduledSupervisor
                if ($s.Outcome -eq 'errore') { @{ Outcome = 'errore'; Message = "richiesta scritta, ma il supervisore non parte: $($s.Message)" } }
                elseif ($s.Outcome -eq 'inEsecuzione') { @{ Outcome = 'ok'; Message = 'richiesta inviata: il supervisore sta girando, la legge al giro dopo' } }
                else { @{ Outcome = 'ok'; Message = 'richiesta inviata: il supervisore parte adesso' } }
            } -SetOrder {
                # POST /ordine (D60): la regola dell'ordine e in Decisioni (Get-RankRiordino), qui le scritture. Si rilegge la lista: la pagina
                # puo essere vecchia, e l'ordine si calcola su quello di adesso.
                param($Id, $Dopo)
                $written = @(Get-ReorderRank @(Get-OpenAdoFeatures) $Id $Dopo)
                foreach ($w in $written) { Set-AdoRank -Id $w.Id -Rank $w.Rank }
                @{ Outcome = 'ok'; Message = $(if ($Dopo -eq 0) { "Feature $Id in cima" } else { "Feature $Id spostata dopo la $Dopo" }) }
            } -SetPause {
                # POST /pausa (D60): il tag di pausa sulla Feature; lo smistatore lo legge al giro dopo
                param($Id, $Activate)
                if ($Activate) { [void](Set-AdoCard -Id $Id -AddTag @($pauseTag)); @{ Outcome = 'ok'; Message = "Feature $Id in pausa" } }
                else { [void](Set-AdoCard -Id $Id -RemoveTag @($pauseTag)); @{ Outcome = 'ok'; Message = "Feature $Id ripresa" } }
            }.GetNewClosure() -SetSystemPause {
                # POST /pausa-sistema (D60): impostazioni.json, fuori dal repo; lo smistatore la legge a ogni giro
                param($Active)
                Set-Setting -Name 'systemPause' -Value ([bool]$Active) -DataFolder $script:DataFolder
                @{ Outcome = 'ok'; Message = $(if ($Active) { 'sistema in pausa: nessuna card avanza, le sessioni in corso finiscono' } else { 'sistema ripartito' }) }
            } -SetAutomatic {
                # POST /automatico?attivo=0|1 (D53): impostazioni.json, fuori dal repo
                param($Active)
                Set-Setting -Name 'automaticUpdate' -Value ([bool]$Active) -DataFolder $script:DataFolder
                @{ Outcome = 'ok'; Message = $(if ($Active) { 'aggiornamento automatico acceso' } else { 'aggiornamento automatico spento' }) }
            }
        }
        catch {
            $dashboardToken = ''
            Write-Host "ATTENZIONE: il server sulla porta $Port non parte ($($_.Exception.Message)): niente pulsante, pagina da file."
        }
    }
}
try {
do {
    if ($Follow) {
        $outcome = Get-RestartOutcome $startupCodeDate (Get-CodeDate $Root) $holdCode
        $holdCode = $outcome.Change
        if ($outcome.Restart) {
            Write-Host 'Codice cambiato: la vista si riavvia'
            # la porta si libera prima di uscire: il figlio nuovo la riprende
            Stop-DashboardServer $server
            # non si rilancia da solo (annida processi): esce col codice che il supervisore rilancia
            exit (Get-RestartCode)
        }
    }
    # stato.json si legge a ogni disegno; se lo smistatore lo sta riscrivendo e resta bloccato anche dopo i tentativi di Get-Stato,
    # la vista tiene quello letto al giro prima e non si ferma (lo dice una volta in console, non a ogni giro)
    try { $state = Get-State -Path $script:StatePath; $stateError = $null }
    catch {
        if ($_.Exception.Message -ne $stateError) { Write-Host "ATTENZIONE: $($_.Exception.Message): resta lo stato letto prima" }
        $stateError = $_.Exception.Message
        if ($null -eq $state) { $state = @{} }
    }
    if ($null -eq $adoReading -or ((Get-Now) - $adoReading).TotalSeconds -ge $AdoSeconds) {
        try { $data = Get-AdoData $cfg $state; $adoError = $null }
        catch { $data = $null; $adoError = $_.Exception.Message }
        $adoReading = Get-Now
        # la lista bianca di POST /togli-attesa e l'ultima lettura: se ADO non risponde e vuota
        if ($server) { $server.Signals.OnHold = @(if ($data) { $data.OnHold }) }
        if ($server) { $server.Signals.Feature = @(if ($data) { $data.Priority | ForEach-Object { [int]$_.Id } }) }
    }
    # le pipeline di tutti i progetti hanno la loro lettura, con lo stesso ritmo ma il proprio pulsante: se fallisce restano gli agenti,
    # e viceversa; l'ultima buona resta
    if ($null -eq $buildAttempt -or ((Get-Now) - $buildAttempt).TotalSeconds -ge $AdoSeconds) {
        try { $build = Get-AdoBuildPipeline; $buildError = ''; $buildReading = Get-Date }
        catch { $buildError = $_.Exception.Message }
        $buildAttempt = Get-Now
    }
    # le lezioni in prova (git e Azure DevOps, una lettura per ruolo e per repo) hanno il loro timer e si leggono solo per la pagina HTML;
    # con -Segui il primo disegno non le aspetta; se falliscono restano le ultime buone (o nessuna) e la sezione dice l'errore
    $elapsed = if ($null -eq $lessonsAttempt) { $null } else { ((Get-Now) - $lessonsAttempt).TotalSeconds }
    if (Test-ReadLessonsNow $Html.IsPresent $Follow.IsPresent $firstDrawing $elapsed $MemorySeconds) {
        try {
            $l = Get-DashboardLessonsInTrial $cfg $Root
            $lessons = $l.Lessons; $stable = $l.Stable; $known = $l.Known; $lessonsError = (@($l.Notices) -join '; '); $lessonsReading = Get-Date
        }
        catch { $lessonsError = $_.Exception.Message }
        $lessonsAttempt = Get-Now
    }
    $model = Get-DashboardModel $state $data $adoError $cfg.States $build $buildError $lessons $lessonsError $Html $known $lessonsReading $stable
    $model | Add-Member BuildReading $buildReading; $model | Add-Member AdoSeconds $AdoSeconds
    # la quota (D51) si rilegge a ogni disegno: uso, soglia effettiva, bypass e blocco. Se non si legge la riga non c'e e la pagina va avanti.
    $dashboardQuota = $null
    $readQuota = $null
    try { $readQuota = Get-Quota -Path $script:QuotaPath; $dashboardQuota = [pscustomobject](Get-QuotaSummary @{ Quota = $readQuota; Now = (Get-Now).ToString('o'); Limits = $cfg.Limits; OverrideQuota = (Get-QuotaThreshold -Path $script:ThresholdPath) }) }
    catch { Write-Host "ATTENZIONE: la quota non si legge: $($_.Exception.Message)" }
    $model | Add-Member Quota $dashboardQuota
    if ($Html) {
        $brief = Write-BriefPages $cfg $Root (Split-Path -Parent $HtmlPath)
        foreach ($a in $model.Agents) { if ($brief.ContainsKey($a.Role)) { $a.Brief = $brief[$a.Role] } }
        if ($brief.ContainsKey('supervisore')) { $model.Supervisor.Brief = $brief['supervisore'] }
        Save-HtmlPage $HtmlPath (New-DashboardPage $model $Seconds $dashboardToken)
        # l'ufficio legge gli stessi dati della vista: sessioni, coda, voci per Titolare, stato locale, quota e se lo smistatore gira.
        # ufficio.json e il dato, che la pagina rilegge da sola; ufficio.html porta lo stesso dato incorporato (per il primo disegno)
        $officeRoles = @($cfg.Roles.PSObject.Properties.Name | Where-Object { $_ -ne 'supervisore' })
        $officeModel = Get-OfficeModel -Roles $officeRoles -Flow (Get-FlowRoles) -InProgress $model.InProgress -Queue $model.Queue -Agents $model.Agents `
            -Operator $model.Operator -State $state -Now (Get-Now) -Quota (Get-QuotaForOffice $model.Quota $readQuota) -AdoError ([string]$model.AdoError) -Seconds $Seconds `
            -Dispatcher @{ InCycle = (Get-DispatcherInCycle); Last = $model.LastCycle; Next = $model.NextCycle }
        $pagesFolder = Split-Path -Parent $HtmlPath
        Save-HtmlPage (Join-Path $pagesFolder 'ufficio.json') (ConvertTo-OfficeJson $officeModel)
        Save-HtmlPage (Join-Path $pagesFolder 'ufficio.html') (New-OfficePage $officeModel)
        Write-SessionsPages $model (Split-Path -Parent $HtmlPath) $Seconds $previousPages
        if ($firstDrawing) {
            Write-Host "Pagina scritta in $HtmlPath$(if ($Follow) { ", si aggiorna ogni $Seconds secondi" })"
            $address = if ($server) { "http://localhost:$Port/vista.html" } else { $HtmlPath }
            if ($server) { Write-Host "Pagina servita su $address" }
            if ($Open) { Start-Process -FilePath $address }
        }
    }
    else {
        if ($Follow) { Clear-Host }
        foreach ($line in (Get-DashboardText $model)) { Write-Host $line }
    }
    $firstDrawing = $false
    # le lezioni non lette al primo disegno si leggono subito, senza aspettare il prossimo giro
    if ($Follow -and $Html -and $null -eq $lessonsAttempt) { continue }
    # fra un disegno e l'altro il server serve le richieste in attesa (a scatti di 200 ms), poi si ridisegna in orario
    if ($Follow) { if ($server) { Invoke-DashboardRequests $server $Seconds } else { Start-Sleep -Seconds $Seconds } }
    # "Aggiorna agenti e card" dalla pagina: Azure DevOps e le lezioni in prova si rileggono al disegno subito dopo, senza aspettare -SecondiAdo e -SecondiMemoria
    if ($server -and $server.Signals.Update) { $server.Signals.Update = $false; $adoReading = $null; $lessonsAttempt = $null }
    # "Aggiorna pipeline": solo le pipeline
    if ($server -and $server.Signals.UpdatePipeline) { $server.Signals.UpdatePipeline = $false; $buildAttempt = $null }
} while ($Follow)
}
finally { Stop-DashboardServer $server }
