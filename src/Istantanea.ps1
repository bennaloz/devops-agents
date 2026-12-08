# L'istantanea di una card e il contesto del giro, per chi deve chiedere a Decisioni.psm1 cosa fare di una card: lo
# smistatore (src/Smistatore.ps1) e la vista (src/Vista.ps1). Non e un modulo: si carica con il punto (`. Istantanea.ps1`)
# perche le funzioni di Azure DevOps che chiama vanno trovate nello scope di chi la carica (cosi i test le sostituiscono).
# Solo letture: niente scrive in Azure DevOps ne nello stato.

function Get-Now { (Get-Date).ToUniversalTime() }

# Le card dell'utente dello smistatore: solo quelle fa avanzare, e i gesti che valgono sono i suoi (spec, sezione 19).
function Test-CardIsMine($Card, [string]$UserId) {
    $null -ne $Card -and $null -ne (Get-Field $Card 'AssignedTo') -and [string]$Card.AssignedTo.Id -eq $UserId
}

function Add-ToTable($Table, [string]$Key, $Id) {
    if (-not $Table.Contains($Key)) { $Table[$Key] = [System.Collections.Generic.List[int]]::new() }
    if ($Table[$Key] -notcontains [int]$Id) { $Table[$Key].Add([int]$Id) }
}

# Una card che entra (o e entrata) in uno stato di Test, nelle tabelle dei limiti: per componente (cardInTestPerComponente) e, se il
# componente ha l'ambiente di collaudo (D59), nell'elenco degli ambienti (ambientiCollaudo). Una sola funzione per il giro, che le conta
# all'inizio, e per lo smistatore, che le aggiorna quando sposta una card.
function Add-CardToTestContext($Ctx, $AreaEntry, $Id) {
    Add-ToTable $Ctx.InTestByComponent ([string]$AreaEntry.component) $Id
    if (Test-AcceptanceEnvironment $AreaEntry) {
        if ($Ctx.AcceptanceEnvironments -notcontains [int]$Id) { $Ctx.AcceptanceEnvironments.Add([int]$Id) }
    }
}

# Le tabelle dei limiti per repo e per componente, e la quota (quota.json), su tutte le card attive (anche degli altri: le risorse sono comuni).
function New-CycleContext($Cfg, $ActiveSessions, [string]$UserId, [string]$QuotaPath = (Join-Path (Get-DataFolder) 'quota.json'), [string]$ThresholdPath = (Get-DefaultQuotaThresholdPath), $Feature = @()) {
    $ctx = @{
        States = $Cfg.States; Limits = $Cfg.Limits; ActiveSessions = 0; WithSession = @(); Titolare = $UserId; Now = (Get-Now).ToString('o')
        InDevelopmentByRepo = @{}; InTestByComponent = @{}; AcceptanceEnvironments = [System.Collections.Generic.List[int]]::new()
        # D51: l'ultima lettura della quota e la pausa per il limite, uguali per tutte le card (la quota e una sola)
        Quota = (Get-Quota -Path $QuotaPath)
        # l'override della soglia dalla vista, valido fino al reset: Get-BloccoQuota lo applica (e lo ignora se scaduto)
        OverrideQuota = (Get-QuotaThreshold -Path $ThresholdPath)
        # D52: i padri delle card, letti una volta per giro per padre (id padre -> @{ Feature; Figli; Ramo; ErroreRamo } | @{ NonFeature } | @{ Errore })
        FeatureGroup = @{}
        # D60: le Feature aperte (id -> @{ Rank; Pausa; Titolo }), per la pausa e per l'ordine delle card
        Feature = (Get-FeatureMap $Feature $Cfg.States)
    }
    foreach ($c in @($ActiveSessions)) {
        $v = Find-MapEntry -Map $Cfg.Map -Area $c.Area
        if (-not $v) { continue }
        $k = Get-StateKey $Cfg.States $c.State
        # D60: una card in pausa non tiene il posto in sviluppo del repo (in Test si: l'ambiente resta occupato dal suo deploy)
        if ($k -eq 'inDevelopment' -and -not (Test-CardPaused $c $ctx)) { Add-ToTable $ctx.InDevelopmentByRepo (Get-DevelopmentSlotKey $v $Cfg.Limits) $c.Id }
        if ($k -in (Get-StatesInTest)) { Add-CardToTestContext $ctx $v $c.Id }
    }
    $ctx
}

# Le sessioni aperte oggi, dallo stato: il numero e le card che le tengono. Da rifare prima di ogni card, perche
# un lancio le cambia.
function Update-ContextSessions($Ctx, $State) {
    $ids = @(Get-CardIdWithSession $State)
    $Ctx.WithSession = @($ids)
    $Ctx.ActiveSessions = @($ids).Count
}

# I predecessori della card, ognuno con prId e cartella che lo stato locale conosce di lui. Lo stato si legge senza crearvi
# voci: una card che lo smistatore non ha mai toccato non ha prId ne cartella.
function Get-CardPredecessors($CardAdo, $State) {
    @(Get-AdoCardPredecessors -CardId $CardAdo.Id | ForEach-Object {
        $local = $State["$($_.Id)"]
        [pscustomobject]@{
            Id = $_.Id; State = $_.State; Tag = @(Get-Field $_ 'Tag')
            prId = if ($local) { $local['prId'] } else { $null }
            folder = if ($local) { $local['folder'] } else { $null }
            # D57: cosa serve a una persona se il predecessore e in on-hold (Get-GestoPredecessore)
            HoldDirections = if ($local) { $local['holdDirections'] } else { $null }
            # D52: il padre del predecessore (se e la stessa Feature della card che aspetta lo dice chi decide)
            ParentId = Get-Field $_ 'ParentId'
        }
    })
}

# Il deploy in Test della card (D43), solo in Deploying to test, per un componente con il deploy in Test e prima di accodare
# il deploy (Test-DeployDaLeggere: mentre la run vale non si legge niente). Scelta: i parametri dell'ultimo commento di deploy
# del responsabile, da tutti i commenti (anche quelli gia letti). AmmessiLetti e Ammessi: i parametri deploy* dello YAML della
# pipeline sul ramo della card, letti solo se c'e una scelta da verificare e un ramo; un elenco letto puo essere vuoto.
# ErroreAmmessi: se lo YAML o la definizione non si leggono la card non salta il giro, Decisioni ne fa un'attesa.
function Get-DeployCard($CardAdo, $AreaEntry, $Sc, [string]$Key, $All, $History, $Run) {
    if ($Key -ne 'deployingToTest' -or -not (Get-Field $AreaEntry 'pipelineDeploy') -or (Test-AcceptanceEnvironment $AreaEntry)) { return $null }
    if (-not (Test-DeployToRead -Card $CardAdo -History $History -CardState $Sc -Run $Run)) { return $null }
    $deploy = @{ Choice = @(Get-DeployChoice $All); ReadAllowed = $false; Allowed = @(); AllowedError = $null }
    if ($deploy.Choice.Count -gt 0 -and $Sc['branch']) {
        try {
            $deploy.Allowed = @(Get-AdoDeployParameters -Project $AreaEntry.adoProject -PipelineId ([int]$AreaEntry.pipelineDeploy) -Branch ([string]$Sc['branch']))
            $deploy.ReadAllowed = $true
        }
        catch { $deploy.AllowedError = $_.Exception.Message }
    }
    $deploy
}

# D52: la funzionalita a cui appartiene la card. E la sola funzione che risponde alla domanda "questa card e della funzionalita?".
# Null per una card isolata: senza padre (PadreId, che la card porta dalla lettura delle card attive: nessuna chiamata), con un padre
# che non e una Feature, o con una Feature senza card di chiusura (tag tagChiusura, non Removed: e una Feature della spec, sezione 18).
# Altrimenti: la Feature, l'id della card di chiusura, le sorelle (le figlie senza la chiusura e senza le Removed), il ramo della
# funzionalita su origin (Ramo: null se non e ancora stato pubblicato), se questa card e la chiusura e lo stato della card di
# chiusura (StatoChiusura, il nome ADO: lo leggono l'attesa del collaudo e il passaggio In feature branch, senza chiamate in piu).
# Se il padre o le figlie non si leggono: @{ Errore = <messaggio> }, mai null (una card della funzionalita non e una isolata).
# Il padre e le figlie si leggono una volta per giro per padre (due chiamate), con la cache del contesto; nessuna per card.
# Una Feature Removed e come nessuna Feature: la card e isolata.
# Il ramo si cerca su origin (Get-AdoRamoCard -FeatureId: REST nel repo della Voce, niente git) solo per una vera funzionalita, una volta
# per giro per Feature, nella stessa cache (anche se non c'e); senza Voce non si cerca e Ramo resta null. Se la ricerca fallisce: @{ Errore }, perche un
# Ramo null vorrebbe dire "da creare" e non e quello che si sa.
function Get-CardFeatureGroup($Cfg, $CardAdo, $Ctx = $null, $AreaEntry = $null) {
    # L'interruttore funzionalitaAttive (config/limiti.json) vale anche qui: spento, nessuna card e della funzionalita, cosi una chiusura
    # taggata a mano in ADO non accende niente, e non si legge niente.
    if (-not [bool](Get-Field $Cfg.Limits 'activeFeatureGroups')) { return $null }
    $parentId = Get-Field $CardAdo 'ParentId'
    if (-not $parentId) { return $null }
    $cache = if ($null -ne $Ctx -and $Ctx.ContainsKey('FeatureGroup')) { $Ctx.FeatureGroup } else { @{} }
    $key = [string]$parentId
    if (-not $cache.ContainsKey($key)) {
        try {
            $parent = Get-AdoFeature -Id ([int]$parentId)
            if ($parent.Type -ne 'Feature') { $cache[$key] = @{ NonFeature = $true } }
            else {
                $children = @(Get-AdoFeatureChildren -ChildrenIds @($parent.ChildrenIds))
                # una figlia che non si legge (la lettura a lotto la omette) non e una figlia che non c'e: la card di chiusura partirebbe senza di lei
                if ($children.Count -lt @($parent.ChildrenIds).Count) { throw "delle $(@($parent.ChildrenIds).Count) figlie della Feature #$($parent.Id) se ne leggono $($children.Count)" }
                $cache[$key] = @{ Feature = $parent; Children = $children }
            }
        }
        catch {
            $cache[$key] = @{ Error = $_.Exception.Message }
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log 'WARN' "funzionalita: il padre #$parentId della card $($CardAdo.Id) non si legge ($($_.Exception.Message))" }
        }
    }
    $featureGroupEntry = $cache[$key]
    if ($featureGroupEntry.ContainsKey('NonFeature')) { return $null }
    if ($featureGroupEntry.ContainsKey('Error')) { return @{ Error = $featureGroupEntry.Error } }
    if ($featureGroupEntry.Feature.State -ieq $Cfg.States.featureRemoved) { return $null }
    $parts = Get-FeatureGroupComposition $Cfg.States $featureGroupEntry.Children
    if ($null -eq $parts) { return $null }
    if ($null -ne $AreaEntry -and -not $featureGroupEntry.ContainsKey('Branch')) {
        try { $featureGroupEntry.Branch = Get-AdoCardBranch -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -FeatureId ([int]$featureGroupEntry.Feature.Id) }
        catch {
            $featureGroupEntry.Branch = $null; $featureGroupEntry.BranchError = $_.Exception.Message
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log 'WARN' "funzionalita: il ramo della Feature #$($featureGroupEntry.Feature.Id) non si legge ($($_.Exception.Message))" }
        }
    }
    if ($featureGroupEntry.ContainsKey('BranchError')) { return @{ Error = "il ramo della funzionalita non si legge: $($featureGroupEntry.BranchError)" } }
    @{
        Feature = $featureGroupEntry.Feature
        Closing = [int]$parts.Closing.Id
        ClosingTitle = [string](Get-Field $parts.Closing 'Title')
        Siblings = $parts.Siblings
        Branch = if ($featureGroupEntry.ContainsKey('Branch')) { $featureGroupEntry.Branch } else { $null }
        IsClosing = ([int]$CardAdo.Id -eq [int]$parts.Closing.Id)
        ClosingState = [string]$parts.Closing.State
    }
}
# D52: gli errori di codice della build rossa della card di chiusura, che non ha dev a cui dare il log: servono a decidere (codice o
# infrastruttura), alla correzione che il responsabile scrive (gruppo 5) e al motivo con cui la card aspetta (Format-MotivoCoda). Due fonti: la
# validazione rossa della PR in Ready to develop e in Ready to merge, e il run del deploy fallito in Deploying to test. Solo errori di codice (Get-AdoErroriBuild -SoloCodice: test falliti, compilazione);
# altrimenti, o se il log non si legge, null: nel dubbio e infrastruttura. Altrove, e per le card isolate, non si legge niente.
# Si legge una volta per build: l'esito (anche "nessun errore di codice") sta nello stato della card, accanto al BuildId, e dal giro
# dopo non si rilegge. Una lettura fallita non si ricorda: si riprova.
function Get-ClosingBuildErrors($AreaEntry, [string]$Key, $Pr, $Run, $Sc) {
    $buildId = $null
    # D52, gruppo 5: la validazione rossa vale anche in Ready to merge (dopo un rilancio di scadute la PR puo tornare rossa), con la PR attiva
    if ($Key -in 'readyToDevelop', 'readyToMerge' -and $null -ne $Pr -and (Get-Field $Pr 'State') -eq 'active' -and (Get-Field $Pr 'Validation') -eq 'rossa' -and (Get-Field $Pr 'BuildId')) { $buildId = [int]$Pr.BuildId }
    elseif ($Key -eq 'deployingToTest' -and $null -ne $Run -and (Get-Field $Run 'State') -eq 'completed' -and (Get-Field $Run 'Outcome') -ne 'succeeded' -and $Sc['runId']) { $buildId = [int]$Sc['runId'] }
    if ($null -eq $buildId) { return $null }
    $read = Get-Field $Sc 'buildErrors'
    if ($null -ne $read -and [int](Get-Field $read 'build') -eq $buildId) { return Get-Field $read 'text' }
    try { $text = Get-AdoBuildErrors -Project $AreaEntry.adoProject -BuildId $buildId -OnlyCode }
    catch { return $null }
    $Sc['buildErrors'] = @{ build = $buildId; text = $text }
    $text
}

# I file della PR fuori dal recinto del componente (Recinto.psm1): @{ File }, o @{ Errore } se build-paths.json o i file
# della PR non si leggono, perche un controllo che salta in silenzio vale come se non ci fosse. Null se la voce della mappa
# non ha il recinto. Le glob si leggono dalla destinazione della PR: sono quelle che valgono dopo il merge.
function Get-PrOutsideScope($AreaEntry, $Pr, $Sc) {
    $keys = @(Get-Field $AreaEntry 'scope' | Where-Object { $_ })
    if ($keys.Count -eq 0) { return $null }
    try {
        $text = Get-AdoFileRepo -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -Path 'azure-pipelines/build-paths.json' -Branch (Get-CardDestination $Sc)
        if (-not $text) { return @{ Error = "azure-pipelines/build-paths.json non c'e su $(Get-CardDestination $Sc)" } }
        $glob = @(Get-ScopeGlob -BuildPaths $text -Keys $keys)
        $file = @(Get-AdoFilePr -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -PrId ([int]$Pr.Id))
        @{ File = @(Get-FilesOutsideScope -File $file -Glob $glob) }
    }
    catch { @{ Error = "$_" } }
}

# D61: per una card in Ready to deploy (test) con il suo commit di merge, l'ultimo deploy di develop in Test riuscito e se lo contiene.
# Solo lettura: il deploy lo lancia Titolare. Null se la card non aspetta un deploy (altro stato, nessuna pipeline, merge non ancora
# noto) o se Azure DevOps non risponde (la card aspetta il giro dopo).
function Get-DeployDevelop($AreaEntry, [string]$Key, $Sc) {
    if ($Key -ne 'readyToDeployTest' -or -not (Get-Field $AreaEntry 'pipelineDeploy') -or -not $Sc['commitMerge']) { return $null }
    try {
        $run = Get-AdoLastSuccessfulRun -Project $AreaEntry.adoProject -DefinitionId ([int]$AreaEntry.pipelineDeploy) -Branch 'develop'
        if (-not $run -or -not $run.Commit) { return [pscustomobject]@{ Content = $false; RunId = $null; Url = $null } }
        $inside = Test-AdoCommitContained -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -Commit ([string]$Sc['commitMerge']) -In $run.Commit
        [pscustomobject]@{ Content = [bool]$inside; RunId = $run.Id; Url = $run.Url }
    }
    catch { $null }
}

function Get-CardSnapshot($Cfg, $CardAdo, $AreaEntry, $Sc, $State, [string]$StatePath, $Ctx = $null) {
    $key = Get-StateKey $Cfg.States $CardAdo.State
    $pr = $null; $run = $null
    # D52: null per una card isolata; le funzioni di Decisioni.psm1 leggono solo questo campo (e la card di chiusura ha qui EChiusura)
    $featureGroup = Get-CardFeatureGroup $Cfg $CardAdo $Ctx $AreaEntry
    $isClosing = $null -ne $featureGroup -and -not (Get-Field $featureGroup 'Error') -and [bool](Get-Field $featureGroup 'IsClosing')
    # La card di chiusura in Ready to develop ha gia il ramo salvato e ne segue la PR: in quello stato le altre card non hanno un ramo
    if ($Sc['branch'] -and ($key -in (Get-StatesWithBranch) -or ($isClosing -and $key -eq 'readyToDevelop'))) {
        # In Ready to merge serve la PR attiva da completare. In Ready to release (e, D52, In feature branch) la PR puo essere gia
        # completata (la completa CompletaPr): serve a RimuoviWorktree vederla. La PR va verso la destinazione salvata nello stato
        # della card: il ramo della funzionalita, o develop.
        $pr = Get-AdoPr -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -Branch ([string]$Sc['branch']) -Destination (Get-CardDestination $Sc) `
            -AlsoCompleted:($key -in 'readyToMerge', 'inFeatureBranch', 'readyToDeployTest', 'readyToRelease')
    }
    # D61: il commit di merge in develop si ricorda nello stato quando la PR completata si vede (dopo RimuoviWorktree la PR non si cerca piu)
    if ($key -eq 'readyToDeployTest' -and $pr -and $pr.State -eq 'completed' -and (Get-Field $pr 'CommitMerge')) { $Sc['commitMerge'] = [string]$pr.CommitMerge }
    $deployDevelop = Get-DeployDevelop $AreaEntry $key $Sc
    # I task servono dove si lancia dev su un task (Ready to develop, In development) e dove un task aggiunto dopo lo
    # sviluppo riporta la card In development (da In review a Ready to release, finche il worktree c'e). In feature branch (D52) un
    # task aperto non riporta indietro la card ma si segnala, e anche li i task si leggono solo finche il worktree c'e.
    $conTask = $key -in 'readyToDevelop', 'inDevelopment' -or ($Sc['folder'] -and $key -in (Get-StatesWithBranch))
    $task = if ($conTask) { @(Get-AdoTaskChildren -CardId $CardAdo.Id) } else { @() }
    # L'ordine fra le card conta solo prima che parta il lavoro: Get-Azioni decide se la card puo partire.
    $predecessors = if ($key -in 'new', 'readyToDevelop') { @(Get-CardPredecessors $CardAdo $State) } else { @() }
    if ($Sc['acceptanceProject']) {
        # D59: l'ambiente di collaudo al posto del run di deploy: l'esito ha la stessa forma (Stato, Esito) e in piu il Log
        $data = if (Get-Variable DataFolder -ErrorAction SilentlyContinue) { $DataFolder } else { Get-DataFolder }
        $run = Get-AcceptanceEnvironmentOutcome -Card ([int]$CardAdo.Id) -DataFolder $data -ProcessId ([int]$Sc['acceptancePid']) -Startup $Sc['acceptanceStartup']
    }
    elseif ($Sc['runId']) { $run = Get-AdoRun -Project $AreaEntry.adoProject -RunId ([int]$Sc['runId']) }
    $buildErrors = if ($isClosing) { Get-ClosingBuildErrors $AreaEntry $key $pr $run $Sc } else { $null }
    $outsideScope = if ($key -eq 'inDevelopment' -and $pr -and (Get-Field $pr 'Validation') -eq 'verde') { Get-PrOutsideScope $AreaEntry $pr $Sc } else { $null }
    # i commenti si scaricano una volta: il deploy li vuole tutti, le decisioni solo quelli dopo ultimoCommento
    $all = @(Get-AdoComments -Id $CardAdo.Id)
    $dopo = [int]$Sc['lastComment']
    $history = @(Get-AdoStateHistory -Id $CardAdo.Id)
    $deploy = Get-DeployCard $CardAdo $AreaEntry $Sc $key $all $history $run
    # D51: un on-hold per il limite di token di prima di D51 si scioglie quando il reset e passato, e il reset sta solo nel
    # jsonl della sessione. Si legge solo per quella card (tag di on-hold e le condizioni di Test-OnHoldPerLimite): niente
    # lettura del jsonl per le altre. Se non si legge, o non ha un reset, la card resta in on-hold.
    $lastLimit = $null
    if (@($CardAdo.Tag) -contains [string]$Cfg.States.tagOnHold -and (Test-OnHoldForLimit $Sc)) {
        $data = if (Get-Variable DataFolder -ErrorAction SilentlyContinue) { $DataFolder } else { $null }
        if (-not $data) { $data = Get-DataFolder }
        $sessionId = Get-Field (Get-Field (Get-Field $Sc 'lastSession') ([string]$Sc['lastRole'])) 'id'
        if ($sessionId) {
            try { $lastLimit = Get-Field (Get-SessionOutcome -Id ([string]$sessionId) -DataFolder $data) 'Limit' }
            catch { $lastLimit = $null }
        }
    }
    @{
        Card = $CardAdo
        Comments = @($all | Where-Object { $null -ne $_ -and [int]$_.Id -gt $dopo })
        # tutti, letti e no: il mentore della prova umana (D46) legge anche quelli che il lancio del responsabile ha gia consumato
        AllComments = $all
        History = $history
        Pr = $pr; Run = $run; DeployDevelop = $deployDevelop; CardState = $Sc; AreaEntry = $AreaEntry; Task = $task; Predecessors = $predecessors; Deploy = $deploy
        OwnRevisions = @(Get-OurReviews -Id $CardAdo.Id -Path $StatePath)
        LastSessionLimit = $lastLimit
        FeatureGroup = $featureGroup
        BuildErrors = $buildErrors
        OutsideScope = $outsideScope
    }
}

# La PR di una card come la mostra la vista: quello che serve alla riga (numero, validazione, link alla PR e al log), o null.
function New-PrDashboard($Pr, $AreaEntry) {
    if ($null -eq $Pr) { return $null }
    [pscustomobject]@{
        Id = [int]$Pr.Id; Validation = [string]$Pr.Validation; UrlLog = $Pr.UrlLog
        Url = (Get-AdoUrlPr -Project $AreaEntry.adoProject -Repo $AreaEntry.repo -Id ([int]$Pr.Id))
    }
}

# I task chiusi sul totale (i rimossi non contano), dai task che l'istantanea ha gia letto; null se non se ne conosce nessuno.
function Get-TaskProgress($Cfg, $Task) {
    $valid = @(@($Task) | Where-Object { $null -ne $_ -and $_.State -ine $Cfg.States.taskRemoved })
    if ($valid.Count -eq 0) { return $null }
    [pscustomobject]@{ Closed = @($valid | Where-Object { $_.State -ieq $Cfg.States.taskClosed }).Count; Totals = $valid.Count }
}

# D52: la funzionalita di una card come la mostrano la vista e il supervisore, dai dati che Get-FunzionalitaCard ha gia letto (nessuna
# chiamata): la Feature (id, titolo, stato), la card di chiusura (id, stato) e le sorelle (id, titolo, stato, tag). Null per una card
# isolata e, se la funzionalita non si e letta (Errore), anche li: il motivo funzionalitaIllegibile lo dice gia.
function New-DashboardFeatureGroup($FeatureGroup) {
    if ($null -eq $FeatureGroup -or (Get-Field $FeatureGroup 'Error')) { return $null }
    $feature = Get-Field $FeatureGroup 'Feature'
    [pscustomobject]@{
        Feature = [int](Get-Field $feature 'Id'); Title = [string](Get-Field $feature 'Title'); FeatureState = [string](Get-Field $feature 'State')
        Closing = [int](Get-Field $FeatureGroup 'Closing'); ClosingTitle = [string](Get-Field $FeatureGroup 'ClosingTitle'); ClosingState = [string](Get-Field $FeatureGroup 'ClosingState'); IsClosing = [bool](Get-Field $FeatureGroup 'IsClosing')
        Siblings = @(@(Get-Field $FeatureGroup 'Siblings') | Where-Object { $null -ne $_ } | ForEach-Object {
            [pscustomobject]@{ Id = [int]$_.Id; Title = [string](Get-Field $_ 'Title'); State = [string](Get-Field $_ 'State'); Tag = @(Get-Field $_ 'Tag') }
        })
    }
}

# La riga di una card senza sessione, come la vista la mostra in coda: cosa ne pensa Decisioni (azioni, motivo, gesto, attivita
# dell'operatore), il ruolo a cui andra, la PR. E la stessa lettura per la vista (Get-DatiAdo) e per il supervisore
# (src/Supervisore.ps1): una regola sola. Se la lettura fallisce l'errore sta nella riga (Errore) e il resto e vuoto.
# $Collegamenti, se c'e, riceve i predecessori della card (le catene della vista).
function Get-QueueLine($Cfg, $c, $areaEntry, $sc, $State, [string]$StatePath, $ctx, $Links = $null) {
    $line = [ordered]@{ Id = [int]$c.Id; Title = [string]$c.Title; State = [string]$c.State; Actions = 0; Role = $null; Reason = $null; ManualAction = $null; Activity = $null; Question = $null; Error = $null; Progress = $null; Predecessors = @(); Pr = $null; TogliAttesa = $false; InStateSince = $null; FeatureGroup = $null; WaitForFeatureGroup = $false; Directions = $null; WhatToDo = @() }
    try {
        $snap = Get-CardSnapshot $Cfg $c $areaEntry $sc $State $StatePath $ctx
        $d = Get-Decision -Snapshot $snap -Context $ctx
        # il mentore e il buttare l'ambiente (D59) non muovono la card: non sono un lavoro pronto per il giro
        $line.Actions = @(@($d.Actions) | Where-Object { $_.Type -notin 'LanciaMentore', 'ButtaAmbienteCollaudo' }).Count
        $line.Reason = $d.Reason
        # un on-hold che lo smistatore sta per togliere non e una cosa per una persona (D51)
        $line.TogliAttesa = @(@($d.Actions) | Where-Object { $_.Type -eq 'TogliAttesa' }).Count -gt 0
        $launches = @(@($d.Actions) | Where-Object { $_.Type -eq 'LanciaSessione' })
        $line.Role = if ($launches.Count -gt 0) { [string]$launches[0].Role } elseif ($d.Reason) { Get-Field $d.Reason 'Role' } else { $null }
        $line.ManualAction = Get-ExpectedManualAction -Snapshot $snap -Context $ctx
        $line.Activity = Get-OperatorActivity -Snapshot $snap -Context $ctx -Decision $d
        # la domanda del responsabile puo essere piu vecchia di ultimoCommento (che l'istantanea salta): si rilegge tutto
        if ($line.Activity -and $line.Activity.Activity -eq 'rispondi') {
            try { $line.Question = Format-OperatorQuestion (Get-LastRoleComment @(Get-AdoComments -Id $c.Id) 'responsabile') } catch { }
        }
        $line.Progress = Get-TaskProgress $Cfg $snap.Task
        # D57: la sezione "Cosa fare" scritta da Set-InAttesa, solo per la card che e in on-hold adesso. Una card messa in
        # on-hold prima di D57 non ha indicazioniAttesa: CosaFare resta vuoto e vista e supervisore fanno come prima.
        if (@($c.Tag) -contains [string]$Cfg.States.tagOnHold) {
            $line.Directions = Get-Field $sc 'holdDirections'
            $line.WhatToDo = @(Get-WhatToDoLines $line.Directions (Get-Field $sc 'onHoldFor'))
        }
        $line.Predecessors = @($snap.Predecessors)
        $line.Pr = New-PrDashboard $snap.Pr $areaEntry
        # D52: la funzionalita della card (null se isolata). AspettaFunzionalita: una card In feature branch ha il lavoro nel ramo e segue la
        # chiusura: non ha niente da fare e non e un problema da segnalare. La chiusura in Draft, New o Ready to develop no: ha i suoi motivi
        # (le sorelle, la persona che la sposta in New), e senza un motivo deve restare segnalabile come ferma.
        $line.FeatureGroup = New-DashboardFeatureGroup $snap.FeatureGroup
        if ($line.FeatureGroup) {
            $key = Get-StateKey $Cfg.States ([string]$c.State)
            $line.WaitForFeatureGroup = ($key -eq 'inFeatureBranch')
        }
        # da quando la card e nello stato in cui sta (l'ultimo ingresso nella storia): il supervisore lo usa per i rilasci in attesa
        $entry = @(@($snap.History) | Where-Object { $null -ne $_ -and [string]$_.To -ieq [string]$c.State }) | Select-Object -Last 1
        if ($entry) { $line.InStateSince = ConvertTo-DataUtc $entry.When }
        # l'istantanea legge i predecessori solo in New e Ready to develop: per le catene la card gia oltre li rilegge, senza toccare la decisione.
        # In un try suo, dopo la PR: se non si legge la card resta nella sua colonna e la catena non la mostra.
        try {
            $pc = @(if ((Get-StateKey $Cfg.States ([string]$c.State)) -in 'new', 'readyToDevelop') { $snap.Predecessors } else { Get-CardPredecessors $c $State })
            # FeatureId: una predecessora In feature branch della stessa Feature e unita (Test-PredecessoreUnito); le catene lo vogliono come lo smistatore
            if ($pc.Count -gt 0 -and $null -ne $Links) { $Links.Add([pscustomobject]@{ Id = [int]$c.Id; State = [string]$c.State; Predecessors = $pc; FeatureId = $(if ($line.FeatureGroup) { $line.FeatureGroup.Feature } else { $null }) }) }
        } catch { }
    }
    catch { $line.Error = $_.Exception.Message }
    $line
}
