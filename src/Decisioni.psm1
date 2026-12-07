Set-StrictMode -Version Latest

# Le decisioni dello smistatore: una funzione pura. Riceve l'istantanea di una card e il contesto del giro e restituisce
# le azioni da eseguire, nell'ordine. Non legge ne scrive niente fuori da se': niente moduli di Azure DevOps, di stato o
# di sessioni (solo i piccoli aiuti di Comune.psm1). Nessun nome di stato o di tag e' scritto qui: si usano le chiavi di config/stati.json, tradotte nei nomi
# veri da Contesto.Stati.
#
# Istantanea: Card, Commenti (dopo ultimoCommento), Storia (cambi di stato), Pr, Run, DeployDevelop (D61: Contenuto, RunId, Url), StatoCard, Voce, RevNostre
#             (revisioni scritte da noi, da Get-RevNostre), Task (i task figli della card: Id, Stato; assente = nessuno).
#             Un task e aperto se il suo stato non e taskChiuso ne taskRimosso (chiavi di config/stati.json).
#             FuoriRecinto (solo In development con la PR verde e la voce recinto nella mappa; assente = non controllato): @{ File }
#             con i file della PR fuori dalle glob del componente, o @{ Errore } se non si sono letti.
#             Predecessori (solo per le card in New e in Ready to develop; assente = nessuno): le card che devono essere unite
#             prima, ognuna con Id, Stato (nome ADO) e prId e cartella dello stato locale dello smistatore (null se non li conosce).
#             La card aspetta, senza azioni, finche ce n'e uno non unito (vedi Get-PredecessoriInAttesa).
#             Deploy (solo in Deploying to test prima di accodare il deploy, per un componente con il deploy in Test): Scelta,
#             i parametri dell'ultimo commento di deploy del responsabile (vuoto se non c'e); AmmessiLetti e Ammessi, i
#             parametri deploy* dello YAML della pipeline sul ramo della card; ErroreAmmessi, il messaggio se non si sono
#             potuti leggere. Vedi Get-SceltaDeployValida e Test-DeployDaLeggere.
#             Funzionalita (D52): null per una card isolata; altrimenti Feature, Chiusura (id della card di chiusura), Sorelle, Ramo
#             (il ramo della funzionalita su origin, null se non c'e ancora), EChiusura e StatoChiusura (il nome ADO dello stato della
#             card di chiusura); oppure @{ Errore } se la funzionalita non si e letta (la card allora non fa niente). E il solo campo
#             da cui si sa se una card e della funzionalita: vedi Test-CardFunzionalita. La card di chiusura ha EChiusura vero: vedi Test-CardChiusura.
#             ErroriBuild (solo card di chiusura): il testo degli errori della build rossa (la validazione della PR, o il run del deploy
#             in Test fallito); assente o vuoto se non ci sono passi falliti da leggere.
# Contesto:   Stati, Limiti, SessioniAttive (numero) e ConSessione (gli id di quelle card), InSviluppoPerRepo e InTestPerComponente (tabelle repo/componente ->
#             elenco di id delle card oggi in quello stato, anche quella in esame), AmbientiCollaudo (D59: gli id delle card in uno stato di Test il cui
#             componente ha la voce collaudo, anche quella in esame; assente = nessuna), Titolare (id utente), Adesso (l'ora
#             del giro, UTC; senza, i controlli sul tempo non scattano).

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
# Il testo del recinto per il reviewer: funzione pura come queste
Import-Module (Join-Path $PSScriptRoot 'Recinto.psm1') -Global
# D57: il testo "Cosa fare" di un on-hold, per chi importa Decisioni (smistatore, supervisore, vista)
Import-Module (Join-Path $PSScriptRoot 'CosaFare.psm1') -Global

$script:AgentRoles = 'responsabile|dev|reviewer|collaudatore|mentore|smistatore'
# Davanti al [ruolo] di un commento di agente puo esserci un involucro html e la menzione: l'ancora con dentro la sola
# chiocciola o il nome, i tag, gli spazi, &nbsp; e la chiocciola nuda.
$script:CommentPrefix = '(?:\s|&nbsp;|<a\b[^>]*>[^<]*</a>|<[^>]*>|@)*'

function New-Action([string]$Type, [hashtable]$Fields = @{}) {
    $a = [ordered]@{ Type = $Type }
    foreach ($k in $Fields.Keys) { $a[$k] = $Fields[$k] }
    $a
}

# Task: l'id del task su cui lavora la sessione (solo dev), null se non e legata a un task.
function New-Launch([string]$Role, [string]$Reason, $Attachment = $null, [bool]$Resume = $false, $Task = $null) {
    New-Action 'LanciaSessione' @{ Role = $Role; Reason = $Reason; Attachment = $Attachment; Resume = $Resume; Task = $Task }
}

# L'id del primo task aperto (l'elenco e nell'ordine di esecuzione), null se non ce ne sono.
function Get-FirstOpenTask($a) {
    if ($a.OpenTasks.Count -eq 0) { return $null }
    [int](Get-Field $a.OpenTasks[0] 'Id')
}

function Test-OpenTask($a, $Id) {
    $null -ne $Id -and @($a.OpenTasks | Where-Object { [int](Get-Field $_ 'Id') -eq [int]$Id }).Count -gt 0
}

# Per = sessione (si riprende la sessione), limite (si azzerano i contatori) oppure deploy (si dimentica il run fallito e si
# riaccoda il deploy): e' il valore da scrivere in inAttesaPer.
# Una MettiInAttesa non arriva quasi mai sola alla persona: Get-Decisione la passa prima al responsabile (D42, vedi
# Convert-AttesePerResponsabile). Diretta la esclude dalla passata: la persona la deve vedere subito. Tipo e la chiave della
# passata quando il motivo ha parti che cambiano (un id, un ruolo, un esito); senza, la chiave e il motivo stesso.
function New-Hold([string]$Reason, [string]$Target, [switch]$Direct, [string]$Type) {
    $fields = @{ Reason = $Reason; Target = $Target }
    if ($Direct) { $fields['Direct'] = $true }
    if ($Type) { $fields['HoldType'] = $Type }
    New-Action 'MettiInAttesa' $fields
}

# ---- la passata del responsabile prima dell'on-hold (D42) --------------------------------------------------------

# Una passata per tipo di attesa, finche una persona non interviene: passateFatte tiene le chiavi dei tipi gia esaminati e
# si svuota solo quando una persona toglie l'on-hold. Una chiave legata allo stato non bastava: i giri di revisione e di
# collaudo e le validazioni rosse attraversano piu stati, e dopo il fatto del responsabile il ciclo ripartiva.
function Get-PassKey($Az) {
    if ($Az.Contains('HoldType') -and $Az['HoldType']) { return [string]$Az['HoldType'] }
    [string]$Az.Reason
}

function Test-PassAlreadyDone($a, [string]$Key) { @(Get-Field $a.SC 'donePasses') -contains $Key }

# Cio che il responsabile riceve: il motivo dell'attesa e i dettagli che l'istantanea gia ha (il testo dell'ultima sessione,
# il link del run di deploy e della build della PR).
function New-HoldAttachment($a, $Az) {
    $lines = @("La card stava per andare in on-hold per una persona. Motivo: $($Az.Reason)")
    $text = "$(Get-Field $a.Latest 'text')"
    if ($a.LastRole -and -not [string]::IsNullOrWhiteSpace($text)) {
        $outcome = "$(Get-Field $a.Latest 'outcome')"
        $lines += "Ultima sessione ($($a.LastRole)$(if ($outcome) { ", esito $outcome" })):`n$text"
    }
    $run = Get-Field $a.Run 'Url'
    if ($run) { $lines += "Run del deploy in Test: $run" }
    $build = Get-Field $a.Pr 'UrlLog'
    if ($build) { $lines += "Build della PR: $build" }
    $lines -join "`n`n"
}

# Il punto unico: ogni MettiInAttesa decisa dallo stato diventa, la prima volta per il suo tipo, la passata del responsabile
# (si ricorda cosa si e evitato, poi parte il responsabile con il motivo 'attesa'). Restano on-hold dritte: le attese
# marcate Diretta, quelle nate da una sessione del responsabile, e quelle il cui tipo ha gia avuto la sua passata da quando
# una persona e intervenuta l'ultima volta.
function Convert-HoldsByLead($a, $Actions) {
    foreach ($az in @($Actions)) {
        if ($az.Type -ne 'MettiInAttesa') { $az; continue }
        $direct = $az.Contains('Direct') -and $az['Direct']
        $key = Get-PassKey $az
        $az.Remove('Direct'); $az.Remove('HoldType')
        if ($direct -or $a.LastRole -eq 'responsabile' -or (Test-PassAlreadyDone $a $key)) { $az; continue }
        New-Action 'AvviaPassataAttesa' @{ Reason = $az.Reason; Target = $az.Target; Role = $a.LastRole; Key = $key }
        New-Launch 'responsabile' 'attesa' (New-HoldAttachment $a $az)
    }
}

# La rete di sicurezza: il responsabile ha finito (sessione chiusa, motivo attesa, bloccato o bivio) e nessuna regola sa
# come proseguire. Senza, la card restava ferma senza on-hold e senza nessuno che la muovesse: una passata chiusa con
# l'attesa in esame persa, delle domande su un bivio di dev senza la card in Needs clarification. Non vale quando la card
# aspetta altro: in Needs clarification aspetta le risposte di una persona, e un blocco di partenza ha gia il suo motivo.
function Test-LeadWithoutFollow($a) {
    $a.LastRole -eq 'responsabile' -and (Test-Finished $a.Latest) -and
        (Get-Field $a.Latest 'reason') -in 'attesa', 'bloccato', 'bivio' -and
        $a.Key -ne 'needsClarification' -and $null -eq (Get-SourceBlock $a)
}

# I gesti che una persona deve fare e lo smistatore le segnala con un avviso, per stato della card: tipo dell'avviso, a chi
# va e testo. Sono la sola definizione, usata da chi emette l'avviso e da Get-GestoAtteso per riconoscerlo gia registrato.
# Resta solo la prova in Test del richiedente (stato inProvaUmana): test e merge in develop vanno da soli, a mano resta il
# rilascio in produzione.
$script:ExpectedManualActions = @{
    humanTest = @{ Type = 'testPronto'; Who = 'richiedente'; Text = 'Il deploy in Test e riuscito: la card aspetta la tua verifica.' }
}

# Chiave = <tipo>@<revisione dell'ultimo cambio di stato>: e' la voce da aggiungere a StatoCard.avvisi.
function New-Notice($a, $ManualAction) {
    New-Action 'Avvisa' @{ Who = $ManualAction.Who; Text = $ManualAction.Text; Key = "$($ManualAction.Type)@$($a.EntryRevision)" }
}

function Test-PersonComment($Comment) {
    $t = "$(Get-Field $Comment 'Text')"
    # il testo puo arrivare con un involucro html e con la menzione davanti: si guarda il primo [ruolo] vero
    $t -notmatch "^$script:CommentPrefix\[(?:$script:AgentRoles)\]"
}

function Test-Finished($Session) { $null -ne $Session -and $null -ne (Get-Field $Session 'end') }

function Test-ReviewExceeded($a) {
    $revision = $a.LastByRole['reviewer']
    if (-not (Test-Finished $revision) -or (Get-Field $revision 'outcome') -ne 'superata') { return $false }
    $dev = $a.LastByRole['dev']
    if (-not (Test-Finished $dev)) { return $true }
    $fr = ConvertTo-DataUtc (Get-Field $revision 'end'); $fd = ConvertTo-DataUtc (Get-Field $dev 'end')
    if ($null -eq $fr -or $null -eq $fd) { return $false }
    $fr -gt $fd
}

# Il run vale se e stato accodato dopo l'ultimo ingresso in inDeployTest: runDopoRev e la revisione di quell'ingresso.
function Test-ValidRun($a) { Test-ValidRunFrom $a.SC $a.Entry }

# D59: la card ha un run da seguire: quello del deploy in Test, o l'ambiente di collaudo che si sta creando (stessa forma, stesso runDopoRev).
function Test-SavedRun($SC) { $null -ne (Get-Field $SC 'runId') -or $null -ne (Get-Field $SC 'acceptanceProject') }

function Test-ValidRunFrom($SC, $Entry) {
    $r = Get-Field $SC 'runAfterRevision'
    (Test-SavedRun $SC) -and $null -ne $r -and $null -ne $Entry -and [int]$r -eq [int](Get-Field $Entry 'Revision')
}

# L'ultimo ingresso della card nello stato in cui si trova, dalla storia dei cambi di stato; null se non c'e.
function Get-StateEntrance($Card, $History) {
    $state = Get-Field $Card 'State'
    $ordered = @(@($History) | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Revision') })
    @($ordered | Where-Object { (Get-Field $_ 'To') -ieq $state }) | Select-Object -Last 1
}

# Per l'istantanea (D43): i commenti di deploy e lo YAML della pipeline servono solo prima di accodare il deploy, cioe quando
# la run non vale per l'ingresso attuale, o quando e fallita (tolto l'on-hold si riaccoda). Mentre la run vale non si leggono.
function Test-DeployToRead {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Card, $History, [Parameter(Mandatory)]$CardState, $Run)
    if (-not (Test-ValidRunFrom $CardState (Get-StateEntrance $Card $History))) { return $true }
    $null -ne $Run -and (Get-Field $Run 'State') -eq 'completed' -and (Get-Field $Run 'Outcome') -ne 'succeeded'
}

# Le altre card (id) che occupano un posto in una tabella dei limiti, senza quella in esame.
function Get-OtherCards($Table, $Key, [int]$Id) {
    $l = Get-Field $Table "$Key"
    if ($null -eq $l) { return @() }
    @(@($l) | Where-Object { [int]$_ -ne $Id } | ForEach-Object { [int]$_ })
}

function Get-Others($Table, $Key, [int]$Id) { @(Get-OtherCards $Table $Key $Id).Count }

# Dove riportare una card che sta sull'ambiente di Test: lo stato da cui e entrata. Se quello e uno dei tre stati di Test
# (per esempio in Automated test si arriva da Deploying to test) si va In review: tornare nello stato di Test precedente
# rifarebbe lo stesso giro all'indietro senza mai uscirne.
function Get-PreviousState($a) {
    if ($null -eq $a.Entry) { return $null }
    $prima = Get-StateKey $a.States (Get-Field $a.Entry 'From')
    if ($prima -in (Get-StatesInTest)) { return 'inReview' }
    $prima
}

# Un predecessore e unito quando il suo lavoro e in develop: Releasing e Closed, oppure Ready to release con la PR completata
# (prId noto) e il worktree gia tolto da RimuoviWorktree (cartella vuota). Tutto il resto no, anche la card rimossa:
# finche una persona non toglie il link la card dipendente aspetta.
# D52: In feature branch (il lavoro e nel ramo della funzionalita, non in develop) vale come unito solo per una card della stessa
# Feature, cioe se il predecessore ha come padre FeatureId, quella della card che aspetta: solo il suo ramo contiene quel lavoro.
# Per tutte le altre (FeatureId nullo: una card isolata) unito vuol dire in develop.
function Test-MergedPredecessor($States, $P, $FeatureId = $null) {
    switch (Get-StateKey $States (Get-Field $P 'State')) {
        'releasing' { return $true }
        'closed' { return $true }
        'inFeatureBranch' {
            $parent = Get-Field $P 'ParentId'
            return $null -ne $FeatureId -and $null -ne $parent -and [int]$parent -eq [int]$FeatureId
        }
        # D61: in Ready to deploy (test) il lavoro e gia in develop come in Ready to release
        { $_ -in 'readyToDeployTest', 'readyToRelease' } { return $null -ne (Get-Field $P 'prId') -and [string]::IsNullOrWhiteSpace("$(Get-Field $P 'folder')") }
        default { return $false }
    }
}

# I predecessori non ancora uniti: e la sola definizione di "aspetta", usata anche dal giro per scriverla nel log.
function Get-PredecessorsOnHold($States, $Predecessors, $FeatureId = $null) {
    @(@($Predecessors) | Where-Object { $null -ne $_ -and -not (Test-MergedPredecessor $States $_ $FeatureId) })
}

# D52: a quale percorso appartiene la card, una fonte sola per tutto il modulo. 'funzionalita': la card e della funzionalita (non la card
# di chiusura, e la lettura non e fallita); 'isolata': il percorso di sempre; 'perduta': la card ha la destinazione sul ramo della
# funzionalita ma la funzionalita non c'e piu (Feature rimossa, chiusura tolta o senza tag), e nessuna regola sa dove portarla.
# Prima del worktree decide la gerarchia di ADO (Funzionalita): negli stati di partenza, o se la card non ha nessuna traccia locale
# (e da prendere in carico). Dal worktree in poi decide la destinazione salvata nello stato (Get-DestinazioneCard, scritta da
# CreaWorktree e da AdottaCard): con develop la card e isolata anche se nel frattempo e stata legata a una Feature; con il ramo della
# funzionalita lo e solo se la funzionalita c'e ancora. In feature branch ha senso solo per la funzionalita. Negli stati dopo il merge
# (Ready to release e oltre) non conta: li la perdita non ferma niente.
function Get-CardPath($a) {
    $f = $a.FeatureGroup
    $valid = $null -ne $f -and -not (Get-Field $f 'Error') -and -not (Get-Field $f 'IsClosing')
    $trace = (Get-Field $a.SC 'branch') -or (Get-Field $a.SC 'folder') -or (Get-Field $a.SC 'prId') -or (Get-Field $a.SC 'destination')
    if ($a.Key -in 'new', 'needsClarification', 'readyToDevelop' -or -not $trace) { return $(if ($valid) { 'funzionalita' } else { 'isolata' }) }
    $onBranch = (Get-CardDestination $a.SC) -ne 'develop'
    if ($onBranch -and $valid) { return 'funzionalita' }
    $inProgress = $a.Key -in 'inDevelopment', 'inReview', 'deployingToTest', 'automatedTest', 'humanTest', 'readyToMerge', 'inFeatureBranch'
    if ($inProgress -and ($onBranch -or $a.Key -eq 'inFeatureBranch')) { return 'perduta' }
    'isolata'
}

# D52: la card e della funzionalita. Per le funzioni di questo modulo la domanda ha questa risposta sola: Get-PercorsoCard.
function Test-FeatureGroupCard($a) { (Get-CardPath $a) -eq 'funzionalita' }

# D52: la card di chiusura della funzionalita (non ha worktree: il suo ramo e quello della funzionalita, la destinazione develop). Per
# Get-PercorsoCard e un percorso isolato (non e una card della funzionalita): passa dai Test e dal merge in develop con le regole sue.
# La domanda ha questa risposta sola.
function Test-CardClosing($a) {
    $f = $a.FeatureGroup
    $null -ne $f -and -not (Get-Field $f 'Error') -and [bool](Get-Field $f 'IsClosing')
}

# D52: una sorella e unita quando il suo lavoro e nel ramo della funzionalita: In feature branch o oltre. Sono figlie della stessa Feature
# per definizione, quindi non serve altro (Test-PredecessoreUnito, per i predecessori veri, chiede lo stato locale).
function Test-MergedSibling($States, $S) {
    (Get-StateKey $States (Get-Field $S 'State')) -in 'inFeatureBranch', 'readyToDeployTest', 'readyToRelease', 'releasing', 'closed'
}

# D52: le sorelle della card di chiusura non ancora unite nel ramo (Sorelle non porta mai le Removed: Get-ComposizioneFunzionalita).
function Get-UnmergedSiblings($a) {
    @(@(Get-Field $a.FeatureGroup 'Siblings') | Where-Object { $null -ne $_ -and -not (Test-MergedSibling $a.States $_) })
}

# La prova di una persona (tag human-test): la card non passa dal collaudatore ma dal richiedente. Una definizione sola.
function Test-HumanTest($a) {
    $human = Get-Field $a.States 'tagHumanTest'
    [bool]($human -and @($a.Tag) -contains $human)
}

# Niente da provare in Test: la card ha il tag no-test-deploy (deciso nell'analisi o da responsabile, con il motivo sulla
# card), oppure il suo componente non ha un deploy in Test, oppure e della funzionalita (D52: il Test lo fa la card di chiusura
# sul ramo della funzionalita). Dalla revisione superata va dritta in Ready to merge.
function Test-NoTest($a) {
    $tag = Get-Field $a.States 'tagNoTestDeploy'
    ($tag -and @($a.Tag) -contains $tag) -or -not (Test-HasTest $a.AreaEntry) -or (Test-FeatureGroupCard $a)
}

# D59: il componente ha un Test: o il deploy in Test (pipelineDeploy) o l'ambiente Docker della card (collaudo).
function Test-HasTest($AreaEntry) { [bool](Get-Field $AreaEntry 'pipelineDeploy') -or (Test-AcceptanceEnvironment $AreaEntry) }

# D59: lo slot di un ambiente nuovo, il piu piccolo da 1 a Massimo che le altre card non usano; 0 se sono tutti presi. Lo slot decide le porte.
function Get-FreeAcceptanceSlot($Used, [int]$Maximum) {
    $taken = @(@($Used) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
    foreach ($n in 1..$Maximum) { if ($n -notin $taken) { return $n } }
    0
}


# Una card In review con la revisione superata passa da sola In Deploying to test. Se un'altra card dello stesso componente
# e gia in uno dei tre stati di Test (l'ambiente e uno) resta In review: e il blocco, con le card che tengono il posto. Null se la card non e pronta
# a passare o se il posto e libero.
function Get-EntranceBlockInTest($a) {
    if (Test-NoTest $a) { return $null }   # non entra in Test: il posto occupato non la ferma
    if ($a.LastRole -ne 'reviewer' -or (Get-Field $a.Latest 'outcome') -ne 'superata' -or -not (Test-ReviewExceeded $a)) { return $null }
    if ($a.OpenTasks.Count -gt 0) { return $null }
    # Ruolo: chi prendera la card quando il blocco cade. Qui e il collaudatore, che la prova dopo il deploy in Test; con
    # human-test la prova e di una persona e il collaudatore non la tocchera mai, quindi nessun ruolo.
    Get-TestLimitBlock $a $(if (Test-HumanTest $a) { $null } else { 'collaudatore' })
}

# Il posto in Test e uno per componente (cardInTestPerComponente), o uno degli ambienti di collaudo (D59): il blocco se le altre card dello stesso componente lo occupano, null
# se e libero. E la sola definizione: la usano l'ingresso in Test di una card isolata e quello della card di chiusura.
function Get-TestLimitBlock($a, $Role) {
    # D59: con l'ambiente di collaudo il posto non e del componente ma di uno degli ambienti (ambientiCollaudo), comuni a tutti i componenti
    if (Test-AcceptanceEnvironment $a.AreaEntry) {
        $l = [int](Get-Field $a.Limits 'acceptanceEnvironments')
        $others = @(@(Get-Field $a.Context 'AcceptanceEnvironments') | Where-Object { $null -ne $_ -and [int]$_ -ne $a.Id } | ForEach-Object { [int]$_ })
        if ($others.Count -ge $l) { return @{ Type = 'limiteAmbienti'; Role = $Role; Limit = $l; Card = $others } }
        return $null
    }
    $l = [int](Get-Field $a.Limits 'cardsInTestPerComponent')
    $component = Get-Field $a.AreaEntry 'component'
    $others = @(Get-OtherCards $a.Context.InTestByComponent $component $a.Id)
    if ($others.Count -ge $l) { return @{ Type = 'limiteTest'; Role = $Role; Component = $component; Limit = $l; Card = $others } }
    $null
}

# D52: In feature branch il worktree si toglie solo con la PR completata nel ramo della funzionalita (come in Ready to release): un
# worktree con la PR ancora aperta, o non trovata, ha lavoro che nessuno ha unito. Null se non c'e da aspettare.
function Get-BlockInFeature($a) {
    if ($null -eq (Get-Field $a.SC 'folder')) { return $null }
    if ($null -ne $a.Pr -and (Get-Field $a.Pr 'State') -eq 'completed') { return $null }
    @{ Type = 'inFeatureSenzaPrUnita'; Role = $null; Destination = (Get-CardDestination $a.SC) }
}

# D52: la card della funzionalita in Ready to merge non completa la PR finche la card di chiusura prova il ramo della funzionalita
# (Deploying to test, Automated test, Human test, Ready to merge): il ramo in prova non cambia sotto il collaudo. Lo stato della
# chiusura e quello che l'istantanea ha gia letto con le figlie della Feature, nessuna chiamata in piu. Null se non c'e da aspettare.
function Get-FeatureGroupAcceptanceBlock($a) {
    if (-not (Test-FeatureGroupCard $a)) { return $null }
    $name = Get-Field $a.FeatureGroup 'ClosingState'
    if ((Get-StateKey $a.States $name) -notin ((Get-StatesInTest) + @('readyToMerge'))) { return $null }
    @{ Type = 'attesaCollaudoFunzionalita'; Role = $null; Closing = [int](Get-Field $a.FeatureGroup 'Closing'); State = [string]$name }
}

# D52: la card di chiusura in Draft non la legge nessuno (Get-AdoCardAttive scarta le Draft, come lo smistatore e la vista): quando tutte le
# sorelle sono unite nel ramo e lei aspetta ancora una persona che la sposti in New, lo dice una sorella In feature branch, che la legge.
# Non e un blocco di partenza (non ferma le azioni della sorella, come togliere il worktree): e il motivo di una card senza altro da fare.
# Null se la card non e una sorella In feature branch, se la chiusura non e in Draft o se una sorella non e ancora unita.
function Get-ClosingBlockInDraft($a) {
    if ($a.Key -ne 'inFeatureBranch' -or -not (Test-FeatureGroupCard $a)) { return $null }
    if ((Get-StateKey $a.States (Get-Field $a.FeatureGroup 'ClosingState')) -ne 'draft') { return $null }
    $siblings = @(@(Get-Field $a.FeatureGroup 'Siblings') | Where-Object { $null -ne $_ })
    if ($siblings.Count -eq 0 -or @($siblings | Where-Object { -not (Test-MergedSibling $a.States $_) }).Count -gt 0) { return $null }
    $closing = [int](Get-Field $a.FeatureGroup 'Closing')
    @{ Type = 'chiusuraInBozza'; Role = $null; Closing = $closing; ManualAction = "sposta la card #$closing in New" }
}

# Perche una card non parte, se non parte per un blocco proprio dello stato: in New e in Ready to develop i predecessori
# non uniti, poi (solo Ready to develop) il limite di card in sviluppo per repo; In review il limite di card in Test per
# componente. Null se nessun blocco. E la sola definizione, usata sia da Get-AzioniNuova/Get-AzioniPronto/
# Get-AzioniInRevisione sia da Get-Decisione per dire il motivo.
function Get-SourceBlock($a) {
    if ((Get-CardPath $a) -eq 'perduta') { return @{ Type = 'funzionalitaPerduta'; Role = $null; State = [string](Get-Field $a.Card 'State'); Destination = (Get-CardDestination $a.SC) } }
    if ($a.Key -eq 'inFeatureBranch') { return Get-BlockInFeature $a }
    if ($a.Key -eq 'inReview') { return Get-EntranceBlockInTest $a }
    $closing = Test-CardClosing $a
    if ($a.Key -eq 'readyToMerge') { return $(if ($closing) { Get-ClosingCiBlock $a } else { Get-FeatureGroupAcceptanceBlock $a }) }
    if ($closing -and $a.Key -eq 'deployingToTest') { return Get-ClosingCiBlock $a }
    if ($a.Key -notin 'new', 'readyToDevelop') { return $null }
    $onHold = @(Get-PredecessorsOnHold $a.States $a.Predecessors $(if ((Test-FeatureGroupCard $a) -or $closing) { [int]$a.FeatureGroup.Feature.Id } else { $null }))
    # Ruolo: chi prendera la card quando il blocco cade, dedotto dallo stato (e l'unico punto in cui si deduce, la vista lo
    # legge da qui): in New la prende responsabile, in Ready to develop dev; la card di chiusura in Ready to develop non la prende nessuno.
    $role = if ($a.Key -eq 'new') { 'responsabile' } elseif ($closing) { $null } else { 'dev' }
    if ($closing) {
        # D52: i predecessori della card di chiusura sono le sue sorelle non unite (e gli eventuali predecessori veri). Senza sorelle non c'e da provare niente.
        if (@(@(Get-Field $a.FeatureGroup 'Siblings') | Where-Object { $null -ne $_ }).Count -eq 0) { return @{ Type = 'senzaSorelle'; Role = $role; Feature = [int]$a.FeatureGroup.Feature.Id } }
        $onHold = @(Get-UnmergedSiblings $a) + $onHold
        if ($onHold.Count -gt 0) { return @{ Type = 'predecessori'; Role = $role; Predecessors = $onHold; Siblings = $true } }
        if ($a.Key -eq 'readyToDevelop') { return Get-ClosingCiBlock $a }
        return $null
    }
    if ($onHold.Count -gt 0) { return @{ Type = 'predecessori'; Role = $role; Predecessors = $onHold } }
    if ($a.Key -ne 'readyToDevelop') { return $null }
    $l = [int](Get-Field $a.Limits 'cardsInDevelopmentPerRepo')
    $repo = Get-DevelopmentSlotKey $a.AreaEntry $a.Limits
    $others = @(Get-OtherCards $a.Context.InDevelopmentByRepo $repo $a.Id)
    if ($others.Count -ge $l) { return @{ Type = 'limiteRepo'; Role = 'dev'; Repo = $repo; Limit = $l; Card = $others } }
    $null
}

# D52: cosa ferma la card di chiusura oltre alle sorelle: la PR ramo della funzionalita -> develop in conflitto (Ready to develop, Ready to
# merge), la CI rossa (la validazione della PR in Ready to develop e in Ready to merge; il run del deploy in Deploying to test), solo con
# errori di codice (ErroriBuild: test falliti o errori di compilazione; senza, nel dubbio e infrastruttura: un rilancio della validazione,
# o il deploy fallito di sempre), il posto in Test occupato (PR verde). Null se niente la ferma. Ruolo e sempre null: e un'attesa. Le
# prime due non sono pero solo attese: Get-AzioneBloccoChiusura ne ricava il lavoro (il responsabile scrive la correzione, lo smistatore
# crea la Bug allinea-develop), una volta; poi la card aspetta le sorelle (la Bug) e, se non cambia niente, questo motivo.
function Get-ClosingCiBlock($a) {
    $pr = $a.Pr
    switch ($a.Key) {
        'readyToDevelop' {
            if ($null -eq $pr) { return $null }
            switch (Get-Field $pr 'Validation') {
                'conflitti' { return (New-FeatureGroupConflictsBlock $a) }
                # solo con errori di codice (test falliti, compilazione): senza, nel dubbio e infrastruttura e si rilancia (Get-AzioniProntoChiusura)
                'rossa' { if (-not [string]::IsNullOrWhiteSpace("$($a.BuildErrors)")) { return (New-FeatureGroupFailedCiBlock $a 'validazione' (Get-Field $pr 'BuildId') (Get-Field $pr 'UrlLog')) } }
                'verde' { if (-not (Test-NoTest $a)) { return (Get-TestLimitBlock $a $null) } }
            }
        }
        'deployingToTest' {
            $run = $a.Run
            if (-not (Test-ValidRun $a) -or $null -eq $run -or (Get-Field $run 'State') -ne 'completed' -or (Get-Field $run 'Outcome') -eq 'succeeded') { return $null }
            if ([string]::IsNullOrWhiteSpace("$($a.BuildErrors)")) { return $null }
            return (New-FeatureGroupFailedCiBlock $a 'deploy' (Get-Field $a.SC 'runId') (Get-Field $run 'Url'))
        }
        'readyToMerge' {
            if ($null -eq $pr -or (Get-Field $pr 'State') -ne 'active') { return $null }
            switch (Get-Field $pr 'Validation') {
                'conflitti' { return (New-FeatureGroupConflictsBlock $a) }
                # la validazione rossa dopo un rilancio di scadute: come in Ready to develop, non e un completamento che non riesce
                'rossa' { if (-not [string]::IsNullOrWhiteSpace("$($a.BuildErrors)")) { return (New-FeatureGroupFailedCiBlock $a 'validazione' (Get-Field $pr 'BuildId') (Get-Field $pr 'UrlLog')) } }
            }
        }
    }
    $null
}

function New-FeatureGroupConflictsBlock($a) {
    @{ Type = 'conflittiFunzionalita'; Role = $null; Branch = [string](Get-Field $a.SC 'branch'); Destination = (Get-CardDestination $a.SC) }
}

# Build: l'id della build rossa (della PR, o del run del deploy): e la chiave con cui si ricorda che il responsabile l'ha gia vista.
function New-FeatureGroupFailedCiBlock($a, [string]$Source, $Build, $Url) {
    @{ Type = 'ciRossaFunzionalita'; Role = $null; Source = $Source; Build = $Build; Url = $Url; Errors = [string]$a.BuildErrors }
}

# I campi che una persona azzera togliendo un on-hold per limite: un elenco solo, per Get-Decisione (che decide come se fossero gia a zero) e
# per l'azione AzzeraContatori di chi esegue. ciRosseDiFila e il contatore delle sessioni del responsabile per la CI rossa.
function Get-CounterFields {
    [ordered]@{ reviewCycles = 0; consecutiveFailures = 0; acceptanceCycles = 0; retries = 0; consecutiveCiFailures = 0; completePr = $null; commitReturn = $null; onHoldFor = $null }
}

# La CI della card di chiusura e verde: la validazione della PR, o il run del deploy riuscito.
function Test-ClosingCiGreen($a) {
    if ($null -ne $a.Pr -and (Get-Field $a.Pr 'Validation') -eq 'verde') { return $true }
    $run = $a.Run
    $a.Key -in (Get-StatesInTest) -and (Test-ValidRun $a) -and $null -ne $run -and (Get-Field $run 'State') -eq 'completed' -and (Get-Field $run 'Outcome') -eq 'succeeded'
}

# D52, gruppo 5: il lavoro che un blocco della card di chiusura porta con se, una volta sola; altrimenti niente, e la card aspetta con il
# motivo del blocco (Get-Decisione).
# La CI rossa con errori di codice: il responsabile (motivo ciRossa, gli errori come allegato) scrive la correzione; una volta per build
# (ciRossaGestita), e al piu rosseDiFila volte di fila (ciRosseDiFila, azzerato dalla CI verde). Se ha guardato la build e non ha scritto
# una correzione, qualunque sia il suo esito, serve una persona: on-hold, non un'attesa muta. Quando una persona toglie quell'on-hold, per
# la validazione si rilancia la validazione invece di rilanciare il responsabile sulla stessa build.
# I conflitti con develop: lo smistatore crea la Bug allinea-develop, da se (la decisione e meccanica), una volta per commit di testa
# della PR; se per quel commit la Bug c'e gia ma nessuna sorella allinea-develop e viva (rimossa senza unirla), serve una persona.
function Get-ClosingBlockAction($a, $Block) {
    switch ($Block.Type) {
        'ciRossaFunzionalita' {
            $build = [string]$Block.Build
            if ([string]::IsNullOrWhiteSpace($build)) { return }
            if ([string](Get-Field $a.SC 'handledCiFailure') -eq $build) {
                if ((Get-Field $a.SC 'retryCiFailure') -and $Block.Source -eq 'validazione') { return New-Action 'RilanciaValidazione' @{ Session = '' } }
                $u = $a.Latest
                if ($a.LastRole -eq 'responsabile' -and (Test-Finished $u) -and (Get-Field $u 'reason') -eq 'ciRossa') {
                    return New-Hold "il responsabile ha guardato la CI rossa della card di chiusura (build $build) e non ha scritto una correzione: serve una persona, la sua diagnosi e nel commento sulla card" 'limite' -Direct
                }
                return
            }
            $limit = [int](Get-Field $a.Limits 'consecutiveFailures')
            if ($limit -gt 0 -and [int](Get-Field $a.SC 'consecutiveCiFailures') -ge $limit) {
                return New-Hold "troppe sessioni del responsabile per la CI rossa della card di chiusura ($limit di fila): una persona guarda la build ($($Block.Url))" 'limite' -Direct
            }
            $where = if ($Block.Source -eq 'deploy') { 'Il deploy in Test della card di chiusura ha la build o i test falliti' } else { 'La validazione della PR della card di chiusura e rossa' }
            $attachment = "$where (build $build$(if ($Block.Url) { ", $($Block.Url)" })), con errori di codice. Scrivi la correzione (card.ps1 correzione) se la causa e nel codice della funzionalita.`n`nErrori:`n$($Block.Errors)"
            $launchAction = New-Launch 'responsabile' 'ciRossa' $attachment
            $launchAction['Build'] = $build
            $launchAction
        }
        'conflittiFunzionalita' {
            $commit = [string](Get-Field $a.Pr 'LastCommit')
            $done = @(@(Get-Field $a.SC 'doneAlignments') | Where-Object { $null -ne $_ }) + @(Get-BugCreate $a.AllComments 'allinea')
            if ($commit -and $done -contains $commit) {
                $alive = @(@(Get-Field $a.FeatureGroup 'Siblings') | Where-Object { $null -ne $_ -and @($_.Tag) -contains [string]$a.States.tagAlignDevelop })
                if ($alive.Count -eq 0) {
                    return New-Hold "la PR $($Block.Branch) verso $($Block.Destination) ha ancora conflitti e la Bug allinea-develop per questo commit non c'e piu (rimossa senza unirla?): una persona decide" 'limite' -Direct
                }
                return
            }
            New-Action 'CreaAllineaDevelop' @{ FeatureId = [int]$a.FeatureGroup.Feature.Id; Branch = $Block.Branch; Commit = $commit }
        }
    }
}
# D52, gruppo 5: la prossima correzione scritta dal responsabile sulla card di chiusura di cui non c'e ancora la Bug. La chiave e l'id del
# commento (correzioniFatte): una correzione, una Bug. Si leggono tutti i commenti, non solo i nuovi: la chiave basta a non rifarla.
function Get-PendingCorrection($a) {
    # fatta = la chiave e nello stato locale (scorciatoia) o c'e il commento dello smistatore sulla card (vale da ogni PC e a stato perso)
    $done = @(@(Get-Field $a.SC 'doneCorrections') | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ }) + @(Get-BugCreate $a.AllComments 'correzione')
    @(Get-WrittenCorrections $a.AllComments | Where-Object { [string]$_.Id -notin $done }) | Select-Object -First 1
}

# ---- una funzione per stato --------------------------------------------------------------------------------------

function Get-NewActions($a) {
    if (Get-SourceBlock $a) { return }
    # responsabile ha gia' finito su questa card e la card e' ancora in New: non ha portato avanti niente
    if ($a.LastRole -eq 'responsabile' -and (Test-Finished $a.Latest)) {
        $end = ConvertTo-DataUtc (Get-Field $a.Latest 'end')
        $dal = if ($a.Entry) { ConvertTo-DataUtc (Get-Field $a.Entry 'When') } else { $null }
        if ($null -eq $end -or $null -eq $dal -or $end -ge $dal) {
            return New-Hold 'responsabile ha finito ma la card e rimasta in New' 'sessione'
        }
    }
    New-Launch 'responsabile' 'nuova'
}

function Get-ActionsToClarify($a) {
    if (@($a.Comments | Where-Object { Test-PersonComment $_ }).Count -gt 0) {
        return New-Launch 'responsabile' 'commento'
    }
}

# D52: la card di chiusura in Ready to develop non sviluppa niente e non ha un worktree: apre la PR ramo della funzionalita -> develop e
# ne segue la validazione. Il ramo salvato c'e gia (ImpostaRamoChiusura, prima dello switch di Get-AzioniDelloStato); le sorelle, la PR
# in conflitto, la CI rossa e il posto in Test occupato sono un motivo (Get-BloccoPartenza) e arrivano qui gia filtrati.
function Get-ClosingReadyActions($a) {
    if ($null -eq $a.Pr) { return New-Action 'ApriPr' }
    switch (Get-Field $a.Pr 'Validation') {
        'verde' { New-Action 'SpostaCard' @{ State = 'deployingToTest' } }
        # D47: develop e cambiato e la validazione e scaduta
        'scaduta' { New-Action 'RilanciaScadute' }
        # rossa con errori di codice e gia un motivo (Get-BloccoPartenza). Senza, nel dubbio e infrastruttura: un rilancio (conta in rilanci),
        # e se resta rossa decide una persona
        'rossa' {
            if ([int](Get-Field $a.SC 'retries') -ge 1) {
                New-Hold "la validazione della PR e rossa senza errori di codice anche dopo un rilancio: sembra infrastruttura, guarda la build ($(Get-Field $a.Pr 'UrlLog'))" 'limite'
            }
            else { New-Action 'RilanciaValidazione' @{ Session = '' } }
        }
    }
}

function Get-ReadyActions($a) {
    $block = Get-SourceBlock $a
    # D52: dei blocchi della card di chiusura due portano un lavoro (la correzione per la CI rossa, la Bug allinea-develop per i conflitti)
    if ($block) { if (Test-CardClosing $a) { return Get-ClosingBlockAction $a $block }; return }
    if (Test-CardClosing $a) { return Get-ClosingReadyActions $a }
    if (Test-FeatureGroupCard $a) {
        # D52: il worktree parte dal ramo della funzionalita, che si crea prima se su origin non c'e ancora (Ramo nullo: la base la
        # riempie chi esegue, con il ramo appena creato). La Feature passa Active con la prima card che entra in sviluppo.
        $f = $a.FeatureGroup
        if ($null -eq (Get-Field $f 'Branch')) { New-Action 'CreaRamoFunzionalita' @{ FeatureId = [int]$f.Feature.Id } }
        New-Action 'CreaWorktree' @{ Base = (Get-Field $f 'Branch') }
        if ((Get-Field $f.Feature 'State') -ieq (Get-Field $a.States 'featureNew')) {
            New-Action 'AggiornaFeature' @{ FeatureId = [int]$f.Feature.Id; State = 'featureActive' }
        }
    }
    else { New-Action 'CreaWorktree' }
    New-Action 'SpostaCard' @{ State = 'inDevelopment' }
    New-Launch 'dev' 'pronto' $null $false (Get-FirstOpenTask $a)
}

# Il titolo con cui si apre la PR. La pr-validation dei repo vuole un tipo conventional-commit coerente col prefisso
# del ramo (feature/* -> feat, rami di bug -> fix), perche develop ricava la versione dai titoli delle PR unite.
function Get-PrTitle([string]$Branch, [string]$Title) {
    $title = $Title.Trim()
    if ($title -cmatch '^[a-z]+(\([^)]*\))?!?:') { return $title }
    $type = if ($Branch -match '^feature[/-]') { 'feat' } elseif ($Branch -match '^(bug)?fix[/-]') { 'fix' } else { $null }
    if ($type) { "${type}: $title" } else { $title }
}

# Il percorso della PR, dopo che dev ha finito: aprirla, poi seguirne la validazione fino a reviewer.
function Get-PrActions($a) {
    if ($null -eq $a.Pr) { return New-Action 'ApriPr' }
    switch (Get-Field $a.Pr 'Validation') {
        'rossa' {
            if ((Get-Field $a.Pr 'BuildId') -eq (Get-Field $a.SC 'handledFailed')) { return }
            if ([int](Get-Field $a.SC 'consecutiveFailures') -ge [int](Get-Field $a.Limits 'consecutiveFailures')) {
                return New-Hold 'troppe validazioni rosse di fila' 'limite'
            }
            return New-Launch 'dev' 'rossa' (Get-Field $a.Pr 'UrlLog')
        }
        'verde' {
            New-Action 'SpostaCard' @{ State = 'inReview' }
            # il recinto lo controlla lo smistatore, sui file della PR; se e un'eccezione giustificata lo giudica il reviewer
            New-Launch 'reviewer' 'verde' (Format-ScopeAttachment (Get-Field $a 'OutsideScope') ([string](Get-Field $a.AreaEntry 'component')))
        }
        # D47: develop e cambiato e la validazione e scaduta; per andare dal reviewer serve, quindi si rilancia.
        'scaduta' { return New-Action 'RilanciaScadute' }
        'conflitti' {
            # I conflitti con develop li risolve dev e li racconta sulla card; una scelta che non sa fare diventa un bivio
            # per responsabile. Se dev ci ha gia provato e restano, decide una persona.
            if ($a.LastRole -eq 'dev' -and (Get-Field $a.Latest 'reason') -eq 'conflitti') {
                return New-Hold "la PR ha ancora conflitti con $(Get-CardDestination $a.SC) dopo che dev ha provato a risolverli" $null
            }
            return New-Launch 'dev' 'conflitti'
        }
        'inCorso' {
            # Una validazione in corso da troppo dopo la fine di dev e un segnale (build bloccata, esito non letto):
            # un avviso, una volta per sessione di dev, senza fermare la card.
            $limit = Get-Field $a.Limits 'validationMinutes'
            $time = ConvertTo-DataUtc (Get-Field $a.Context 'Now')
            $end = ConvertTo-DataUtc (Get-Field $a.Latest 'end')
            if ($null -eq $limit -or $null -eq $time -or $null -eq $end -or ($time - $end).TotalMinutes -le [double]$limit) { return }
            $key = "validazioneLunga@$(Get-Field $a.Latest 'id')"
            if (@(Get-Field $a.SC 'notices') -contains $key) { return }
            return New-Action 'Avvisa' @{ Who = 'titolare'; Key = $key
                Text = "La validazione della PR e in corso da piu di $limit minuti dalla fine di dev: controlla la build ($(Get-Field $a.Pr 'UrlLog'))." }
        }
    }
}

function Get-ActionsInDevelopment($a) {
    $outcome = Get-Field $a.Latest 'outcome'
    if ($a.LastRole -eq 'responsabile' -and $outcome -eq 'fatto') {
        # ha risolto un bivio di dev, o ha riportato qui la card da Automated test o Human test con un brief
        $ownComments = @($a.Comments | Where-Object { "$(Get-Field $_ 'Text')" -match "^$script:CommentPrefix\[responsabile\]" })
        $text = if ($ownComments.Count -gt 0) { Get-Field $ownComments[-1] 'Text' } else { Get-Field $a.Latest 'text' }
        return New-Launch 'dev' 'decisione' $text $false (Get-FirstOpenTask $a)
    }
    # Il responsabile che non riesce a sbloccare un blocco o un bivio di dev (D40) si ferma per una persona. Senza questa
    # regola la card restava In development senza on-hold e senza nessuno che la muovesse. La passata prima dell'on-hold
    # (motivo 'attesa', D42) la chiude Get-Decisione. Va dritta alla persona: nasce da una sessione del responsabile.
    if ($a.LastRole -eq 'responsabile' -and $outcome -eq 'bloccato' -and (Get-Field $a.Latest 'reason') -ne 'attesa') {
        return New-Hold 'il responsabile non riesce a sbloccare la card: la sua diagnosi e nel commento' 'sessione'
    }
    # una card con task aperti e nessuna sessione ancora: parte dev sul primo task aperto
    if (-not $a.LastRole -and $a.OpenTasks.Count -gt 0) { return New-Launch 'dev' 'task' $null $false (Get-FirstOpenTask $a) }
    # Nessuna sessione da qui: la card e stata presa in carico da un altro PC (spec, sezione 19). Con la PR si segue la
    # PR; senza, dev riprende il lavoro dal ramo.
    if (-not $a.LastRole) {
        if ($null -eq $a.Pr) { return New-Launch 'dev' 'presaInCarico' }
        return Get-PrActions $a
    }
    # D49: la card e tornata In development da uno stato successivo (revisione, Test, collaudo). La riporta il responsabile
    # nella passata prima di un on-hold (D42), che non cambia l'ultimo ruolo, o una persona. Senza questa regola restava ferma
    # in silenzio (card 11, 20/11: ultimo ruolo collaudatore, task #45 aperto, nessuno partiva).
    if ($a.LastRole -notin 'dev', 'responsabile') {
        $lead = Get-Field $a.LastByRole 'responsabile'
        $leadEnd = ConvertTo-DataUtc (Get-Field $lead 'end')
        $lastEnd = ConvertTo-DataUtc (Get-Field $a.Latest 'end')
        if ((Get-Field $lead 'outcome') -eq 'fatto' -and $null -ne $leadEnd -and ($null -eq $lastEnd -or $leadEnd -gt $lastEnd)) {
            $ownComments = @($a.Comments | Where-Object { "$(Get-Field $_ 'Text')" -match "^$script:CommentPrefix\[responsabile\]" })
            $text = if ($ownComments.Count -gt 0) { Get-Field $ownComments[-1] 'Text' } else { Get-Field $lead 'text' }
            return New-Launch 'dev' 'decisione' $text $false (Get-FirstOpenTask $a)
        }
        if ($a.OpenTasks.Count -gt 0) { return New-Launch 'dev' 'taskAggiunto' $null $false (Get-FirstOpenTask $a) }
        return New-Hold "la card e tornata In development dopo $($a.LastRole), senza task aperti ne indicazioni del responsabile" 'limite'
    }
    if ($a.LastRole -ne 'dev') { return }
    switch ($outcome) {
        'bloccato' {
            # D40: prima di fermarsi per una persona guarda il responsabile, che ha piu attrezzi di dev e puo sbloccare
            # (rinominare la PR, chiarire un criterio) o decidere che serve davvero Titolare. Una volta sola: se dev si
            # blocca di nuovo subito dopo la sua decisione, decide una persona.
            $lead = Get-Field (Get-Field $a.SC 'lastSession') 'responsabile'
            if ((Get-Field $a.Latest 'reason') -eq 'decisione' -and (Get-Field $lead 'reason') -eq 'bloccato') {
                return New-Hold 'dev e ancora bloccato dopo la decisione del responsabile' 'sessione' -Direct
            }
            return New-Launch 'responsabile' 'bloccato' (Get-Field $a.Latest 'text')
        }
        'rilancia' {
            # D38: dev, partito per una validazione rossa, giudica instabile il test che fallisce (non si riproduce e non
            # c'entra con la card). La validazione si rilancia una volta per card; dopo il rilancio si segue la PR come
            # sempre. Un secondo rilancio lo decide una persona: il test va guardato.
            if ((Get-Field $a.Latest 'reason') -ne 'rossa') {
                return New-Hold 'dev chiede di rilanciare la validazione, ma non era partito per una validazione rossa' 'sessione'
            }
            if ((Get-Field $a.SC 'retryOf') -eq (Get-Field $a.Latest 'id')) { return Get-PrActions $a }
            if ([int](Get-Field $a.SC 'retries') -ge 1) {
                return New-Hold 'dev chiede di nuovo di rilanciare la validazione: il test che fallisce va guardato da una persona' 'limite'
            }
            return New-Action 'RilanciaValidazione' @{ Session = [string](Get-Field $a.Latest 'id') }
        }
        'bivio' { return New-Launch 'responsabile' 'bivio' (Get-Field $a.Latest 'text') }
        'fatto' {
            # Il percorso della PR parte solo senza task aperti. Se il task della sessione e ancora aperto dev non l'ha chiuso:
            # non si passa al successivo (la card non gira a vuoto), si aspetta una persona.
            if ($a.OpenTasks.Count -gt 0) {
                $reportedTask = Get-Field $a.Latest 'task'
                if (Test-OpenTask $a $reportedTask) { return New-Hold "dev ha finito ma il task $reportedTask e ancora aperto: non l'ha chiuso" 'sessione' -Type 'taskNonChiuso' }
                return New-Launch 'dev' 'taskSuccessivo' $null $false (Get-FirstOpenTask $a)
            }
            return Get-PrActions $a
        }
    }
}

# Un task aperto dopo lo sviluppo (aggiunto da In revisione in poi) riporta la card In development con dev sul primo
# task aperto: la revisione fatta non copre il lavoro nuovo e la rifa il giro normale, dopo la PR aggiornata.
function Get-AddedTaskActions($a) {
    if ($a.OpenTasks.Count -eq 0) { return }
    New-Action 'RiportaIndietro' @{ State = 'inDevelopment'; Reason = "C'e un task aperto aggiunto dopo lo sviluppo: la card torna In development" }
    New-Launch 'dev' 'taskAggiunto' $null $false (Get-FirstOpenTask $a)
}

function Get-ActionsInReview($a) {
    # presa in carico da un altro PC: la revisione fatta la non si vede da qui, reviewer la rifa
    if (-not $a.LastRole) { return New-Launch 'reviewer' 'presaInCarico' }
    if ($a.LastRole -eq 'dev' -and (Get-Field $a.Latest 'outcome') -eq 'fatto' -and $a.OpenTasks.Count -eq 0 -and
        $null -ne $a.Pr -and (Get-Field $a.Pr 'Validation') -eq 'verde') {
        # tornata qui da uno stato di Test perche la revisione non era piu superata: dev ha finito dopo il reviewer e la PR e
        # verde, la revisione si rifa
        return New-Launch 'reviewer' 'verde'
    }
    if ($a.LastRole -ne 'reviewer') { return }
    $outcome = Get-Field $a.Latest 'outcome'
    # con i rilievi la card torna comunque In development: prima i rilievi, il task lo prende il giro dopo
    if ($outcome -ne 'bloccante' -and $a.OpenTasks.Count -gt 0) { return Get-AddedTaskActions $a }
    switch ($outcome) {
        'bloccante' {
            if ([int](Get-Field $a.SC 'reviewCycles') -ge [int](Get-Field $a.Limits 'reviewCycles')) {
                return New-Hold 'troppi giri di revisione' 'limite'
            }
            New-Action 'SpostaCard' @{ State = 'inDevelopment' }
            New-Launch 'dev' 'rilievi' (Get-Field $a.Latest 'text')
        }
        'superata' {
            if (-not (Test-ReviewExceeded $a)) { return }
            # nessun gesto da aspettare: la card passa da sola In Deploying to test, dove il giro dopo accoda il deploy; senza
            # niente da provare in Test va dritta in Ready to merge
            if (Get-SourceBlock $a) { return }
            New-Action 'SpostaCard' @{ State = $(if (Test-NoTest $a) { 'readyToMerge' } else { 'deployingToTest' }) }
        }
    }
}

# Cio che vale in tutti e tre gli stati di Test: un task aggiunto riporta la card In development, una revisione non piu
# superata la riporta indietro, e con no-test-deploy (messo a card gia in Test) non c'e niente da provare. Restituisce le
# azioni da fare (in Azioni, anche nessuna), o $null se la card puo proseguire con la logica del suo stato.
function Get-CommonActionsInTest($a) {
    if ($null -eq $a.Entry) { return @{ Actions = @() } }
    if ($a.OpenTasks.Count -gt 0) { return @{ Actions = @(Get-AddedTaskActions $a) } }
    # D52: la card di chiusura non ha reviewer, quindi nessuna revisione che possa non essere piu superata
    if (-not (Test-CardClosing $a) -and -not (Test-ReviewExceeded $a)) {
        $prima = Get-PreviousState $a
        if (-not $prima) { return @{ Actions = @() } }
        return @{ Actions = @(New-Action 'RiportaIndietro' @{ State = $prima; Reason = 'La revisione non e superata' }) }
    }
    if (Test-NoTest $a) { return @{ Actions = @(New-Action 'SpostaCard' @{ State = 'readyToMerge' }) } }
    $null
}

# I parametri del deploy in Test li sceglie il responsabile (D43): l'ultimo suo commento di deploy, che l'istantanea porta in
# Deploy.Scelta. Si verificano di nuovo sull'elenco dei parametri deploy* dello YAML della pipeline sul ramo della card
# (Deploy.Ammessi, valido solo con Deploy.AmmessiLetti: un elenco letto puo essere vuoto). Senza scelta, con un nome che lo
# YAML non ha piu o con l'elenco che non si e potuto leggere (Deploy.ErroreAmmessi) niente deploy: un'attesa, che passa prima
# dal responsabile (D42). Elenco non letto e senza errore (nessun ramo): decide l'azione, che senza ramo si ferma.
# Restituisce Parametri e Spenti (i deploy* dell'elenco non scelti, che la run mette a false), oppure Attesa.
function Get-ValidDeployChoice($a) {
    $parameters = @(@(Get-Field $a.Deploy 'Choice') | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | ForEach-Object { [string]$_ })
    if ($parameters.Count -eq 0) { return @{ Hold = (New-Hold 'manca la scelta del deploy in Test del responsabile' 'deploy') } }
    $failure = "$(Get-Field $a.Deploy 'AllowedError')"
    if ($failure) {
        return @{ Hold = (New-Hold "non riesco a leggere i parametri del deploy in Test: $failure" 'deploy' -Type 'parametriDeployIlleggibili') }
    }
    $disabled = @()
    if (Get-Field $a.Deploy 'ReadAllowed') {
        # Get-Campo srotolerebbe un elenco vuoto in null: qui l'elenco letto resta un elenco, anche vuoto
        $allowed = @(@(Get-Field $a.Deploy 'Allowed') | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
        $unknown = @($parameters | Where-Object { $_ -cnotin $allowed })
        if ($unknown.Count -gt 0) {
            return @{ Hold = (New-Hold "parametro di deploy sconosciuto: $($unknown -join ', ')" 'deploy' -Type 'parametroDeploySconosciuto') }
        }
        $disabled = @($allowed | Where-Object { $_ -cnotin $parameters })
    }
    @{ Parameters = $parameters; Disabled = $disabled; Hold = $null }
}

# Deploying to test: si accoda il deploy e se ne aspetta l'esito; riuscito, la card va dalla persona (human-test) o dal
# collaudatore.
function Get-ActionsInDeployTest($a) {
    $common = Get-CommonActionsInTest $a
    if ($common) { return $common.Actions }
    if (-not (Test-ValidRun $a)) {
        $block = Get-TestLimitBlock $a $null
        if ($block) {
            # la card di chiusura non e passata da In review: aspetta in Ready to develop
            $reason = if ($block.Type -eq 'limiteAmbienti') { 'Gli ambienti di collaudo sono tutti occupati' } else { 'Un altra card dello stesso componente e gia in test' }
            return New-Action 'RiportaIndietro' @{ State = $(if (Test-CardClosing $a) { 'readyToDevelop' } else { 'inReview' }); Reason = $reason }
        }
        # D59: l'ambiente Docker della card al posto del deploy: nessun parametro da scegliere. Chiusura: l'ambiente si crea dal worktree
        # della card di chiusura, aggiornato al ramo della funzionalita (come per il collaudatore).
        if (Test-AcceptanceEnvironment $a.AreaEntry) { return New-Action 'CreaAmbienteCollaudo' @{ Revision = $a.EntryRevision; Closing = [bool](Test-CardClosing $a) } }
        $choice = Get-ValidDeployChoice $a
        if ($choice.Hold) { return $choice.Hold }
        # Rev: la revisione d'ingresso in Deploying to test, che il giro salva come runDopoRev (vale per Test-RunValido)
        return New-Action 'AccodaDeployTest' @{ Revision = $a.EntryRevision; Parameters = $choice.Parameters; Disabled = $choice.Disabled }
    }
    if ($null -eq $a.Run -or (Get-Field $a.Run 'State') -ne 'completed') { return }
    if ((Get-Field $a.Run 'Outcome') -ne 'succeeded') {
        # D52: la card di chiusura con la build o i test falliti non e un deploy da rilanciare: il responsabile scrive la correzione (una
        # volta per build), poi attesa con il suo motivo
        if (Test-CardClosing $a) {
            $block = Get-ClosingCiBlock $a
            if ($block) { return Get-ClosingBlockAction $a $block }
        }
        if (Test-AcceptanceEnvironment $a.AreaEntry) {
            return New-Hold "ambiente di collaudo non creato, log: $(Get-Field $a.Run 'Log'): sistemata la causa, togli il tag e l ambiente si ricrea" 'deploy' -Type 'deployFallito'
        }
        $url = Get-Field $a.Run 'Url'
        $run = if ($url) { "[run $(Get-Field $a.SC 'runId')]($url)" } else { "run $(Get-Field $a.SC 'runId')" }
        return New-Hold "deploy in Test fallito ($run): sistemata la causa, togli il tag e il deploy si rilancia" 'deploy' -Type 'deployFallito'
    }
    # la prova di una persona solo se la card la chiede (tag human-test); la card di chiusura passa sempre dal collaudo automatico
    $state = if ((Test-HumanTest $a) -and -not (Test-CardClosing $a)) { 'humanTest' } else { 'automatedTest' }
    New-Action 'SpostaCard' @{ State = $state }
}

# Human test: all'ingresso l'avviso al richiedente (una volta per ingresso); un commento di una persona va a responsabile.
function Get-ActionsInHumanTest($a) {
    $common = Get-CommonActionsInTest $a
    if ($common) { return $common.Actions }
    if (@($a.Comments | Where-Object { Test-PersonComment $_ }).Count -gt 0) { return New-Launch 'responsabile' 'verificaInTest' }
    $manualAction = $script:ExpectedManualActions['humanTest']
    $key = "$($manualAction.Type)@$($a.EntryRevision)"
    if (@(Get-Field $a.SC 'notices') -contains $key) { return }
    New-Notice $a $manualAction
}

# Automated test: prova il collaudatore. Un commento di una persona non ancora letto conta piu dell'esito del collaudo: prima
# lo legge responsabile (una sessione alla volta: se il collaudatore lavora, Get-Decisione non decide niente finche non ha
# finito). Il commento resta non letto fino al lancio di responsabile, perche lo smistatore lo segna letto solo a sessione lanciata.
function Get-ActionsInAcceptance($a) {
    $common = Get-CommonActionsInTest $a
    if ($common) { return $common.Actions }
    if (@($a.Comments | Where-Object { Test-PersonComment $_ }).Count -gt 0) { return New-Launch 'responsabile' 'commentoInCollaudo' }
    Get-AcceptanceActions $a
}

# In Automated test prova un modello, il collaudatore (spec, sezione 20). Lo smistatore sposta la card in base al suo
# esito: superata -> Ready to merge; respinta -> il resoconto a responsabile, che crea i task e riporta la card In
# development; bloccato -> on-hold. Al piu giriCollaudo collaudi respinti di fila.
function Get-AcceptanceActions($a) {
    # Il collaudo che vale e quello partito dopo l'ultimo ingresso In Automated test: uno di prima riguarda un altro deploy.
    $acceptance = $a.LastByRole['collaudatore']
    $dal = if ($a.Entry) { ConvertTo-DataUtc (Get-Field $a.Entry 'When') } else { $null }
    $when = ConvertTo-DataUtc $(if (Get-Field $acceptance 'start') { Get-Field $acceptance 'start' } else { Get-Field $acceptance 'end' })
    $valid = (Test-Finished $acceptance) -and ($null -eq $dal -or ($null -ne $when -and $when -ge $dal))

    # responsabile ha gia letto un collaudo respinto (doveva riportare la card In development con i task): non si rifa il
    # collaudo sullo stesso deploy.
    if ($a.LastRole -eq 'responsabile' -and (Test-Finished $a.Latest) -and (Get-Field $a.Latest 'reason') -eq 'collaudoRespinto') {
        return New-Hold 'responsabile ha letto il collaudo respinto ma la card e rimasta In Automated test' 'sessione'
    }
    # L'esito vale anche se dopo il collaudo e passato responsabile a leggere un commento di una persona senza trovare niente
    # da fare (se avesse trovato un difetto la card sarebbe tornata in sviluppo e questo collaudo non varrebbe piu).
    if ($valid -and $a.LastRole -in 'collaudatore', 'responsabile') {
        $outcome = Get-Field $acceptance 'outcome'
        switch ($outcome) {
            # la card di chiusura con human-test, dopo il collaudo automatico, passa alla prova di una persona
            'superata' { return New-Action 'SpostaCard' @{ State = $(if ((Test-CardClosing $a) -and (Test-HumanTest $a)) { 'humanTest' } else { 'readyToMerge' }) } }
            'respinta' {
                if ([int](Get-Field $a.SC 'acceptanceCycles') -ge [int](Get-Field $a.Limits 'acceptanceCycles')) {
                    return New-Hold 'troppi collaudi respinti di fila' 'limite'
                }
                return New-Launch 'responsabile' 'collaudoRespinto' (Get-Field $acceptance 'text')
            }
            # il testo del modello (corpi di risposta, dati) non va nel commento di on-hold ne su Telegram
            'bloccato' { return New-Hold 'il collaudatore non riesce a provare: il suo resoconto e nel commento sulla card' 'sessione' }
            default { return New-Hold "il collaudatore ha chiuso con un esito che non conosco ('$outcome')" 'sessione' -Type 'esitoCollaudoSconosciuto' }
        }
    }
    if (Test-AcceptanceEnvironment $a.AreaEntry) {
        # D59: l'ambiente e quello della card, creato in Deploying to test: gli URL stanno nello stato
        $list = ConvertTo-AcceptanceUrlList (Get-Field $a.SC 'acceptanceUrl')
        $attachment = if ($list) { "Ambiente di collaudo della card:`n$list" } else {
            "Nello stato della card non ci sono gli indirizzi dell'ambiente di collaudo. Non provare a ricavarli: chiudi con ESITO=bloccato e scrivi che mancano gli indirizzi dell'ambiente di collaudo della card." }
        $launchAction = New-Launch 'collaudatore' 'collaudo' $attachment
        if (Test-CardClosing $a) { $launchAction['WorktreeClosing'] = $true }
        return $launchAction
    }
    $url = Get-Field $a.AreaEntry 'urlTest'
    # senza indirizzo il collaudatore si ferma: cercarlo nei file di configurazione del repo vuol dire leggere file che in
    # qualche repo hanno password
    $attachment = if ($url) { "Ambiente di Test: $url" } else {
        "Nella mappa non c'e l'indirizzo dell'ambiente di Test (urlTest) per questo repo. Non provare a ricavarlo: chiudi con ESITO=bloccato e scrivi che manca urlTest nella mappa." }
    $launchAction = New-Launch 'collaudatore' 'collaudo' $attachment
    # D52: il collaudatore della card di chiusura legge il codice del ramo della funzionalita in un worktree in sola lettura (detached): chi
    # esegue lo crea, o lo riporta a origin/<ramo> aggiornato, a ogni lancio (Update-WorktreeChiusura)
    if (Test-CardClosing $a) { $launchAction['WorktreeClosing'] = $true }
    $launchAction
}

# D52: la Feature passa Resolved quando la card di chiusura e unita in develop; DaChiudere dice a chi esegue di ricordarla nello stato
# della card (featureDaChiudere): quando la card sara Closed, la Feature si chiude anche lei. Idempotente: si riprova finche non e Resolved
# e ricordata (un errore di AggiornaFeature va solo nel log).
function Get-ResolvedFeatureAction($a) {
    $f = Get-Field $a.FeatureGroup 'Feature'
    $state = Get-Field $f 'State'
    # la Feature e gia Closed, o e Resolved e la card se la ricorda gia: niente. Resolved senza memoria (stato locale perso) si riscrive, e la ricorda.
    if ($state -ieq (Get-Field $a.States 'featureClosed')) { return }
    if ($state -ieq (Get-Field $a.States 'featureResolved') -and $null -ne (Get-Field $a.SC 'featureToClose')) { return }
    New-Action 'AggiornaFeature' @{ FeatureId = [int]$f.Id; State = 'featureResolved'; ToClose = $true }
}

# Ready to release: la PR e unita in develop e la card aspetta il rilascio in produzione, che resta a mano. Qui si toglie
# solo il worktree, a PR completata.
function Get-ActionsToRelease($a) {
    # D52: la card di chiusura non ha worktree da togliere. Se la Feature non e passata Resolved (AggiornaFeature e un di piu, un errore va
    # solo nel log) si riprova, ma solo a PR completata: una card spostata a mano qui senza il merge non risolve niente.
    if (Test-CardClosing $a) {
        if ($null -ne $a.Pr -and (Get-Field $a.Pr 'State') -eq 'completed') {
            # il worktree in sola lettura del collaudo si toglie qui; il ramo salvato resta, serve a leggere la PR
            if ($null -ne (Get-Field $a.SC 'folder')) { New-Action 'RimuoviWorktree' @{ Closing = $true } }
            Get-ResolvedFeatureAction $a
        }
        return
    }
    if ($null -ne $a.Pr -and (Get-Field $a.Pr 'State') -eq 'completed') {
        if ($null -ne (Get-Field $a.SC 'folder')) { return New-Action 'RimuoviWorktree' }
        return
    }
    # RimuoviWorktree ha gia fatto il suo lavoro (ramo e cartella azzerati dopo la PR completata): la card e rilasciata,
    # non c'e piu una PR da cercare e niente da fare
    if ($null -eq $a.Pr -and $null -ne (Get-Field $a.SC 'prId') -and -not (Get-Field $a.SC 'branch') -and -not (Get-Field $a.SC 'folder')) { return }
    if ($null -eq $a.Entry) { return }
    # PR non ancora completata (il completamento e in corso) e un task aggiunto nel frattempo: il ramo e ancora aperto
    if ($a.OpenTasks.Count -gt 0) { return Get-AddedTaskActions $a }
}

# D61: Ready to deploy (test): la PR e unita in develop e la card aspetta un deploy di develop in Test che contenga il suo commit di
# merge (lo lancia Titolare a mano; lo smistatore lo legge e basta, DeployDevelop dell'istantanea). Con quel deploy riuscito la card va
# in Ready to release. Intanto vale tutto quello che vale in Ready to release (worktree tolto, Feature risolta, task aggiunto). Un
# componente senza deploy in Test (niente pipelineDeploy) non ha un deploy da aspettare: va dritto in Ready to release. Una card della
# funzionalita non ha un merge suo in develop: segue la card di chiusura, come In feature branch.
function Get-ActionsFromDeployTest($a) {
    if (Test-FeatureGroupCard $a) {
        if ($null -ne (Get-Field $a.SC 'folder')) { New-Action 'RimuoviWorktree' }
        if ((Get-StateKey $a.States (Get-Field $a.FeatureGroup 'ClosingState')) -in 'readyToRelease', 'releasing', 'closed') {
            New-Action 'SpostaCard' @{ State = 'readyToRelease' }
        }
        return
    }
    $actions = @(Get-ActionsToRelease $a)
    # un task aggiunto prima del merge riporta la card indietro (Get-AzioniTaskAggiunto): non e il momento di avanzare
    if (@($actions | Where-Object { $_.Type -ne 'RimuoviWorktree' -and $_.Type -ne 'AggiornaFeature' }).Count -gt 0) { return $actions }
    $advance = -not (Get-Field $a.AreaEntry 'pipelineDeploy') -or [bool](Get-Field $a.DeployDevelop 'Content')
    if ($advance) { $actions += New-Action 'SpostaCard' @{ State = 'readyToRelease' } }
    $actions
}

# In feature branch (D52): la card della funzionalita ha la PR unita nel ramo della funzionalita e aspetta la card di chiusura. Si
# toglie il worktree; quando la card di chiusura e in Ready to release o oltre (il ramo e in develop) la card la segue. Un task
# aperto qui non riporta indietro la card, come fa Get-AzioniTaskAggiunto: il lavoro e gia nel ramo, e il lavoro nuovo va in una
# card nuova. Se ne avvisa una volta per ingresso nello stato.
function Get-ActionsInFeature($a) {
    # la card e della funzionalita (altrimenti Get-AzioniDelloStato e fermo prima); col worktree si toglie solo a PR completata
    if (Get-SourceBlock $a) { return }
    if ($null -ne (Get-Field $a.SC 'folder')) { New-Action 'RimuoviWorktree' }
    # D61: la card segue la chiusura: in Ready to deploy (test) finche la chiusura aspetta il deploy di develop, poi in Ready to release
    $closing = Get-StateKey $a.States (Get-Field $a.FeatureGroup 'ClosingState')
    if ($closing -eq 'readyToDeployTest') { New-Action 'SpostaCard' @{ State = 'readyToDeployTest' } }
    elseif ($closing -in 'readyToRelease', 'releasing', 'closed') { New-Action 'SpostaCard' @{ State = 'readyToRelease' } }
    # i task si leggono solo finche c'e il worktree: l'avviso vale solo in quel tratto
    if ($a.OpenTasks.Count -gt 0 -and $null -ne (Get-Field $a.SC 'folder')) {
        $key = "taskInFeature@$($a.EntryRevision)"
        if (@(Get-Field $a.SC 'notices') -notcontains $key) {
            New-Action 'Avvisa' @{ Who = 'titolare'; Key = $key
                Text = "C'e un task aperto su una card In feature branch: il suo lavoro e gia nel ramo della funzionalita, il lavoro nuovo va in una card nuova della funzionalita." }
        }
    }
}

# Ready to merge: il lavoro e rivisto e provato in Test (o la prova e stata saltata a mano). Si chiede il completamento della
# PR attiva sul ramo della card; la card passa in Ready to release solo quando la PR risulta completata (card 23: la PR in
# conflitto restava aperta e la card era gia in Ready to release, ferma in silenzio). Una PR in conflitto con develop torna
# a dev, che allinea il ramo: il merge cambia il codice, che rifa revisione e Test. Un completamento chiesto in questo
# ingresso nello stato che non e riuscito ferma la card con il motivo. Senza PR da completare non resta ferma in silenzio.
function Get-ActionsToMerge($a) {
    if ($null -eq $a.Entry) { return }
    # un task aggiunto prima del merge riporta la card In development: il lavoro nuovo non e rivisto ne provato
    if ($a.OpenTasks.Count -gt 0) { return Get-AddedTaskActions $a }
    $prState = if ($null -ne $a.Pr) { Get-Field $a.Pr 'State' } else { $null }
    $closing = Test-CardClosing $a
    # D52: la PR di una card della funzionalita e unita nel ramo della funzionalita, non in develop: la card aspetta In feature branch.
    # La card di chiusura, a PR completata, va in Ready to deploy (test) e la Feature passa Resolved. D61: unita in develop vuol dire
    # Ready to deploy (test), non piu Ready to release: in Ready to release la porta il deploy di develop in Test che la contiene.
    if ($prState -eq 'completed') {
        if ($closing) { New-Action 'SpostaCard' @{ State = 'readyToDeployTest' }; Get-ResolvedFeatureAction $a; return }
        return New-Action 'SpostaCard' @{ State = $(if (Test-FeatureGroupCard $a) { 'inFeatureBranch' } else { 'readyToDeployTest' }) }
    }
    if ($prState -eq 'active') {
        # D52: la card di chiusura non torna a dev (non ha worktree ne sviluppo): i conflitti con develop li risolve la Bug sorella
        # allinea-develop (creata da Get-AzioneBloccoChiusura, una volta), e una validazione rossa con errori di codice e la correzione del
        # responsabile: poi la card aspetta con il motivo, senza chiedere un completamento che non puo riuscire
        if ($closing) {
            $block = Get-ClosingCiBlock $a
            if ($block -and $block.Type -in 'conflittiFunzionalita', 'ciRossaFunzionalita') { return Get-ClosingBlockAction $a $block }
        }
        if ((Get-Field $a.Pr 'Validation') -eq 'conflitti') {
            New-Action 'RiportaIndietro' @{ State = 'inDevelopment'; Reason = "La PR e in conflitto con $(Get-CardDestination $a.SC): la card torna In development e dev allinea il ramo" }
            return New-Launch 'dev' 'conflitti'
        }
        # D47: le validazioni scadute si rilanciano qui, al merge, e non prima (in collaudo develop cambia ancora e
        # scadrebbero di nuovo). Si completa solo a validazione chiusa: con una in corso o scaduta ADO rifiuta il merge.
        switch (Get-Field $a.Pr 'Validation') {
            'scaduta' { return New-Action 'RilanciaScadute' }
            'inCorso' { return }
        }
        # D52: con il ramo della funzionalita in prova la PR non si completa (il motivo lo da Get-BloccoPartenza)
        if (Get-SourceBlock $a) { return }
        # D52: la card di chiusura unisce in develop solo cio che ha provato: il commit di testa della PR deve essere quello su cui e girato il
        # deploy. Diverso (una sorella e entrata dopo, o qualcuno ha spinto sul ramo): si rifa il giro dal deploy. Senza deploy (senza test) non
        # c'e un commit da confrontare.
        if ($closing -and -not (Test-NoTest $a)) {
            $tried = Get-Field $a.Run 'SourceVersion'
            $head = Get-Field $a.Pr 'LastCommit'
            if ([string]::IsNullOrWhiteSpace("$tried") -or [string]::IsNullOrWhiteSpace("$head") -or $tried -ne $head) {
                # un solo ritorno per ogni testa della PR: se e gia tornata per questa e il commit provato non coincide ancora, rifare il giro
                # non serve (il deploy parte da un'altra testa, o la PR e ferma): decide una persona
                if ("$head" -and (Get-Field $a.SC 'commitReturn') -eq "$head") {
                    return New-Hold "la card e gia tornata in Ready to develop per la testa $head della PR e il commit del deploy ($tried) non coincide ancora: guarda il ramo della funzionalita e il run del deploy" 'limite'
                }
                return New-Action 'RiportaIndietro' @{ Commit = $head; State = 'readyToDevelop'; Reason = 'Il ramo della funzionalita e cambiato dopo il deploy in Test (il commit della PR non e quello provato): la card torna in Ready to develop e si rifa il deploy' }
            }
        }
        $id = Get-Field $a.Pr 'Id'
        if ($null -ne $id -and (Get-Field $a.SC 'completePr') -eq "$id@$($a.EntryRevision)") {
            return New-Hold "il completamento della PR $id e stato chiesto ma la PR e ancora aperta (validazione: $(Get-Field $a.Pr 'Validation'))" 'limite' -Type 'prNonCompletata'
        }
        # il commit verificato (la testa della PR letta in questo giro): Azure DevOps rifiuta il completamento se nel frattempo e cambiata
        return New-Action 'CompletaPr' @{ Revision = $a.EntryRevision; Commit = (Get-Field $a.Pr 'LastCommit') }
    }
    New-Hold 'nessuna PR da completare sul ramo della card' 'limite'
}

# ---- il mentore (D46) -------------------------------------------------------------------------------------------

# Quando un superiore corregge un ruolo, il mentore ne ricava una lezione. Qui si decide solo se lanciarlo e con quali dati;
# il lancio e di Smistatore.ps1. Una correzione lancia il mentore una volta sola: StatoCard.mentoriFatti tiene le chiavi
# gia usate, e ogni chiave porta l'id che identifica la correzione (una sessione, un commento, una PR).
function New-MentorLaunch([string[]]$Roles, [string]$Corrector, [string]$Trigger, $Text, [string]$Key) {
    New-Action 'LanciaMentore' @{ Roles = @($Roles); Corrector = $Corrector; Trigger = $Trigger; Text = $Text; Key = $Key }
}

function Format-PersonComments($Comments) {
    $lines = @(@($Comments) | ForEach-Object { $author = Get-Field $_ 'Author'; "$(if ($author) { "${author}: " })$(Get-Field $_ 'Text')" })
    $lines -join "`n`n"
}

# Gli stati in cui un commento di persona e un intervento sul lavoro degli agenti: li gli agenti portano la card. Fuori:
# nuova e daChiarire (la persona risponde a domande di prodotto), inProvaUmana (lo copre l'innesco provaUmana), da
# daRilasciare in poi (nessun agente lavora piu la card). E il solo posto dove l'elenco e scritto.
$script:CorrectionStatesFromComment = 'readyToDevelop', 'inDevelopment', 'inReview', 'deployingToTest', 'automatedTest', 'readyToMerge'

# Il commento di persona che fa partire il mentore: la chiave e la stessa sia che la correzione l'abbia portata un on-hold
# tolto sia che l'abbia portata il commento da solo. Cosi l'on-hold tolto al giro N e il commento ancora non letto al
# giro N+1 hanno la stessa chiave e il mentore parte una volta.
function Get-PersonCommentKey($Person) {
    $last = ($Person | ForEach-Object { [int](Get-Field $_ 'Id') } | Measure-Object -Maximum).Maximum
    "commento@$last"
}

# I commenti del giro di prova fallito: di persona, scritti dopo l'ultima entrata in Human test, letti o no (il lancio del
# responsabile li ha gia consumati), piu l'ultimo commento del responsabile. Senza l'entrata nella storia non si sa da
# dove iniziare: tutti i commenti di persona.
function Get-HumanTestText($a) {
    $test = Get-Field $a.States 'humanTest'
    $featureGroupEntry = @($a.History | Where-Object { (Get-Field $_ 'To') -ieq $test -and [int](Get-Field $_ 'Revision') -lt $a.EntryRevision }) | Select-Object -Last 1
    $dal = if ($featureGroupEntry) { ConvertTo-DataUtc (Get-Field $featureGroupEntry 'When') } else { $null }
    $person = @($a.AllComments | Where-Object {
        if (-not (Test-PersonComment $_)) { return $false }
        $when = ConvertTo-DataUtc (Get-Field $_ 'When')
        $null -eq $dal -or $null -eq $when -or $when -ge $dal
    })
    $text = Format-PersonComments $person
    $lead = Get-LastRoleComment $a.AllComments 'responsabile'
    if ($lead) { $text = (@($text, "Ultimo commento del responsabile:`n$lead") | Where-Object { $_ }) -join "`n`n" }
    $text
}

# I commenti di persona non letti che contano per il mentore: quelli scritti dopo l'ingresso della card nello stato in cui
# e, come fa Get-TestoProvaUmana con la storia. Un commento non letto scritto prima non e una correzione di questo stato:
# una card presa in carico con ultimoCommento=0 ha tutta la sua storia non letta, e la risposta data in daChiarire resta non
# letta quando la card passa in pronto. Senza ingresso nella storia, o senza data, si tiene il commento.
function Get-StatePersonComments($a) {
    $dal = if ($a.Entry) { ConvertTo-DataUtc (Get-Field $a.Entry 'When') } else { $null }
    @($a.Comments | Where-Object {
            if (-not (Test-PersonComment $_)) { return $false }
            $when = ConvertTo-DataUtc (Get-Field $_ 'When')
            $null -eq $dal -or $null -eq $when -or $when -ge $dal
        })
}

# Le azioni del mentore per questo giro. $Azioni sono quelle gia decise (i lanci correttivi e gli spostamenti), $OnHoldTolto
# vale quando una persona ha tolto l'on-hold in questo giro (non il fatto del responsabile dopo la sua passata).
function Get-MentorActions($a, $Actions, [bool]$RemovedOnHold) {
    $done = @(Get-Field $a.SC 'doneMentors')
    $person = @(Get-StatePersonComments $a)
    $proposals = @()

    $launchAction = @($Actions | Where-Object { $_.Type -eq 'LanciaSessione' -and $_.Role -eq 'dev' })
    foreach ($l in $launchAction) {
        # Il responsabile corregge dev solo se lo sblocca (D40, D46): bloccato o al bivio. Quando riporta la card da
        # Automated test o Human test non e una correzione di dev da parte sua.
        if ($l.Reason -eq 'decisione' -and (Get-Field $a.LastByRole['responsabile'] 'reason') -in 'bloccato', 'bivio') {
            $proposals += New-MentorLaunch @('dev') 'responsabile' 'decisione' $l.Attachment "decisione@$(Get-Field $a.LastByRole['responsabile'] 'id')"
        }
        elseif ($l.Reason -eq 'rilievi') {
            $proposals += New-MentorLaunch @('dev') 'reviewer' 'rilievi' $l.Attachment "rilievi@$(Get-Field $a.LastByRole['reviewer'] 'id')"
        }
    }

    # Un innesco solo, guidato dal commento di persona: un on-hold tolto senza commento non insegna niente (deploy
    # sistemato, chiusure D39) e non lancia.
    if ($person.Count -gt 0 -and $a.Key -in $script:CorrectionStatesFromComment) {
        $key = Get-PersonCommentKey $person
        if ($RemovedOnHold) {
            # corregge chi si era fermato; senza una sessione alle spalle e il responsabile
            $role = if ($a.LastRole) { $a.LastRole } else { 'responsabile' }
            $proposals += New-MentorLaunch @($role) 'persona' 'onHoldTolto' (Format-PersonComments $person) $key
        }
        else {
            $proposals += New-MentorLaunch @('responsabile') 'persona' 'commento' (Format-PersonComments $person) $key
        }
    }

    if ($a.Key -eq 'inDevelopment' -and $null -ne $a.Entry -and (Get-StateKey $a.States (Get-Field $a.Entry 'From')) -eq 'humanTest') {
        $proposals += New-MentorLaunch @('collaudatore', 'reviewer') 'persona' 'provaUmana' (Get-HumanTestText $a) "provaUmana@$($a.EntryRevision)"
    }

    # la PR unita di un Bug: e li che il diff (e il blame) mostrano dove il difetto e passato
    $prId = Get-Field $a.Pr 'Id'
    if ((Get-Field $a.Card 'Type') -eq 'Bug' -and $null -ne $prId -and @($Actions | Where-Object { $_.Type -eq 'SpostaCard' -and $_.State -in 'readyToDeployTest', 'readyToRelease' }).Count -gt 0) {
        $text = "$(Get-Field $a.Card 'Title')`n`n$(Get-Field $a.Card 'Description')`n`nPR $prId"
        $proposals += New-MentorLaunch @('dev', 'collaudatore', 'reviewer') 'bug' 'bug' $text "bug@$prId"
    }

    @($proposals | Where-Object { $done -notcontains $_.Key })
}

# ---- il punto d'ingresso -----------------------------------------------------------------------------------------

# Una card oltre Ready to develop senza stato locale (ne ramo, ne cartella, ne PR salvata) e stata presa in carico da
# un altro PC, o non e mai partita da qui: prima si ricrea il worktree dal ramo della card su origin (spec, sezione 19).
# Una card rilasciata ha la PR salvata e non si riprende.
# Vergine vuol dire nessuna traccia locale: ne ramo, ne cartella, ne PR, ne una sessione mai lanciata da qui. Una card
# rilasciata qui (worktree tolto dopo il merge) ha la sua storia di sessioni e non si riprende.
function Test-ToPickUp($a) {
    $target = Get-Field $a.SC 'lastSession'
    $sessions = if ($null -eq $target) { 0 } elseif ($target -is [System.Collections.IDictionary]) { $target.Count } else { @($target.PSObject.Properties).Count }
    # D52: la card di chiusura non ha mai un worktree da ricreare: il suo ramo lo imposta ImpostaRamoChiusura
    -not (Test-CardClosing $a) -and $a.Key -in (Get-StatesWithBranch) -and -not (Get-Field $a.SC 'branch') -and
        -not (Get-Field $a.SC 'folder') -and $null -eq (Get-Field $a.SC 'prId') -and -not $a.LastRole -and $sessions -eq 0
}

# Una sessione avviata sulla card dall'altro smistatore meno di silenzioMinuti fa potrebbe essere ancora viva (il suo PC
# acceso): prendere in carico adesso vorrebbe dire due sessioni sullo stesso ramo. Si aspetta. Il commento d'avvio e
# l'unica traccia che un altro PC lascia sulla card.
function Test-RecentForeignSession($a) {
    $time = ConvertTo-DataUtc (Get-Field $a.Context 'Now')
    $limit = Get-Field $a.Limits 'silenceMinutes'
    if ($null -eq $time -or $null -eq $limit) { return $false }
    $starts = @($a.Comments | Where-Object { "$(Get-Field $_ 'Text')" -match "^$script:CommentPrefix\[smistatore\] Sessione \S+ (avviata|ripresa)" })
    foreach ($c in $starts) {
        $when = ConvertTo-DataUtc (Get-Field $c 'When')
        if ($null -ne $when -and ($time - $when).TotalMinutes -lt [double]$limit) { return $true }
    }
    $false
}

function Get-StateActions($a) {
    # D52: la funzionalita non c'e piu: nessuna regola sa dove portare la card, e il motivo (Get-BloccoPartenza) lo dice a una persona
    if ((Get-CardPath $a) -eq 'perduta') { return }
    if (Test-ToPickUp $a) {
        if (Test-RecentForeignSession $a) { return }
        # D52: una card della funzionalita si riprende dal ramo della funzionalita (Base, vuota se su origin non c'e): chi esegue ne salva
        # la destinazione, perche la sua PR non finisca su develop. In feature branch non si ricrea il worktree: AdottaCard salva solo il prId.
        if (Test-FeatureGroupCard $a) { return New-Action 'AdottaCard' @{ Base = (Get-Field $a.FeatureGroup 'Branch') } }
        return New-Action 'AdottaCard'
    }
    if (Test-CardClosing $a) {
        # D52, gruppo 5: la correzione che il responsabile ha scritto diventa una Bug figlia della Feature, da sola in questo giro. Il giro
        # dopo la Bug e una sorella non unita, e la regola qui sotto riporta la card in Ready to develop: la correzione la prende prima
        # di tutto, anche prima dell'attesa che la card avrebbe scritto per il collaudo respinto.
        $correction = Get-PendingCorrection $a
        if ($correction) {
            return New-Action 'CreaCorrezione' @{ Key = [string]$correction.Id; Kind = [string]$correction.Type; Title = [string]$correction.Title
                Description = [string]$correction.Description; FeatureId = [int]$a.FeatureGroup.Feature.Id; Closing = [int]$a.Id }
        }
        $header = $a.Key -in (Get-StatesInTest) -or $a.Key -eq 'readyToMerge'
        # D52, il ritorno indietro: una sorella non ancora unita cambierebbe il ramo sotto il collaudo (o dopo, sotto il merge): la card
        # torna in Ready to develop e rifa il giro dal deploy. In on-hold Get-Decisione non arriva qui: ci riesce al primo giro senza.
        if ($header) {
            $siblings = @(Get-UnmergedSiblings $a)
            if ($siblings.Count -gt 0) {
                return New-Action 'RiportaIndietro' @{ State = 'readyToDevelop'; Reason = "La sorella $((@($siblings | ForEach-Object { "#$($_.Id)" })) -join ', ') non e ancora unita nel ramo della funzionalita: il ramo cambierebbe sotto il collaudo, la card di chiusura torna in Ready to develop e aspetta" }
            }
        }
        # D52: in Ready to release senza stato locale il ramo della funzionalita non c'e piu (lo cancella il merge): il ramo e la PR si
        # prendono dalla PR collegata alla card, cosi la Feature passa Resolved e nasce featureDaChiudere anche dopo una presa in carico.
        if ($a.Key -in 'readyToDeployTest', 'readyToRelease' -and -not (Get-Field $a.SC 'branch')) { return New-Action 'ImpostaRamoChiusura' @{ Branch = $null; FromLinkedPr = $true } }
        # D52: senza ramo salvato (card mai passata da qui, o presa in carico da un altro PC) la chiusura lo prende dalla funzionalita; non ha un
        # worktree da creare. In Ready to develop prima le sorelle: finche aspetta non serve.
        if (($header -or $a.Key -eq 'readyToDevelop') -and -not (Get-Field $a.SC 'branch') -and -not ($a.Key -eq 'readyToDevelop' -and (Get-SourceBlock $a))) {
            $branch = Get-Field $a.FeatureGroup 'Branch'
            if (-not $branch) { return New-Hold 'il ramo della funzionalita non c e su origin: la card di chiusura non sa quale ramo provare' 'limite' }
            return New-Action 'ImpostaRamoChiusura' @{ Branch = [string]$branch }
        }
    }
    switch ($a.Key) {
        'new' { Get-NewActions $a }
        'needsClarification' { Get-ActionsToClarify $a }
        'readyToDevelop' { Get-ReadyActions $a }
        'inDevelopment' { Get-ActionsInDevelopment $a }
        'inReview' { Get-ActionsInReview $a }
        'deployingToTest' { Get-ActionsInDeployTest $a }
        'automatedTest' { Get-ActionsInAcceptance $a }
        'humanTest' { Get-ActionsInHumanTest $a }
        'readyToMerge' { Get-ActionsToMerge $a }
        'inFeatureBranch' { Get-ActionsInFeature $a }
        'readyToDeployTest' { Get-ActionsFromDeployTest $a }
        'readyToRelease' { Get-ActionsToRelease $a }
        default { }   # bozza, inRilascio, chiusa, rimossa: niente da fare
    }
}

# Vero se la card e entrata nello stato in cui si trova dopo la fine (o l'inizio) dell'ultima sessione: lo stato l'ha
# cambiato qualcun altro mentre la card era ferma.
function Test-StateChangedAfterSession($Snapshot, $SC) {
    $role = Get-Field $SC 'lastRole'
    if (-not $role) { return $false }
    $s = Get-Field (Get-Field $SC 'lastSession') $role
    $when = ConvertTo-DataUtc $(if (Get-Field $s 'end') { Get-Field $s 'end' } else { Get-Field $s 'start' })
    if ($null -eq $when) { return $false }
    $state = Get-Field (Get-Field $Snapshot 'Card') 'State'
    $history = @(@(Get-Field $Snapshot 'History') | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Revision') })
    $entry = @($history | Where-Object { (Get-Field $_ 'To') -ieq $state }) | Select-Object -Last 1
    if ($null -eq $entry) { return $false }
    $featureGroupEntry = ConvertTo-DataUtc (Get-Field $entry 'When')
    $null -ne $featureGroupEntry -and $featureGroupEntry -gt $when
}

function New-Environment($Snapshot, $Context, $SC) {
    $card = Get-Field $Snapshot 'Card'
    $states = Get-Field $Context 'States'
    $history = @(@(Get-Field $Snapshot 'History') | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Revision') })
    $state = Get-Field $card 'State'
    $entry = @($history | Where-Object { (Get-Field $_ 'To') -ieq $state }) | Select-Object -Last 1
    $target = Get-Field $SC 'lastSession'
    $byRole = @{}
    if ($target) {
        $keys = if ($target -is [System.Collections.IDictionary]) { @($target.Keys) } else { @($target.PSObject.Properties.Name) }
        foreach ($k in $keys) { $byRole[$k] = Get-Field $target $k }
    }
    $role = Get-Field $SC 'lastRole'
    $closed = @((Get-Field $states 'taskClosed'), (Get-Field $states 'taskRemoved')) | Where-Object { $_ }
    $openTasks = @(@(Get-Field $Snapshot 'Task') | Where-Object { $null -ne $_ -and (Get-Field $_ 'State') -notin $closed } | Sort-Object { [int](Get-Field $_ 'Id') })
    @{
        Context = $Context; States = $states; Limits = Get-Field $Context 'Limits'; Card = $card
        Id = [int](Get-Field $card 'Id'); Tag = @(Get-Field $card 'Tag')
        Key = Get-StateKey $states $state
        Comments = @(@(Get-Field $Snapshot 'Comments') | Where-Object { $null -ne $_ })
        Pr = Get-Field $Snapshot 'Pr'; Run = Get-Field $Snapshot 'Run'; DeployDevelop = Get-Field $Snapshot 'DeployDevelop'
        SC = $SC; AreaEntry = Get-Field $Snapshot 'AreaEntry'
        OwnRevisions = @(@(Get-Field $Snapshot 'OwnRevisions') | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
        History = $history; AllComments = @(@(Get-Field $Snapshot 'AllComments') | Where-Object { $null -ne $_ })
        Entry = $entry
        EntryRevision = if ($entry) { [int](Get-Field $entry 'Revision') } else { [int](Get-Field $card 'Revision') }
        LastRole = $role; LastByRole = $byRole
        Latest = if ($role) { $byRole[$role] } else { $null }
        OpenTasks = $openTasks
        Predecessors = @(@(Get-Field $Snapshot 'Predecessors') | Where-Object { $null -ne $_ })
        Deploy = Get-Field $Snapshot 'Deploy'
        FeatureGroup = Get-Field $Snapshot 'FeatureGroup'
        BuildErrors = Get-Field $Snapshot 'BuildErrors'
        OutsideScope = Get-Field $Snapshot 'OutsideScope'
    }
}

# D51: il testo con cui una sessione e finita sul limite di token, come lo scrive claude ("You've hit your 5-hour limit").
# Serve alle card ferme da prima di D51, che non hanno altro segno: errore vero, nessun causaAttesa (Close-Sessione lo scrive
# a ogni on-hold di oggi) e questo testo. Condivisa con Get-IstantaneaCard, che legge il reset dal jsonl solo se vale.
function Test-OnHoldForLimit($Sc) {
    if ((Get-Field $Sc 'onHoldFor') -ne 'sessione' -or (Get-Field $Sc 'holdCause')) { return $false }
    $role = Get-Field $Sc 'lastRole'
    if (-not $role) { return $false }
    $u = Get-Field (Get-Field $Sc 'lastSession') $role
    $null -ne $u -and (Get-Field $u 'error') -eq $true -and "$(Get-Field $u 'text')" -match '(?is)hit your.*limit'
}

# D51: un on-hold che lo smistatore toglie da solo. Funzione pura: $null se la card resta in on-hold, altrimenti
# @{ Causa; Per } con il testo per il commento e il nuovo inAttesaPer. Solo due casi (il terzo di D51, silenzio o morta, alla prima volta non ha l'on-hold: lo gestisce Close-Sessione), ognuno con un dato che dice che la
# causa non c'e piu; il deploy, i fermi di D39, le sessioni fallite con un result e ogni altra attesa non si toccano mai.
function Get-ReleasedHold {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context)
    $sc = Get-Field $Snapshot 'CardState'
    $target = Get-Field $sc 'onHoldFor'
    $now = ConvertTo-DataUtc (Get-Field $Context 'Now')
    if ($target -eq 'sessione') {
        # limite di token di prima di D51: il reset si legge dal jsonl (Istantanea.LimiteUltimaSessione)
        if (Test-OnHoldForLimit $sc) {
            $limit = Get-Field $Snapshot 'LastSessionLimit'
            $reset = ConvertTo-DataUtc (Get-Field $limit 'Reset')
            if ($null -eq $reset -or $null -eq $now) { return $null }
            $margin = [double](Get-Field (Get-Field $Context 'Limits') 'quotaMarginMinutes')
            if ($reset.AddMinutes($margin) -gt $now) { return $null }
            return @{ Cause = "il limite di token e passato (reset alle $($reset.ToLocalTime().ToString('HH:mm')))"; Target = 'quota' }
        }
        return $null
    }
    if ($target -eq 'limite') {
        # validazioni rosse (troppe di fila, o il secondo rilancio di D38) e ora la validazione della PR e verde
        # Solo se l'on-hold e nato dalle rosse: i giri di revisione o di collaudo al limite non si sciolgono con la validazione
        # verde. Il secondo rilancio e vero solo se l'ultima sessione di dev ha chiesto il rilancio (D38).
        $limits = Get-Field $Context 'Limits'
        $failuresLimit = Get-Field $limits 'consecutiveFailures'; $reviewLimit = Get-Field $limits 'reviewCycles'; $acceptanceLimit = Get-Field $limits 'acceptanceCycles'
        if ($null -eq $reviewLimit -or $null -eq $acceptanceLimit) { return $null }
        if ([int](Get-Field $sc 'reviewCycles') -ge [int]$reviewLimit -or [int](Get-Field $sc 'acceptanceCycles') -ge [int]$acceptanceLimit) { return $null }
        $dev = Get-Field (Get-Field $sc 'lastSession') 'dev'
        $forFailures = ($null -ne $failuresLimit -and [int](Get-Field $sc 'consecutiveFailures') -ge [int]$failuresLimit) -or
            ([int](Get-Field $sc 'retries') -ge 1 -and (Get-Field $dev 'outcome') -eq 'rilancia')
        if ($forFailures -and (Get-Field (Get-Field $Snapshot 'Pr') 'Validation') -eq 'verde') {
            return @{ Cause = 'la validazione della PR ora e verde'; Target = 'limite' }
        }
    }
    $null
}

# Cosa fare di una card e, se non parte, perche. Azioni sono quelle di Get-Azioni. Motivo e null se la card parte, se la
# sessione e gia in corso o se aspetta soltanto un evento (PR, build, revisione); altrimenti un blocco con Tipo:
#   onHold (InAttesaPer), predecessori (Predecessori), limiteRepo (Repo, Limite, Card),
#   limiteTest (Componente, Limite, Card), limiteAmbienti (Limite, Card: D59), limiteSessioni (Attive, Limite, Card),
#   quota (Fino, Causa 'limite' = pausa dopo il limite di token, 'riserva' = riserva settimanale per Titolare; Uso e la
#   utilization di seven_day letta). La quota e una sola per tutti i ruoli: blocca ogni lancio, su ogni card (D51).
# Tutti, tranne onHold, portano anche Ruolo: il ruolo a cui andra la card quando il blocco cade (null se nessun agente).
# Contesto.ConSessione: gli id delle card che hanno una sessione aperta (SessioniAttive ne e il numero).
# Una card in on-hold esce con il motivo onHold, tranne i tre casi di Get-AttesaSciolta (D51): l'azione e TogliAttesa
# (Causa, Per), senza motivo; al giro dopo il tag non c'e piu e la card riparte dalla strada di sempre.
# D59: l'ambiente Docker di collaudo di una card che non e piu in uno stato di Test (qualunque altro stato, card chiusa o rimossa) si butta,
# prima di tutto il resto e anche se la card e in on-hold, ha una sessione o ha perso il tag: l'ambiente occupa un posto e porte.
function Get-ThrowEnvironmentAction($Snapshot, $Context) {
    $sc = Get-Field $Snapshot 'CardState'
    if ($null -eq (Get-Field $sc 'acceptanceProject') -and $null -eq (Get-Field $sc 'acceptanceSlot')) { return $null }
    $key = Get-StateKey (Get-Field $Context 'States') (Get-Field (Get-Field $Snapshot 'Card') 'State')
    if ($null -eq $key -or $key -in (Get-StatesInTest)) { return $null }
    New-Action 'ButtaAmbienteCollaudo'
}

function Get-Decision {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context)
    $d = Get-CardDecision -Snapshot $Snapshot -Context $Context
    $throw = Get-ThrowEnvironmentAction $Snapshot $Context
    if ($throw) { $d.Actions = @($throw) + @($d.Actions) }
    $d
}

function Get-CardDecision {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context)

    $card = Get-Field $Snapshot 'Card'
    $states = Get-Field $Context 'States'
    $sc = Get-Field $Snapshot 'CardState'
    $tag = @(Get-Field $card 'Tag')
    $nothing = @{ Actions = @(); Reason = $null }

    if ($tag -notcontains (Get-Field $states 'tagAgents')) { return $nothing }
    if ($tag -contains (Get-Field $states 'tagOnHold')) {
        # D51: tre on-hold si tolgono da soli, solo se un dato dice che la causa non c'e piu. Senza quel dato resta on-hold.
        $dissolved = Get-ReleasedHold -Snapshot $Snapshot -Context $Context
        if ($dissolved) { return @{ Actions = @(New-Action 'TogliAttesa' @{ Cause = $dissolved.Cause; Target = $dissolved.Target }); Reason = $null } }
        return @{ Actions = @(); Reason = @{ Type = 'onHold'; OnHoldFor = Get-Field $sc 'onHoldFor' } }
    }
    if ($null -ne (Get-Field $sc 'session')) { return $nothing }
    # D60: una card in pausa (tag sulla card o sulla sua Feature) e una card nuova senza Feature restano ferme. La sessione in corso
    # finisce (la chiude il passo 2 dello smistatore), ma non ne parte un'altra e la card non si sposta.
    $stops = Get-PriorityStop $card $Context
    if ($stops) { return @{ Actions = @(); Reason = $stops } }
    # D52: la funzionalita della card non si e letta. Non e una card isolata (partirebbe dal ramo sbagliato): non fa niente finche
    # una lettura non riesce, e il motivo dice perche.
    $featureGroupError = Get-Field (Get-Field $Snapshot 'FeatureGroup') 'Error'
    if ($featureGroupError) { return @{ Actions = @(); Reason = @{ Type = 'funzionalitaIllegibile'; Role = $null; Error = [string]$featureGroupError } } }

    $a = $null
    $reset = $false
    $hold = Get-Field $sc 'onHoldFor'
    # la persona che toglie il tag e il solo caso da ricordare qui: sotto $attesa puo diventare quella del responsabile.
    # Non lo e' un on-hold tolto dallo smistatore (D51, attesaToltaDaSmistatore) ne' la ripresa dopo la pausa di quota: non
    # sono una persona, e il mentore (D46) non deve imparare da loro.
    $fromDispatcher = [bool](Get-Field $sc 'removedHoldByDispatcher')
    $removedOnHold = $null -ne $hold -and $hold -ne 'quota' -and -not $fromDispatcher
    # Una persona ha tolto l'on-hold: il tag non c'e piu e inAttesaPer dice come ripartire. E l'unico punto in cui l'elenco
    # delle passate fatte si svuota (D42): da qui ogni tipo di attesa ha di nuovo la sua passata. Il fatto del responsabile
    # sotto cambia $attesa ma non e una persona.
    # 'quota' non e una persona (D51): la sessione si riprende da sola dopo la pausa e le passate fatte restano.
    # Nemmeno quando l'on-hold lo ha tolto lo smistatore (D51, attesaToltaDaSmistatore): non e stata una persona. Quando e una
    # persona, AzzeraPassateAttesa azzera anche ripreseAutomatiche (il contatore delle riprese automatiche di Close-Sessione),
    # per questo scatta anche con le passate vuote se il contatore e acceso.
    $resetPasses = $null -ne $hold -and $hold -ne 'quota' -and -not $fromDispatcher -and
        (@(@(Get-Field $sc 'donePasses') | Where-Object { $null -ne $_ }).Count -gt 0 -or [int](Get-Field $sc 'automaticResumes') -gt 0)
    $afterPass = $false
    # Il responsabile ha finito la passata prima di un on-hold (D42, motivo 'attesa'): cosa succede dipende dal suo esito.
    # Non se la sua sessione e stata fermata da Close-Sessione (D39, silenzio, errore, comandi negati) e la persona ha tolto
    # il tag: allora, come per ogni inAttesaPer 'sessione', si riprende lui, e la ripresa chiude la passata quando finisce.
    $closing = $null
    $examination = Get-Field $sc 'holdUnderConsideration'
    if ($null -ne $examination -and $hold -ne 'sessione' -and (Get-Field $sc 'lastRole') -eq 'responsabile') {
        $lead = Get-Field (Get-Field $sc 'lastSession') 'responsabile'
        $leadOutcome = "$(Get-Field $lead 'outcome')"
        if ((Test-Finished $lead) -and (Get-Field $lead 'reason') -eq 'attesa' -and -not [string]::IsNullOrWhiteSpace($leadOutcome)) {
            $roleBefore = Get-Field $examination 'role'
            $closing = New-Action 'ChiudiPassataAttesa' @{ Role = $roleBefore }
            $reasonBefore = "$(Get-Field $examination 'reason')"
            $perPrima = Get-Field $examination 'target'
            # Le transizioni del responsabile verso daChiarire valgono solo da nuova e inSviluppo (config/ruoli.json): fuori
            # da li le sue domande non spostano la card, e senza on-hold resterebbe ferma in silenzio.
            if ($leadOutcome -eq 'domande' -and (Get-StateKey $states (Get-Field $card 'State')) -ne 'needsClarification') { $leadOutcome = 'domandeFuori' }
            switch ($leadOutcome) {
                'fatto' {
                    # Si fa come se Titolare avesse tolto l'on-hold con quell'inAttesaPer, con l'ultimo ruolo di prima della passata.
                    $hold = $perPrima
                    $afterPass = $true
                    $copy = [hashtable]::new($sc)
                    $copy['lastRole'] = $roleBefore
                    $sc = $copy
                }
                # le domande le ha scritte lui e la card e in daChiarire: la persona risponde li, nessun on-hold
                'domande' { return @{ Actions = @($closing); Reason = $null } }
                'domandeFuori' {
                    $stopped = New-Hold "$reasonBefore (il responsabile ha domande per te: sono nel commento sulla card)" $perPrima
                    return @{ Actions = @($closing, $stopped); Reason = $null }
                }
                # bloccato (o un esito che non conosco): serve una persona, con il motivo di prima e la diagnosi sulla card
                default {
                    $stopped = New-Hold "$reasonBefore (il responsabile ha guardato: la sua diagnosi e nel commento sulla card)" $perPrima
                    return @{ Actions = @($closing, $stopped); Reason = $null }
                }
            }
        }
    }
    # Se mentre era in on-hold qualcuno ha spostato la card in un altro stato, la sessione rimasta a meta non c'entra piu
    # (card 10: portata a mano in Ready to merge, lo smistatore aveva ripreso il collaudatore). Si decide dallo stato
    # nuovo, come dopo un on-hold per limite.
    if ($hold -in 'sessione', 'quota' -and (Test-StateChangedAfterSession $Snapshot $sc)) { $hold = 'limite' }
    if ($hold -in 'sessione', 'quota') {
        # il tag di attesa e stato tolto: si riprende la sessione che era rimasta a meta
        $role = Get-Field $sc 'lastRole'
        if (-not $role) { return $nothing }
        # la sessione ripresa resta sul suo task, se ne aveva uno
        $task = Get-Field (Get-Field (Get-Field $sc 'lastSession') $role) 'task'
        $launchAction = New-Launch $role 'ripresa' $null $true $task
        # la ripresa del collaudatore della card di chiusura legge il worktree in sola lettura, riportato al ramo aggiornato come al primo lancio
        if ($role -eq 'collaudatore' -and (Get-Field (Get-Field $Snapshot 'FeatureGroup') 'IsClosing')) { $launchAction['WorktreeClosing'] = $true }
        # la ripresa segue il fatto del responsabile, non un tag tolto da una persona: il messaggio della sessione lo dice
        if ($afterPass) { $launchAction['AfterPass'] = $true }
        # dopo la pausa per il limite di token (D51) non c'e stato un on-hold: il messaggio dice che si era fermata per quello
        if ($hold -eq 'quota') { $launchAction['DopoQuota'] = $true }
        # la sessione l'ha chiusa lo smistatore (silenzio o processo morto, D51) e riprende da sola, senza on-hold
        elseif ($hold -eq 'sessione' -and $fromDispatcher) { $launchAction['AfterAutomaticResume'] = $true }
        $actions = @($launchAction)
    }
    else {
        $resetDeploy = $false
        if ($hold -in 'limite', 'deploy') {
            # contatori a zero, poi si decide come se non fossero mai stati raggiunti
            $copy = [hashtable]::new($sc)
            $fields = Get-CounterFields
            foreach ($k in $fields.Keys) { $copy[$k] = $fields[$k] }
            # D52, gruppo 5: la persona ha tolto un on-hold. Per la CI rossa della validazione non si rilancia il responsabile sulla stessa build:
            # si rilancia la validazione (Get-AzioneBloccoChiusura), come per il deploy si rifa il deploy.
            $copy['retryCiFailure'] = $true
            # la persona e intervenuta: si decide gia con l'elenco delle passate vuoto
            if ($resetPasses) { $copy['donePasses'] = @() }
            # Dopo un deploy fallito chi toglie il tag ha sistemato la causa: si dimentica il run, cosi si riaccoda il deploy.
            # Conta il run fallito e non solo inAttesaPer: le card messe in on-hold prima di 'deploy' hanno 'limite'.
            $run = Get-Field $Snapshot 'Run'
            if ((Test-SavedRun $sc) -and $null -ne $run -and (Get-Field $run 'State') -eq 'completed' -and (Get-Field $run 'Outcome') -ne 'succeeded') {
                $copy['runId'] = $null; $copy['runAfterRevision'] = $null
                $resetDeploy = $true
            }
            $sc = $copy
            $reset = $true
        }
        $a = New-Environment $Snapshot $Context $sc
        if ($null -eq $a.Key) { return $nothing }
        $actions = @()
        if ($a.LastRole -and (Test-Finished $a.Latest) -and [string]::IsNullOrWhiteSpace("$(Get-Field $a.Latest 'outcome')")) {
            $actions = @(New-Hold "La sessione di $($a.LastRole) e finita senza riga ESITO" 'sessione' -Type 'senzaEsito')
        }
        else {
            $actions = @(Get-StateActions $a)
            if ($actions.Count -eq 0 -and (Test-LeadWithoutFollow $a)) {
                $actions = @(New-Hold 'il responsabile ha finito ma nessuna regola sa come proseguire: leggi il suo commento' 'sessione')
            }
        }
        $actions = @(Convert-HoldsByLead $a $actions)
        if ($resetDeploy) { $actions = @(New-Action 'AzzeraDeploy') + $actions }
        # D52, gruppo 5: la CI della card di chiusura e tornata verde: i giri del responsabile per la CI rossa ripartono da zero
        if ($null -ne $a -and (Test-CardClosing $a) -and [int](Get-Field $a.SC 'consecutiveCiFailures') -gt 0 -and (Test-ClosingCiGreen $a)) { $actions = @(New-Action 'AzzeraCiRosse') + $actions }
        if ($reset) { $actions = @(New-Action 'AzzeraContatori') + $actions }
    }

    if ($closing) { $actions = @($closing) + $actions }
    if ($resetPasses) { $actions = @(New-Action 'AzzeraPassateAttesa') + $actions }

    # al limite di sessioni attive non parte niente, nemmeno gli spostamenti legati al lancio: al giro dopo si riprova
    $limit = [int](Get-Field (Get-Field $Context 'Limits') 'activeSessions')
    $activeSessions = [int](Get-Field $Context 'ActiveSessions')
    $launches = @($actions | Where-Object { $_.Type -eq 'LanciaSessione' })
    if ($launches.Count -gt 0 -and $activeSessions -ge $limit) {
        # Ruolo: quello del primo lancio fermato, perche le azioni qui si scartano e la vista non lo saprebbe piu
        return @{ Actions = @(); Reason = @{ Type = 'limiteSessioni'; Role = $launches[0].Role; Active = $activeSessions; Limit = $limit; Card = @(@(Get-Field $Context 'WithSession') | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ }) } }
    }
    # D51: la quota e una sola per tutti i ruoli. In pausa dopo il limite, o oltre la riserva settimanale, non parte
    # nessuna sessione nuova (quelle avviate finiscono); una resetsAt gia passata non blocca.
    if ($launches.Count -gt 0) {
        $block = Get-QuotaBlock $Context
        if ($block) { $block['Role'] = $launches[0].Role; return @{ Actions = @(); Reason = $block } }
    }
    # Il mentore parte dopo il limite: se il limite ferma il lancio correttivo, non parte neanche lui, e riparte al giro dopo
    # insieme al lancio. Non fa parte del lavoro della card: non conta nel limite e non cambia il motivo di un blocco.
    $environment = if ($null -ne $a) { $a } else { New-Environment $Snapshot $Context $sc }
    if ($null -ne $environment.Key) { $actions = @($actions) + @(Get-MentorActions $environment $actions ($removedOnHold -and -not $afterPass)) }
    # Senza azioni vere (AzzeraContatori da solo non e un lavoro) il blocco di partenza, se c'e, e il motivo.
    $reason = $null
    if ($null -ne $a -and @($actions | Where-Object { $_.Type -notin 'AzzeraContatori', 'AzzeraCiRosse', 'ChiudiPassataAttesa', 'AzzeraPassateAttesa', 'LanciaMentore' }).Count -eq 0) {
        $reason = Get-SourceBlock $a
        if (-not $reason) { $reason = Get-ClosingBlockInDraft $a }
    }
    @{ Actions = $actions; Reason = $reason }
}

# Integrazione di D51 (2026-11-24): la soglia e il bypass che valgono adesso. Un posto solo: lo smistatore, la vista e il supervisore
# passano da qui (Get-BloccoQuota e Get-RiepilogoQuota). $Override e il contenuto di soglia-quota.json (Get-SogliaQuota). Vale solo se
# e leggibile, ha un `fino` nel futuro e una soglia assente (null) o dentro il range; altrimenti si ignora per intero e vale
# limiti.json. `Override` dice perche: nessuno, valido, scaduto, illeggibile, fuoriRange (la vista lo mostra).
# Il range della soglia e questo e basta: la vista lo riceve da Get-RiepilogoQuota (SogliaMin, SogliaMax).
$script:MinQuotaThreshold = 0.05
$script:MaxQuotaThreshold = 0.95

function Get-EffectiveQuotaThreshold($Limits, $Override, $Now) {
    $base = Get-Field $Limits 'weeklyQuotaThreshold'
    $r = @{ Threshold = $(if ($null -ne $base) { [double]$base } else { $null }); IgnoreReserve = $false; DaOverride = $false; Fino = $null; Override = 'nessuno' }
    if ($null -eq $Override -or ($Override -is [System.Collections.IDictionary] -and $Override.Count -eq 0)) { return $r }
    if ($null -ne (Get-Field $Override 'error')) { $r.Override = 'illeggibile'; return $r }
    $fino = ConvertTo-DataUtc (Get-Field $Override 'fino')
    $s = Get-Field $Override 'threshold'
    $threshold = $null
    if ($null -eq $fino) { $r.Override = 'illeggibile'; return $r }
    if ($null -ne $s) {
        if ($s -isnot [double] -and $s -isnot [int] -and $s -isnot [long] -and $s -isnot [decimal]) { $r.Override = 'illeggibile'; return $r }
        $threshold = [double]$s
        if ([double]::IsNaN($threshold) -or $threshold -lt $script:MinQuotaThreshold -or $threshold -gt $script:MaxQuotaThreshold) { $r.Override = 'fuoriRange'; return $r }
    }
    $ignore = Get-Field $Override 'ignoreReserve'
    if ($null -ne $ignore -and $ignore -isnot [bool]) { $r.Override = 'illeggibile'; return $r }
    $now = ConvertTo-DataUtc $Now
    if ($null -eq $now -or $now -ge $fino) { $r.Override = 'scaduto'; return $r }
    $r.Override = 'valido'; $r.Fino = $fino.ToString('o'); $r.IgnoreReserve = [bool]$ignore
    if ($null -ne $threshold) { $r.Threshold = $threshold; $r.DaOverride = $true }
    $r
}

# D60: la soglia sulla finestra di 5 ore che vale adesso. L'override della vista (soglia5Ore, valido fino a fino5Ore, il reset della
# finestra letto quando e stato impostato) o, se manca, e scaduto o non vale, sogliaQuota5Ore di limiti.json. Lo stesso range della settimanale.
function Get-Effective5HourThreshold($Limits, $Override, $Now) {
    $base = Get-Field $Limits 'fiveHourQuotaThreshold'
    $r = @{ Threshold = $(if ($null -ne $base) { [double]$base } else { $null }); DaOverride = $false; Fino = $null }
    if ($null -eq $Override -or $null -ne (Get-Field $Override 'error')) { return $r }
    $s = Get-Field $Override 'fiveHourThreshold'
    $fino = ConvertTo-DataUtc (Get-Field $Override 'untilFiveHours')
    $now = ConvertTo-DataUtc $Now
    if ($null -eq $s -or $null -eq $fino -or $null -eq $now -or $now -ge $fino) { return $r }
    if ($s -isnot [double] -and $s -isnot [int] -and $s -isnot [long] -and $s -isnot [decimal]) { return $r }
    $v = [double]$s
    if ([double]::IsNaN($v) -or $v -lt $script:MinQuotaThreshold -or $v -gt $script:MaxQuotaThreshold) { return $r }
    $r.Threshold = $v; $r.DaOverride = $true; $r.Fino = $fino.ToString('o')
    $r
}

# Una soglia scritta dalla vista (stringa, frazione): @{ Valore }, o @{ Errore } se non e un numero dentro il range.
function ConvertFrom-ThresholdText([string]$Text) {
    $t = $Text.Trim()
    $v = 0.0
    if (-not [double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v) -or [double]::IsNaN($v)) {
        return @{ Error = "soglia non valida: '$t'" }
    }
    if ($v -lt $script:MinQuotaThreshold -or $v -gt $script:MaxQuotaThreshold) {
        return @{ Error = "la soglia deve stare fra $([math]::Round($script:MinQuotaThreshold * 100))% e $([math]::Round($script:MaxQuotaThreshold * 100))%" }
    }
    @{ Value = $v }
}

# Il comando della vista (POST /soglia): da cosa ha chiesto Titolare e dall'override di adesso, il nuovo override. Funzione pura, niente
# file: chi la chiama legge quota.json e soglia-quota.json e scrive il risultato. $Parametri (stringhe, dalla query): soglia ('' o 'null'
# = nessuna soglia alzata, altrimenti una frazione dentro il range), ignoraRiserva ('1'/'0'/'true'/'false'), ripristina ('1'),
# soglia5Ore (D60: come soglia, per la finestra di 5 ore; vale fino al fiveHour.resetsAt di $Quota, che deve essere nel futuro).
# Un parametro assente lascia com'e quello dell'override ancora valido (stesso `fino`). L'override vale fino al sevenDay.resetsAt di
# $Quota: senza (o gia passato) si rifiuta, perche non si saprebbe quando farlo scadere.
# Ritorna @{ Esito = 'ok'|'errore'; Messaggio; Override } (Override $null con ripristina: il file si cancella).
function Get-QuotaThresholdOverride($Parameters, $Quota, $Current, $Now) {
    $failure = { param($m) @{ Outcome = 'errore'; Message = $m; Override = $null } }
    $p = if ($Parameters -is [System.Collections.IDictionary]) { $Parameters } else { @{} }
    if ("$($p['ripristina'])" -eq '1') { return @{ Outcome = 'ok'; Message = 'soglia ripristinata a limiti.json'; Override = $null } }
    if (-not $p.Contains('threshold') -and -not $p.Contains('ignoreReserve') -and -not $p.Contains('fiveHourThreshold')) { return (& $failure 'niente da impostare: serve soglia, fiveHourThreshold o ignoreReserve') }
    $now = ConvertTo-DataUtc $Now
    $sevenDay = Get-Field $Quota 'sevenDay'
    $reset = if ($sevenDay) { ConvertTo-DataUtc (Get-Field $sevenDay 'resetsAt') } else { $null }
    if ($null -eq $reset -or $null -eq $now -or $reset -le $now) {
        return (& $failure 'il reset settimanale non e noto (o e gia passato) in quota.json: senza non so fino a quando far valere la soglia, riprova dopo la prossima sessione')
    }
    $fino = ConvertTo-DataUtc (Get-Field $Current 'fino')
    $valid = $null -ne $fino -and $fino -eq $reset
    $threshold = if ($valid) { Get-Field $Current 'threshold' } else { $null }
    $ignore = if ($valid) { [bool](Get-Field $Current 'ignoreReserve') } else { $false }
    # D60: la soglia delle 5 ore resta finche vale (stesso fino5Ore del reset di adesso), qualunque cosa si cambi della settimanale
    $fiveHour = Get-Field $Quota 'fiveHour'
    $reset5 = if ($fiveHour) { ConvertTo-DataUtc (Get-Field $fiveHour 'resetsAt') } else { $null }
    $fino5 = ConvertTo-DataUtc (Get-Field $Current 'untilFiveHours')
    $valid5 = $null -ne $fino5 -and $null -ne $reset5 -and $fino5 -eq $reset5 -and $reset5 -gt $now
    $threshold5 = if ($valid5) { Get-Field $Current 'fiveHourThreshold' } else { $null }
    if ($p.Contains('threshold')) {
        $t = "$($p['threshold'])".Trim()
        if ($t -eq '' -or $t -eq 'null') { $threshold = $null }
        else {
            $v = ConvertFrom-ThresholdText $t
            if ($v.ContainsKey('Error')) { return (& $failure $v.Error) }
            $threshold = $v.Value
        }
    }
    if ($p.Contains('fiveHourThreshold')) {
        $t = "$($p['fiveHourThreshold'])".Trim()
        if ($t -eq '' -or $t -eq 'null') { $threshold5 = $null }
        else {
            if ($null -eq $reset5 -or $reset5 -le $now) {
                return (& $failure 'il reset della finestra di 5 ore non e noto (o e gia passato) in quota.json: riprova dopo la prossima sessione')
            }
            $v = ConvertFrom-ThresholdText $t
            if ($v.ContainsKey('Error')) { return (& $failure $v.Error) }
            $threshold5 = $v.Value
        }
    }
    if ($p.Contains('ignoreReserve')) {
        $t = "$($p['ignoreReserve'])".Trim().ToLowerInvariant()
        if ($t -in '1', 'true') { $ignore = $true }
        elseif ($t -in '0', 'false') { $ignore = $false }
        else { return (& $failure "ignoreReserve non valido: '$t'") }
    }
    $override = @{ threshold = $threshold; ignoreReserve = $ignore; fino = $reset.ToString('o'); set = $now.ToString('o') }
    if ($null -ne $threshold5) { $override['fiveHourThreshold'] = $threshold5; $override['untilFiveHours'] = $reset5.ToString('o') }
    $message = if ($p.Contains('fiveHourThreshold') -and -not $p.Contains('threshold') -and -not $p.Contains('ignoreReserve')) { 'soglia delle 5 ore aggiornata, vale fino al reset della finestra' }
                 else { 'soglia aggiornata, vale fino al reset settimanale' }
    @{ Outcome = 'ok'; Message = $message; Override = $override }
}

# La situazione della quota per la vista: uso settimanale, reset, soglia e bypass effettivi, il range della soglia e il blocco
# (Get-BloccoQuota) se c'e. $Contesto e quello di Get-BloccoQuota (Quota, Adesso, Limiti, OverrideQuota).
function Get-QuotaSummary($Context) {
    $quota = Get-Field $Context 'Quota'
    $sevenDay = Get-Field $quota 'sevenDay'
    $usage = if ($sevenDay -and $null -ne (Get-Field $sevenDay 'utilization')) { [double](Get-Field $sevenDay 'utilization') } else { $null }
    $reset = if ($sevenDay) { ConvertTo-DataUtc (Get-Field $sevenDay 'resetsAt') } else { $null }
    $now = ConvertTo-DataUtc (Get-Field $Context 'Now')
    $effectiveThreshold = Get-EffectiveQuotaThreshold (Get-Field $Context 'Limits') (Get-Field $Context 'OverrideQuota') $now
    # D60: la finestra di 5 ore. Un uso letto prima di un reset gia passato non vale piu: la finestra e ripartita da zero.
    $fiveHour = Get-Field $quota 'fiveHour'
    $reset5 = if ($fiveHour) { ConvertTo-DataUtc (Get-Field $fiveHour 'resetsAt') } else { $null }
    $use5 = if ($fiveHour -and $null -ne (Get-Field $fiveHour 'utilization')) { [double](Get-Field $fiveHour 'utilization') } else { $null }
    if ($null -ne $use5 -and $null -ne $reset5 -and $null -ne $now -and $reset5 -le $now) { $use5 = 0.0; $reset5 = $null }
    $effective5 = Get-Effective5HourThreshold (Get-Field $Context 'Limits') (Get-Field $Context 'OverrideQuota') $now
    @{
        FiveHourUsage = $use5; FiveHourThreshold = $effective5.Threshold; FromFiveHourOverride = $effective5.DaOverride
        FiveHourReset = $(if ($null -ne $reset5) { $reset5.ToString('o') } else { $null })
        CanSetFiveHour = ($null -ne $reset5 -and $null -ne $now -and $reset5 -gt $now)
        Usage = $usage; Threshold = $effectiveThreshold.Threshold; DaOverride = $effectiveThreshold.DaOverride; IgnoreReserve = $effectiveThreshold.IgnoreReserve; Override = $effectiveThreshold.Override
        MinThreshold = $script:MinQuotaThreshold; MaxThreshold = $script:MaxQuotaThreshold
        Reset = $(if ($null -ne $reset) { $reset.ToString('o') } else { $null })
        # i comandi della vista valgono solo con un reset futuro noto: l'override scade li
        CanSet = ($null -ne $reset -and $null -ne $now -and $reset -gt $now)
        Block = (Get-QuotaBlock $Context $effectiveThreshold)
    }
}

# Il cancello della quota (D51): $null se si puo lanciare, altrimenti il motivo (senza Ruolo). $Effettiva e la soglia effettiva gia
# calcolata da chi la sta usando (Get-RiepilogoQuota): se manca si calcola qui.
function Get-QuotaBlock($Context, $PrecomputedThreshold = $null) {
    $quota = Get-Field $Context 'Quota'
    if ($null -eq $quota) { return $null }
    $now = ConvertTo-DataUtc (Get-Field $Context 'Now')
    if ($null -eq $now) { return $null }
    $pause = ConvertTo-DataUtc (Get-Field $quota 'pauseUntil')
    $sevenDay = Get-Field $quota 'sevenDay'
    $usage = if ($sevenDay -and $null -ne (Get-Field $sevenDay 'utilization')) { [double](Get-Field $sevenDay 'utilization') } else { $null }
    if ($null -ne $pause -and $pause -gt $now) { return @{ Type = 'quota'; Role = $null; Fino = $pause.ToString('o'); Cause = 'limite'; Usage = $usage } }
    # D60: la finestra di 5 ore oltre la sua soglia ferma i lanci fino al suo reset. Ignorare la riserva settimanale non la salta.
    $fiveHour = Get-Field $quota 'fiveHour'
    $use5 = if ($fiveHour -and $null -ne (Get-Field $fiveHour 'utilization')) { [double](Get-Field $fiveHour 'utilization') } else { $null }
    $reset5 = if ($fiveHour) { ConvertTo-DataUtc (Get-Field $fiveHour 'resetsAt') } else { $null }
    $threshold5 = (Get-Effective5HourThreshold (Get-Field $Context 'Limits') (Get-Field $Context 'OverrideQuota') $now).Threshold
    if ($null -ne $threshold5 -and $null -ne $use5 -and $use5 -ge [double]$threshold5 -and $null -ne $reset5 -and $reset5 -gt $now) {
        return @{ Type = 'quota'; Role = $null; Fino = $reset5.ToString('o'); Cause = 'cinqueOre'; Usage = $use5; Threshold = [double]$threshold5 }
    }
    # la soglia e il bypass che valgono adesso (l'override della vista fino al reset, altrimenti limiti.json): il bypass salta solo la riserva, mai la pausa
    $effectiveThreshold = if ($null -ne $PrecomputedThreshold) { $PrecomputedThreshold } else { Get-EffectiveQuotaThreshold (Get-Field $Context 'Limits') (Get-Field $Context 'OverrideQuota') $now }
    $threshold = $effectiveThreshold.Threshold
    $reset = if ($sevenDay) { ConvertTo-DataUtc (Get-Field $sevenDay 'resetsAt') } else { $null }
    if (-not $effectiveThreshold.IgnoreReserve -and $null -ne $threshold -and $null -ne $usage -and $usage -ge [double]$threshold -and $null -ne $reset -and $reset -gt $now) {
        return @{ Type = 'quota'; Role = $null; Fino = $reset.ToString('o'); Cause = 'riserva'; Usage = $usage; Threshold = [double]$threshold }
    }
    $null
}

# D60: perche una card resta ferma per la priorita, o $null. 'pausa': il tag di pausa sulla card, o sulla Feature padre ($Contesto.Feature,
# la mappa id -> @{ Rank; Pausa; Titolo } delle Feature aperte, Get-MappaFeature). 'senzaFeature': una card in New senza Feature padre non
# parte: d'ora in poi ogni card sta in una funzionalita. Le card senza Feature gia oltre New finiscono il loro giro.
function Get-PriorityStop($Card, $Context) {
    $states = Get-Field $Context 'States'
    $pauseTag = Get-Field $states 'tagPaused'
    if ($pauseTag -and @(Get-Field $Card 'Tag') -contains $pauseTag) { return @{ Type = 'pausa'; Feature = $null; Title = $null } }
    $parent = Get-Field $Card 'ParentId'
    $f = if ($null -ne $parent) { Get-Field (Get-Field $Context 'Feature') "$parent" } else { $null }
    if ($f -and (Get-Field $f 'Pause')) { return @{ Type = 'pausa'; Feature = [int]$parent; Title = (Get-Field $f 'Title') } }
    # in New serve una Feature aperta: un padre che non lo e (Epic, Feature chiusa o fuori dalle aree della mappa) e come nessun padre
    if ($null -eq $f -and (Get-StateKey $states (Get-Field $Card 'State')) -eq 'new') { return @{ Type = 'senzaFeature' } }
    $null
}

# D60: vero se la card e in pausa (sua o della Feature). Una card in pausa non tiene il posto in sviluppo del suo repo.
function Test-CardPaused($Card, $Context) {
    $f = Get-PriorityStop $Card $Context
    $null -ne $f -and $f.Type -eq 'pausa'
}

# D60: le Feature aperte come mappa id (stringa) -> @{ Rank; Pausa; Titolo }, per Get-FermoPriorita e Get-OrdineCard.
function Get-FeatureMap($Feature, $States) {
    $m = @{}
    $tag = Get-Field $States 'tagPaused'
    foreach ($f in @($Feature | Where-Object { $null -ne $_ })) {
        $m["$($f.Id)"] = @{ Rank = (Get-Field $f 'Rank'); Pause = [bool]($tag -and @(Get-Field $f 'Tag') -contains $tag); Title = (Get-Field $f 'Title') }
    }
    $m
}

# D60: le Feature nell'ordine del backlog di Azure DevOps (Stack Rank crescente); quelle mai ordinate vanno in fondo, per id.
function Get-FeatureOrder($Feature) {
    @(@($Feature | Where-Object { $null -ne $_ }) | Sort-Object @{ Expression = { $null -eq (Get-Field $_ 'Rank') } }, @{ Expression = { [double](Get-Field $_ 'Rank') } }, @{ Expression = { [int]$_.Id } })
}

# D60: l'ordine in cui lo smistatore guarda le card, che decide chi prende un posto libero (sessioni, repo, Test): prima le card della
# Feature piu in alto, poi quelle delle Feature mai ordinate, poi le card senza Feature; a parita, per id. $Mappa e Get-MappaFeature.
function Get-CardOrder($Card, $Map) {
    $position = @{}
    $i = 0
    foreach ($f in (Get-FeatureOrder @(foreach ($k in @($Map.Keys)) { [pscustomobject]@{ Id = [int]$k; Rank = $Map[$k].Rank } }))) { $position["$($f.Id)"] = $i++ }
    @(@($Card | Where-Object { $null -ne $_ }) | Sort-Object @{ Expression = {
            $p = Get-Field $_ 'ParentId'
            if ($null -ne $p -and $position.ContainsKey("$p")) { $position["$p"] } else { [int]::MaxValue }
        } }, @{ Expression = { [int]$_.Id } })
}

# D60: lo spostamento di una Feature dalla vista: $Id va subito dopo $Dopo (0 = in cima). Se tutte hanno un rank si scrive solo la Feature
# spostata, a meta fra le due vicine (in cima o in fondo: 1000 oltre la vicina). Se qualcuna non e mai stata ordinata, o fra le vicine non c'e
# spazio, si rinumerano tutte 1000, 2000, ... e si scrivono solo quelle che cambiano. Ritorna @(@{ Id; Rank }). Errore se $Id o $Dopo non sono fra le Feature.
function Get-ReorderRank($Feature, [int]$Id, [int]$Dopo) {
    $order = [System.Collections.Generic.List[object]]::new()
    foreach ($f in (Get-FeatureOrder $Feature)) { $order.Add($f) }
    $move = @($order | Where-Object { [int]$_.Id -eq $Id }) | Select-Object -First 1
    if ($null -eq $move) { throw "la Feature $Id non e fra quelle aperte" }
    if ($Dopo -eq $Id) { throw 'una Feature non va dopo se stessa' }
    [void]$order.Remove($move)
    $index = 0
    if ($Dopo -ne 0) {
        $prima = -1
        for ($j = 0; $j -lt $order.Count; $j++) { if ([int]$order[$j].Id -eq $Dopo) { $prima = $j } }
        if ($prima -lt 0) { throw "la Feature $Dopo non e fra quelle aperte" }
        $index = $prima + 1
    }
    $order.Insert($index, $move)
    $conRank = @($order | Where-Object { $null -ne (Get-Field $_ 'Rank') }).Count -eq $order.Count
    if ($conRank) {
        $rankPrima = if ($index -gt 0) { [double](Get-Field $order[$index - 1] 'Rank') } else { $null }
        $rankDopo = if ($index -lt $order.Count - 1) { [double](Get-Field $order[$index + 1] 'Rank') } else { $null }
        $new = if ($null -eq $rankPrima -and $null -eq $rankDopo) { [double](Get-Field $move 'Rank') }
                 elseif ($null -eq $rankPrima) { $rankDopo - 1000 } elseif ($null -eq $rankDopo) { $rankPrima + 1000 } else { ($rankPrima + $rankDopo) / 2 }
        if (($null -eq $rankPrima -or $new -gt $rankPrima) -and ($null -eq $rankDopo -or $new -lt $rankDopo)) {
            if ([double](Get-Field $move 'Rank') -eq $new) { return @() }
            return @(@{ Id = [int]$move.Id; Rank = $new })
        }
    }
    @(for ($j = 0; $j -lt $order.Count; $j++) {
        $new = [double](($j + 1) * 1000)
        $old = Get-Field $order[$j] 'Rank'
        if ($null -eq $old -or [double]$old -ne $new) { @{ Id = [int]$order[$j].Id; Rank = $new } }
    })
}

function Get-Actions {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context)
    @((Get-Decision -Snapshot $Snapshot -Context $Context).Actions)
}

# La riga che dice perche una card non parte: la stessa per il log dello smistatore e per la vista.
function Format-QueueReason($Reason) {
    switch (Get-Field $Reason 'Type') {
        'onHold' {
            $target = Get-Field $Reason 'OnHoldFor'
            $as = switch ($target) {
                'sessione' { ', togliendo il tag si riprende la sessione' }
                'limite' { ', togliendo il tag i contatori ripartono da zero' }
                'deploy' { ', togliendo il tag si rilancia il deploy in Test' }
                default { '' }
            }
            "in on-hold$as"
        }
        'predecessori' {
            $list = (@(Get-Field $Reason 'Predecessors') | ForEach-Object { "#$($_.Id) ($($_.State))" }) -join ', '
            if (Get-Field $Reason 'Siblings') { "aspetta che le sorelle della funzionalita (e le card precedenti) siano unite nel ramo: $list" }
            else { "aspetta le card precedenti non ancora unite: $list" }
        }
        'senzaSorelle' {
            "ferma, la funzionalita non ha ancora card sorelle (le altre figlie della Feature #$(Get-Field $Reason 'Feature')): la card di chiusura parte quando ce n'e almeno una e sono tutte unite nel ramo"
        }
        'conflittiFunzionalita' {
            "ferma, la PR $(Get-Field $Reason 'Branch') verso $(Get-Field $Reason 'Destination') ha conflitti: finche non sono risolti la card aspetta"
        }
        'ciRossaFunzionalita' {
            $where = if ((Get-Field $Reason 'Source') -eq 'deploy') { 'il deploy in Test ha la build o i test falliti' } else { 'la validazione della PR e rossa' }
            $url = Get-Field $Reason 'Url'
            # gli errori su una riga sola e corti: il motivo finisce nel log a ogni giro
            $errors = ([string](Get-Field $Reason 'Errors') -replace '\s*\r?\n\s*', ' | ').Trim()
            "ferma, $where$(if ($url) { " ($url)" }): finche la CI non e verde la card aspetta$(if ($errors) { ". Errori: $(Limit-Line $errors 400)" })"
        }
        'limiteSessioni' {
            $card = @(Get-Field $Reason 'Card')
            $who = if ($card.Count -gt 0) { ": card $($card -join ', ')" } else { '' }
            "in coda, posto occupato (sessioni attive $(Get-Field $Reason 'Active')/$(Get-Field $Reason 'Limit')$who)"
        }
        'quota' {
            $fino = (ConvertTo-DataUtc (Get-Field $Reason 'Fino')).ToLocalTime().ToString('HH:mm')
            if ((Get-Field $Reason 'Cause') -eq 'limite') { "in coda, pausa per il limite di token fino alle $fino" }
            elseif ((Get-Field $Reason 'Cause') -eq 'cinqueOre') {
                "in coda, soglia delle 5 ore raggiunta: uso $([math]::Round([double](Get-Field $Reason 'Usage') * 100))%, soglia $([math]::Round([double](Get-Field $Reason 'Threshold') * 100))%, fino alle $fino"
            }
            else {
                $threshold = Get-Field $Reason 'Threshold'
                "in coda, riserva settimanale raggiunta: uso $([math]::Round([double](Get-Field $Reason 'Usage') * 100))%, soglia $([math]::Round([double]$threshold * 100))%, fino a $fino"
            }
        }
        'limiteTest' {
            $card = @(Get-Field $Reason 'Card')
            "in coda, un altra card dello stesso componente e in Test ($(Get-Field $Reason 'Component'), $($card.Count)/$(Get-Field $Reason 'Limit'): card $($card -join ', '))"
        }
        'limiteAmbienti' {
            $card = @(Get-Field $Reason 'Card')
            "in coda, gli ambienti di collaudo sono tutti occupati ($($card.Count)/$(Get-Field $Reason 'Limit'): card $($card -join ', '))"
        }
        'funzionalitaPerduta' {
            "ferma, la card e $(Get-Field $Reason 'State') con la PR verso $(Get-Field $Reason 'Destination') ma non risulta piu della funzionalita (Feature rimossa, card di chiusura tolta o senza tag): una persona la rimette nella funzionalita o decide cosa farne"
        }
        'inFeatureSenzaPrUnita' {
            "ferma, il worktree c'e ma la PR verso $(Get-Field $Reason 'Destination') non risulta completata: il worktree non si toglie finche il lavoro non e unito, una persona guarda la PR"
        }
        'funzionalitaIllegibile' { "ferma, la funzionalita della card non si legge ($(Get-Field $Reason 'Error')): riparte appena si legge" }
        'chiusuraInBozza' {
            "la card di chiusura della funzionalita (#$(Get-Field $Reason 'Closing')) e in Draft e le sorelle sono tutte unite nel ramo: aspetta una persona che la porti in New"
        }
        'attesaCollaudoFunzionalita' {
            "aspetta il collaudo della funzionalita: la card di chiusura #$(Get-Field $Reason 'Closing') e in $(Get-Field $Reason 'State'), la PR non si completa finche il ramo e in prova"
        }
        'pausa' {
            if ($null -ne (Get-Field $Reason 'Feature')) { "in pausa con la sua funzionalita (Feature #$(Get-Field $Reason 'Feature')): togliendo il tag dalla Feature riparte" }
            else { 'in pausa (tag sulla card): togliendo il tag riparte' }
        }
        'senzaFeature' { 'ferma, non e figlia di una Feature: ogni card nuova sta in una funzionalita, collegala a una Feature dalla board' }
        'limiteRepo' {
            $card = @(Get-Field $Reason 'Card')
            "in coda, un altra card e in sviluppo su $(Get-Field $Reason 'Repo') ($($card.Count)/$(Get-Field $Reason 'Limit'): card $($card -join ', '))"
        }
        default { $null }
    }
}

# Cosa aspetta da una persona una card che nessun agente prendera: sblocca (on-hold), prova (il gesto di GestiAttesi),
# rispondi (da chiarire, nessun commento di persona gia arrivato), rilascia (pronta per la produzione); null altrimenti.
# Se la decisione ha un LanciaSessione o il motivo ha un ruolo la card e di quell'agente e qui non e mai un'attivita
# (per esempio limiteSessioni, o un task aggiunto in Ready to release). Ferma: finche la persona non agisce il flusso della
# card non va avanti. Restituisce Attivita, Ferma e Testo; i nomi mostrati e l'ordine sono della vista.
function Get-OperatorActivity {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context, [Parameter(Mandatory)]$Decision)
    $states = Get-Field $Context 'States'
    $card = Get-Field $Snapshot 'Card'
    if (@(Get-Field $card 'Tag') -notcontains (Get-Field $states 'tagAgents')) { return $null }
    $actions = @(Get-Field $Decision 'Actions')
    $reason = Get-Field $Decision 'Reason'
    if (@($actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count -gt 0) { return $null }
    if ($reason -and (Get-Field $reason 'Role')) { return $null }
    # un on-hold che lo smistatore sta per togliere (D51) si mostra ancora come on-hold fino al giro
    if (@($actions | Where-Object { $_.Type -eq 'TogliAttesa' }).Count -gt 0) {
        return @{ Activity = 'sblocca'; Stops = $true; Text = (Format-QueueReason @{ Type = 'onHold'; OnHoldFor = (Get-Field (Get-Field $Snapshot 'CardState') 'onHoldFor') }) }
    }
    if ($reason -and (Get-Field $reason 'Type') -eq 'onHold') { return @{ Activity = 'sblocca'; Stops = $true; Text = (Format-QueueReason $reason) } }
    $manualAction = Get-ExpectedManualAction -Snapshot $Snapshot -Context $Context
    if ($manualAction -and $manualAction.Type -eq 'testPronto') { return @{ Activity = 'prova'; Stops = $true; Text = $manualAction.Text } }
    $a = New-Environment $Snapshot $Context (Get-Field $Snapshot 'CardState')
    if ($a.Key -eq 'needsClarification' -and $actions.Count -eq 0 -and -not $reason) {
        return @{ Activity = 'rispondi'; Stops = $true; Text = 'responsabile aspetta una tua risposta sulla card' }
    }
    # D61: il deploy di develop in Test lo lancia Titolare; la card non e ferma, aspetta quel deploy
    if ($a.Key -eq 'readyToDeployTest' -and -not (Test-FeatureGroupCard $a) -and (Get-Field $a.AreaEntry 'pipelineDeploy')) {
        return @{ Activity = 'deployTest'; Stops = $false; Text = 'unita in develop: aspetta un deploy di develop in Test che la contenga' }
    }
    if ($a.Key -eq 'readyToRelease') { return @{ Activity = 'rilascia'; Stops = $false; Text = 'unita in develop: aspetta il rilascio in produzione' } }
    $null
}

# L'ultimo commento firmato [ruolo] fra quelli dati, come testo semplice (senza html, menzioni e firma); null se non ce n'e.
# Gli a capo dei blocchi (br, div, p, li...) restano come righe, gli spazi in eccesso e le righe vuote no.
# Serve alla vista per mostrare la domanda che responsabile ha fatto: il formato della firma sta qui, con Test-CommentoDiPersona.
function Get-LastRoleComment($Comments, [string]$Role) {
    $last = @(@($Comments) | Where-Object { $null -ne $_ -and "$(Get-Field $_ 'Text')" -match "^$script:CommentPrefix\[$Role\]" }) | Select-Object -Last 1
    if (-not $last) { return $null }
    $h = "$(Get-Field $last 'Text')" -replace '(?i)<br\s*/?>', "`n" -replace '(?i)</(?:div|p|li|ul|ol|h[1-6]|tr|table|blockquote|pre)\s*>', "`n"
    $t = [System.Net.WebUtility]::HtmlDecode(($h -replace '<[^>]*>', ''))
    $t = $t -replace "(?s)^.*?\[$Role\]\s*", ''
    $lines = @($t -split '\r?\n' | ForEach-Object { ($_ -replace '[ \t\u00a0]+', ' ').Trim() } | Where-Object { $_ })
    $lines -join "`n"
}

# Quante righe e quanti caratteri mostra la vista di una domanda di responsabile prima di rimandare alla card.
$script:QuestionMaxLines = 12
$script:QuestionMaxCharacters = 1000
# Nella forma compatta: quanto e lungo al piu il titolo di una domanda, e la riga della proposta o di un'opzione.
$script:QuestionMaxTitle = 90
$script:QuestionMaxOption = 110

# Una riga che apre una voce: D1, D2..., un elenco puntato o numerato, un'opzione a) b).
function Test-EntryLine([string]$Line) { $Line -cmatch '^(?:D\d+\b|[-*\u2022\u2013]\s|\d+[.)]\s|[a-zA-Z][.)]\s)' }

# Una riga che chiude la parte di domande e apre un'altra sezione: il registro delle decisioni, o un titolo tutto maiuscolo.
function Test-TitleLine([string]$Line) {
    if (Test-EntryLine $Line) { return $false }
    ($Line -match '^\W*(?:registro|decisioni)\b') -or ($Line -cmatch '^[^a-z]*[A-Z\u00C0-\u00DD][^a-z]{3,}$')
}

# Le righe della parte di domande di un commento, o null se non si riconosce: quelle dopo un'intestazione "Domande" (corta, da
# sola su una riga) oppure, senza intestazione, dalla prima voce D1, fino al titolo della sezione dopo (registro delle decisioni).
function Get-QuestionLines($Lines) {
    $start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -notmatch '^\W*domand[ae]\b') { continue }
        # un'intestazione sola (con al piu un qualificatore o una parentesi) non e una domanda; con del testo sulla stessa riga si parte da li
        $start = if ($Lines[$i] -match '^\W*domand[ae](?:\s+[^\s?:.]+){0,3}\W*(?:\(.*\))?\W*$') { $i + 1 } else { $i }
        break
    }
    if ($start -lt 0) {
        for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -cmatch '^\W*D\d+\b') { $start = $i; break } }
    }
    if ($start -lt 0) { return $null }
    $sel = [System.Collections.Generic.List[string]]::new()
    for ($i = $start; $i -lt $Lines.Count; $i++) {
        if ($sel.Count -gt 0 -and (Test-TitleLine $Lines[$i])) { break }
        $sel.Add($Lines[$i])
    }
    if ($sel.Count -eq 0) { return $null }
    , $sel.ToArray()
}

# Una riga accorciata a $Max caratteri, tagliata a una parola e chiusa da "...".
function Limit-Line([string]$Line, [int]$Max) {
    if ($Line.Length -le $Max) { return $Line }
    $piece = $Line.Substring(0, $Max - 1)
    $sp = $piece.LastIndexOf(' ')
    if ($sp -gt 0) { $piece = $piece.Substring(0, $sp) }
    $piece.TrimEnd(' ', ',', ';', ':') + [char]0x2026
}

# La forma compatta delle domande D1, D2...: per ognuna il titolo (la prima frase) e, se responsabile ha indicato la sua
# scelta ("<- la mia scelta"), solo quella come "proposta: a) ..."; altrimenti le opzioni, una per riga. Le motivazioni e le
# altre opzioni restano sulla card. Null se le righe non hanno voci D1, D2...
function Format-CompactQuestions($Lines) {
    $first = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -cmatch '^\W*D\d+\b') { $first = $i; break } }
    if ($first -lt 0) { return $null }
    $outside = [System.Collections.Generic.List[string]]::new()
    $options = [System.Collections.Generic.List[string]]::new(); $proposal = $null
    $close = {
        if ($proposal) { $outside.Add((Limit-Line "proposta: $proposal" $script:QuestionMaxOption)) }
        else { foreach ($o in $options) { $outside.Add((Limit-Line $o $script:QuestionMaxOption)) } }
    }
    for ($i = $first; $i -lt $Lines.Count; $i++) {
        $r = $Lines[$i]
        if ($r -cmatch '^\W*D\d+\b') {
            . $close
            $options.Clear(); $proposal = $null
            # il titolo e la prima frase: "D2. Chi scrive. La descrizione dice..." -> "D2. Chi scrive."
            $title = if ($r -match '^(\W*D\d+\W*.*?[.?!])(?:\s|$)') { $Matches[1] } else { $r }
            $outside.Add((Limit-Line $title $script:QuestionMaxTitle))
        }
        elseif ($r -cmatch '^[a-zA-Z][.)]\s') {
            if ($r -match '^(.*?)\s*(?:<-|←)') { if (-not $proposal) { $proposal = $Matches[1] } }
            else { $options.Add($r) }
        }
    }
    . $close
    , $outside.ToArray()
}

# Il testo di un commento di responsabile come lo mostra la voce "Rispondi": solo la parte di domande (una per riga, le opzioni
# sotto la loro domanda), oppure, se non la si riconosce, l'inizio del commento. Oltre $MaxRighe righe o $MaxCaratteri caratteri
# taglia e aggiunge "... continua sulla card". $Testo e quello di Get-UltimoCommentoDiRuolo; senza testo da null.
function Format-OperatorQuestion([string]$Text, [int]$MaxLines = $script:QuestionMaxLines, [int]$MaxCharacters = $script:QuestionMaxCharacters) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    # il Markdown del commento (grassetto) non si mostra e non deve nascondere le voci "**D1.**"
    $lines = @(($Text -replace '\*\*', '') -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($lines.Count -eq 0) { return $null }
    $sel = Get-QuestionLines $lines
    if ($null -eq $sel) { $sel = $lines }
    $compact = Format-CompactQuestions @($sel)
    if ($null -ne $compact) { $sel = $compact }
    $outside = [System.Collections.Generic.List[string]]::new()
    $car = 0; $truncated = $false
    foreach ($r in @($sel)) {
        if ($outside.Count -ge $MaxLines) { $truncated = $true; break }
        $space = $MaxCharacters - $car - $(if ($outside.Count -gt 0) { 1 } else { 0 })
        if ($r.Length -gt $space) {
            # la riga non ci sta: se e la prima (o resta posto per un pezzo utile) se ne tiene l'inizio, tagliato a una parola
            if ($space -ge 40 -or $outside.Count -eq 0) {
                $piece = $r.Substring(0, [math]::Max(0, [math]::Min($space, $r.Length)))
                $sp = $piece.LastIndexOf(' ')
                if ($sp -gt 0) { $piece = $piece.Substring(0, $sp) }
                if ($piece) { $outside.Add($piece) }
            }
            $truncated = $true; break
        }
        $outside.Add($r); $car += $r.Length + $(if ($outside.Count -gt 1) { 1 } else { 0 })
    }
    if ($truncated) { $outside.Add([string][char]0x2026 + ' continua sulla card') }
    $outside -join "`n"
}
# Il gesto che aspetta da una persona la card in esame, riconosciuto dall'avviso gia registrato nello stato per
# l'ingresso corrente nello stato; null se non c'e. Restituisce Tipo e Testo dell'avviso (vedi GestiAttesi).
function Get-ExpectedManualAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, [Parameter(Mandatory)]$Context)
    $sc = Get-Field $Snapshot 'CardState'
    $a = New-Environment $Snapshot $Context $sc
    if ($null -eq $a.Key -or -not $script:ExpectedManualActions.ContainsKey($a.Key)) { return $null }
    $g = $script:ExpectedManualActions[$a.Key]
    if (@(Get-Field $sc 'notices') -notcontains "$($g.Type)@$($a.EntryRevision)") { return $null }
    @{ Type = $g.Type; Text = $g.Text }
}

Export-ModuleMember -Function Get-PriorityStop, Test-CardPaused, Get-FeatureMap, Get-FeatureOrder, Get-CardOrder, Get-ReorderRank, Get-Effective5HourThreshold, Get-FreeAcceptanceSlot, Get-CounterFields, Test-OnHoldForLimit, Get-ReleasedHold, Test-DeployToRead, Get-PrTitle, Format-OperatorQuestion, Get-OperatorActivity, Get-Actions, Get-Decision, Get-QuotaBlock, Get-EffectiveQuotaThreshold, Get-QuotaThresholdOverride, Get-QuotaSummary, Format-QueueReason, Get-ExpectedManualAction, Get-LastRoleComment, Test-PersonComment, Get-PredecessorsOnHold, Test-MergedPredecessor
