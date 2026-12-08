Set-StrictMode -Version Latest

# -Global e niente -Force: i moduli restano visibili al chiamante, e un modulo che il chiamante ha gia caricato
# non viene scaricato e ricaricato (un import annidato con -Force gli toglieva le funzioni).
foreach ($m in 'Comune', 'Config', 'Ado', 'Stato') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global
}

$script:MaxComments = 10
# D59: cosa dicono `leggi` e `deploy` per un componente con l'ambiente di collaudo
$script:TextWithoutAcceptanceDeploy = 'si prova nell''ambiente Docker della card (D59): nessun parametro da scegliere, non e un motivo per senza-test'

function Get-RoleConfig($Config, $Role) {
    $r = $Config.Roles.PSObject.Properties[$Role]
    if (-not $r) { throw "Ruolo sconosciuto: '$Role'" }
    $r.Value
}

# D52: se la card e figlia di una Feature con una card di chiusura (una funzionalita, la regola e in Get-ComposizioneFunzionalita), la
# sezione FUNZIONALITA di `leggi`: la Feature (id, stato, titolo), la card di chiusura, le sorelle (id, stato, titolo, tag) e se questa
# card e la chiusura o una sorella. Niente per una card isolata (nessuna lettura in piu). Se la Feature non si legge lo dice, e la
# lettura della card non salta.
function Get-FeatureGroupLines($Card) {
    $parent = Get-Field $Card 'ParentId'
    if (-not $parent) { return @() }
    try {
        $config = Get-Config
        $f = Get-AdoFeature -Id ([int]$parent)
        if ($f.Type -ne 'Feature') { return @() }
        $parts = Get-FeatureGroupComposition $config.States @(Get-AdoFeatureChildren -ChildrenIds @($f.ChildrenIds))
        if ($null -eq $parts) { return @() }
        $lines = @('FUNZIONALITA', "Feature $($f.Id) [$($f.State)] $($f.Title)", "card di chiusura: #$($parts.Closing.Id)")
        $lines += $(if ([int]$parts.Closing.Id -eq [int]$Card.Id) { 'questa card e la card di chiusura: prova in Test le sorelle gia unite nel ramo della funzionalita' } else { 'questa card e una sorella' })
        $lines += "sorelle ($(@($parts.Siblings).Count)):"
        foreach ($sibling in @($parts.Siblings)) {
            $lines += "#$($sibling.Id) [$($sibling.State)] $($sibling.Title) ($(@($sibling.Tag) -join ', '))"
        }
        $lines + @('')
    }
    catch { @('FUNZIONALITA', "la Feature $parent non si legge: $($_.Exception.Message)", '') }
}

function Read-Card {
    [CmdletBinding()]
    # TaskSessione: il task della sessione che legge (0 = nessuno), per segnarlo nell'elenco.
    param([Parameter(Mandatory)][int]$Id, [int]$TaskSession = 0)
    $card = Get-AdoCard -Id $Id
    $all = @(Get-AdoComments -Id $Id | Sort-Object Id)
    $comments = @($all | Select-Object -Last $script:MaxComments)
    # la scelta del deploy in Test puo essere piu vecchia degli ultimi commenti: si legge su tutti (D43)
    $deploy = @(Get-DeployChoice $all)
    $task = @(Get-AdoTaskChildren -CardId $Id)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("Card $($card.Id) - $($card.Title)")
    $lines.Add("Tipo: $($card.Type) | Stato: $($card.State) | Area: $($card.Area)")
    $lines.Add('')
    $lines.Add('TAG')
    $lines.Add($(if (@($card.Tag).Count -gt 0) { @($card.Tag) -join ', ' } else { '(nessuno)' }))
    $lines.Add('')
    foreach ($r in @(Get-FeatureGroupLines $card)) { $lines.Add($r) }
    $lines.Add('DESCRIZIONE')
    $lines.Add([string]$card.Description)
    $lines.Add('')
    $lines.Add('CRITERI DI ACCETTAZIONE')
    $lines.Add([string]$card.Criteria)
    $lines.Add('')
    $lines.Add('DEPLOY IN TEST')
    # D59: un componente con l'ambiente di collaudo non ha un deploy in Test da scegliere
    $cardEntry = try { Find-MapEntry -Map (Get-Config).Map -Area $card.Area } catch { $null }
    $lines.Add($(if (Test-AcceptanceEnvironment $cardEntry) { $script:TextWithoutAcceptanceDeploy }
        elseif ($deploy.Count -gt 0) { $deploy -join ', ' } else { 'nessuna scelta del responsabile (card.ps1 deploy)' }))
    $lines.Add('')
    if ($task.Count -gt 0) {
        $lines.Add("TASK ($($task.Count), nell'ordine di esecuzione)")
        foreach ($t in $task) {
            $your = if ($TaskSession -gt 0 -and $t.Id -eq $TaskSession) { ' <- il tuo task' } else { '' }
            $lines.Add("#$($t.Id) [$($t.State)] $($t.Title)$your")
            $lines.Add([string]$t.Description)
            $lines.Add('')
        }
    }
    $lines.Add("COMMENTI (ultimi $($comments.Count), dal piu vecchio al piu nuovo)")
    foreach ($c in $comments) {
        $lines.Add("#$($c.Id) $($c.Author) $($c.When)")
        $lines.Add([string]$c.Text)
        $lines.Add('')
    }
    $lines -join "`n"
}

function Add-CardComment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Text
    )
    # Prefisso e firma li mette lo script; un modello che li imita non deve trovarli due volte.
    $prefix = "[$Role]"; $signature = Get-CommentSignature $Role
    $t = $Text.Trim()
    while ($t.StartsWith($prefix)) { $t = $t.Substring($prefix.Length).TrimStart() }
    while ($t.EndsWith($signature)) { $t = $t.Substring(0, $t.Length - $signature.Length).TrimEnd() }
    $body = "$prefix $t`n`n$signature"
    Add-AdoComment -Id $Id -Text $body
}

function Set-CardCriteria {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Text
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo scrivere i criteri: solo responsabile" }
    Set-AdoCard -Id $Id -Criteria $Text
}

# Il testo dei task: ogni task comincia con una riga "=== <titolo>", il testo e quello che segue fino al titolo dopo.
# Si valida tutto prima di creare qualunque cosa: un testo malformato non lascia task a meta.
function ConvertFrom-TaskText([string]$Text) {
    $task = [System.Collections.Generic.List[object]]::new()
    $current = $null
    $prima = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^===\s+(\S.*?)\s*$') {
            $current = @{ Title = $Matches[1]; Lines = [System.Collections.Generic.List[string]]::new() }
            $task.Add($current)
        }
        elseif ($null -eq $current) { $prima.Add($line) }
        else { $current.Lines.Add($line) }
    }
    if (-not [string]::IsNullOrWhiteSpace(($prima -join ''))) {
        throw "il testo dei task deve cominciare con una riga '=== <titolo>': c'e testo prima del primo titolo"
    }
    if ($task.Count -eq 0) { throw "nessun task nel testo: ogni task comincia con una riga '=== <titolo>'" }
    $n = 0
    @(foreach ($t in $task) {
        $n++
        $body = ($t.Lines -join "`n").Trim()
        if (-not $body) { throw "il task $n ('$($t.Title)') non ha testo: serve cosa fare e da cosa si vede che e fatto" }
        [pscustomobject]@{ Title = $t.Title; Text = $body }
    })
}

# Crea i task figli della card, nell'ordine in cui sono scritti (l'ordine degli id e l'ordine di esecuzione).
function New-CardTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Text
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo creare i task: solo responsabile" }
    $entries = @(ConvertFrom-TaskText $Text)
    # Aggiungere task e permesso; un doppione no. Il confronto e sul titolo, senza maiuscole e spazi ai lati;
    # un task rimosso non conta. Si controlla tutto prima di creare, cosi un doppione non lascia task a meta.
    $key = { param($t) ([string]$t).Trim().ToLowerInvariant() -replace '\s+', ' ' }
    $config = Get-Config
    $existingCommands = @(Get-AdoTaskChildren -CardId $Id) | Where-Object { $_.State -ine $config.States.taskRemoved }
    $double = foreach ($v in $entries) {
        $e = $existingCommands | Where-Object { (& $key $_.Title) -eq (& $key $v.Title) } | Select-Object -First 1
        if ($e) { "'$($v.Title)' esiste gia come #$($e.Id)" }
    }
    $repeated = @($entries | Group-Object { & $key $_.Title } | Where-Object Count -gt 1 | ForEach-Object { "'$($_.Group[0].Title)' compare $($_.Count) volte" })
    $all = @($double) + $repeated
    if ($all.Count -gt 0) { throw "nessun task creato, doppioni: $($all -join '; ')" }
    $card = Get-AdoCard -Id $Id
    $created = [System.Collections.Generic.List[object]]::new()
    foreach ($v in $entries) {
        try { $created.Add((New-AdoTask -CardId $Id -Title $v.Title -Description $v.Text -Area $card.Area)) }
        catch {
            $already = if ($created.Count -gt 0) { "gia creati: $((@($created | ForEach-Object { "#$($_.Id)" })) -join ', ')" } else { 'nessuno creato prima' }
            throw "creazione del task '$($v.Title)' non riuscita ($already; i task dopo questo non sono stati creati): $($_.Exception.Message)"
        }
    }
    @($created)
}

# Chiude il task della sessione di dev. Il task e quello di ATTREZZI_TASK (TaskSessione): un id diverso si rifiuta.
function Close-CardTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [string]$TaskSession,
        [string]$TaskRequested
    )
    if ($Role -ne 'dev') { throw "Il ruolo '$Role' non puo chiudere un task: solo dev" }
    $idTask = 0
    if (-not [int]::TryParse($TaskSession, [ref]$idTask) -or $idTask -le 0) {
        throw 'questa sessione non e di un task: non c''e niente da chiudere'
    }
    if (-not [string]::IsNullOrWhiteSpace($TaskRequested) -and "$TaskRequested".Trim() -ne "$idTask") {
        throw "il task $TaskRequested non e quello di questa sessione ($idTask): si chiude solo il proprio"
    }
    $config = Get-Config
    $t = @(Get-AdoTaskChildren -CardId $Id) | Where-Object { $_.Id -eq $idTask } | Select-Object -First 1
    if (-not $t) { throw "il task $idTask non e figlio della card $Id" }
    if ($t.State -ieq $config.States.taskClosed) { return "Il task $idTask era gia chiuso." }
    if ($t.State -ieq $config.States.taskRemoved) { throw "il task $idTask e rimosso: non si chiude" }
    [void](Set-AdoTaskState -Id $idTask -State $config.States.taskClosed)
    "Task $idTask chiuso."
}

function Move-Card {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$State
    )
    $config = Get-Config
    $roleCfg = Get-RoleConfig $config $Role
    $statesKeys = @($config.States.PSObject.Properties.Name | Where-Object { $_ -notlike 'tag*' -and $_ -notlike 'task*' -and $_ -notlike 'feature*' })
    if ($State -notin $statesKeys) { throw "Stato sconosciuto: '$State' non e una chiave di stati.json" }

    $card = Get-AdoCard -Id $Id
    $da = Get-StateKey $config.States $card.State
    if (-not $da) { throw "La card $Id e in uno stato non previsto da stati.json: '$($card.State)'" }

    $allowed = @($roleCfg.transitions) | Where-Object { $_[0] -eq $da -and $_[1] -eq $State }
    if (-not $allowed) { throw "Il ruolo '$Role' non puo spostare una card da '$da' a '$State'" }

    $revision = Set-AdoCard -Id $Id -State $config.States.$State
    Add-OurReview -Id $Id -Revision $revision
    $revision
}

# Crea una card da un file markdown con le quattro sezioni richieste. Vietato dentro una sessione di ruolo:
# un ruolo che crea card da solo aggirerebbe il via di una persona.
# Niente prova in Test per questa card: la decide responsabile quando nessun criterio si verifica nell'ambiente di Test,
# e scrive il motivo sulla card. Dopo la revisione la card va dritta in Ready to merge.
function Set-CardNoTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Reason
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo togliere la prova in Test: solo responsabile" }
    if ([string]::IsNullOrWhiteSpace($Reason)) { throw 'manca il motivo: perche nessun criterio si verifica in Test (va dato su stdin)' }
    $config = Get-Config
    [void](Set-AdoCard -Id $Id -AddTag @($config.States.tagNoTestDeploy))
    Add-CardComment -Id $Id -Role $Role -Text "Niente prova in Test (tag $($config.States.tagNoTestDeploy)): $Reason"
}

# Una parte della card la prova una persona (D52, per la card di chiusura; vale per ogni card): lo decide responsabile quando un criterio lo giudica una persona (colore, layout,
# un'impressione), e scrive il motivo sulla card. Il tag human-test fa passare la card dalla prova di una persona (Human test).
function Set-CardHumanTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Reason
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo chiedere la prova di una persona: solo responsabile" }
    if ([string]::IsNullOrWhiteSpace($Reason)) { throw 'manca il motivo: quale criterio lo giudica una persona (va dato su stdin)' }
    $config = Get-Config
    [void](Set-AdoCard -Id $Id -AddTag @($config.States.tagHumanTest))
    Add-CardComment -Id $Id -Role $Role -Text "Prova di una persona in Human test (tag $($config.States.tagHumanTest)): $Reason"
}

# D52, gruppo 5: la correzione che il responsabile scrive sulla card di chiusura dopo un collaudo respinto o una CI rossa. Il testo: sulla
# prima riga la natura (tecnico: il comportamento atteso e gia scritto nei criteri; prodotto: la correzione richiede una scelta che spetta a
# una persona), poi "=== <titolo>" e sotto la descrizione, come un task di crea-task. Non crea niente: scrive un commento con la marca
# (ConvertTo-TestoCommentoCorrezione) e la Bug la fa lo smistatore, una per commento. Solo sulla card di chiusura.
function Add-CardCorrection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo scrivere una correzione: solo responsabile" }
    $lines = @($Text -split '\r?\n')
    $kind = "$($lines[0])".Trim()
    if ($kind -notin (Get-CorrectionNature)) {
        throw "la prima riga deve essere la natura della correzione, '$((Get-CorrectionNature) -join "' o '")': tecnico se il comportamento atteso e gia scritto nei criteri, prodotto se serve una scelta che spetta a una persona"
    }
    try { $entries = @(ConvertFrom-TaskText ((@($lines | Select-Object -Skip 1)) -join "`n")) }
    catch { throw "la correzione non e scritta come serve (dopo la natura: '=== <titolo>' e sotto la descrizione): $($_.Exception.Message)" }
    if ($entries.Count -gt 1) { throw 'una sola correzione per comando: ogni correzione ha il suo titolo e il suo testo, e fa una Bug' }
    $config = Get-Config
    $card = Get-AdoCard -Id $Id
    if ($null -eq (Get-ClosingFeature $config $card)) {
        throw "la correzione si scrive solo sulla card di chiusura di una funzionalita: la card $Id non lo e"
    }
    [void](Add-CardComment -Id $Id -Role $Role -Text (ConvertTo-CorrectionCommentText -Type $kind -Title $entries[0].Title -Description $entries[0].Text))
    "Correzione $kind scritta: '$($entries[0].Title)'. Lo smistatore ne fa una Bug figlia della Feature."
}

# D52: l'id della Feature di cui la card e la card di chiusura, o null (card isolata, sorella, o padre che non e una Feature).
# Una card senza padre non costa nessuna lettura. La regola di cos'e la chiusura sta in Get-ComposizioneFunzionalita.
function Get-ClosingFeature($Config, $Card) {
    $parent = Get-Field $Card 'ParentId'
    if (-not $parent) { return $null }
    $f = Get-AdoFeature -Id ([int]$parent)
    if ($f.Type -ne 'Feature') { return $null }
    $parts = Get-FeatureGroupComposition $Config.States @(Get-AdoFeatureChildren -ChildrenIds @($f.ChildrenIds))
    if ($null -ne $parts -and [int]$parts.Closing.Id -eq [int]$Card.Id) { return [int]$f.Id }
    $null
}

# I parametri del deploy in Test della card (D43): li sceglie il responsabile, che conosce il recinto della card, fra i
# booleani deploy* dello YAML della pipeline di deploy del componente, letto sul ramo della card se e pubblicato, altrimenti
# su develop (per la card di chiusura di una funzionalita D52, sul ramo della funzionalita). Il testo: sulla prima riga i nomi (separati da virgole o spazi), sotto il perche. Un nome che lo YAML non ha si
# rifiuta e non si scrive niente. La scelta va in un commento sulla card (vale l'ultimo): lo smistatore lo rilegge al deploy.
function Set-CardDeploy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )
    if ($Role -ne 'responsabile') { throw "Il ruolo '$Role' non puo scegliere il deploy in Test: solo responsabile" }
    $lines = @($Text -split '\r?\n')
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($n in @($lines[0] -split '[,\s]+' | Where-Object { $_ })) { if (-not $names.Contains($n)) { $names.Add($n) } }
    if ($names.Count -eq 0) { throw 'mancano i parametri del deploy: sulla prima riga i nomi, sotto il perche (su stdin)' }
    $why = (@($lines | Select-Object -Skip 1) -join "`n").Trim()
    if (-not $why) { throw 'manca il perche: sotto la riga dei parametri, cosa della card tocca quei componenti (su stdin)' }
    $config = Get-Config
    $card = Get-AdoCard -Id $Id
    $areaEntry = Get-MapEntry -Area $card.Area -Map $config.Map
    if (Test-AcceptanceEnvironment $areaEntry) { return $script:TextWithoutAcceptanceDeploy }
    if (-not (Get-Field $areaEntry 'pipelineDeploy')) {
        throw "il componente '$($areaEntry.component)' non ha un deploy in Test (pipelineDeploy nella mappa): se nessun criterio si prova in Test usa senza-test"
    }
    # D52: la card di chiusura non ha un ramo suo, il suo codice e nel ramo della funzionalita
    $featureId = Get-ClosingFeature $config $card
    $branch = if ($featureId) { Get-AdoCardBranch -Project $areaEntry.adoProject -Repo $areaEntry.repo -FeatureId $featureId }
            else { Get-AdoCardBranch -Project $areaEntry.adoProject -Repo $areaEntry.repo -CardId $Id }
    if (-not $branch) { $branch = 'develop' }
    $allowed = @(Get-AdoDeployParameters -Project $areaEntry.adoProject -PipelineId ([int]$areaEntry.pipelineDeploy) -Branch $branch)
    $unknown = @($names | Where-Object { $_ -cnotin $allowed })
    if ($unknown.Count -gt 0) {
        $which = if ($allowed.Count -gt 0) { $allowed -join ', ' } else { 'nessuno' }
        throw "parametro di deploy sconosciuto: $($unknown -join ', '). Sul ramo $branch la pipeline $($areaEntry.pipelineDeploy) ha questi parametri deploy*: $which"
    }
    [void](Add-CardComment -Id $Id -Role $Role -Text (ConvertTo-DeployCommentText -Parameters @($names) -Why $why))
    "Deploy in Test: $($names -join ', ') (parametri letti sul ramo $branch)."
}

# Il titolo della PR della card, l'unica che un ruolo puo toccare: la cerca dai link della card, non da un id dato da fuori.
# Una validazione rossa per il titolo si rilancia subito, perche il nuovo titolo conti.
function Set-CardPrTitle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Title
    )
    if ($Role -notin 'dev', 'responsabile') { throw "Il ruolo '$Role' non puo cambiare il titolo della PR: solo dev e responsabile" }
    $title = $Title.Trim()
    if (-not $title) { throw 'manca il titolo nuovo della PR' }
    $pr = Get-LinkedAdoPr -CardId $Id
    if (-not $pr -or $pr.State -ne 'active') { throw "la card $Id non ha una PR attiva" }
    Set-AdoPrTitle -Project $pr.Project -Repo $pr.Repo -Id $pr.Id -Title $title
    $n = Start-AdoReevaluation -Project $pr.Project -Repo $pr.Repo -Branch $pr.Branch
    "Titolo della PR $($pr.Id) cambiato in '$title'. Validazioni rilanciate: $n."
}

# La descrizione della PR della card: il testo del file va dopo la riga con il link alla card che lo smistatore ha messo
# in testa, che resta. Il tetto di Azure DevOps (firma compresa) si controlla qui, prima di scrivere: un testo troppo lungo
# si rifiuta, non si tronca. Il file si legge in UTF-8 e la scrittura passa dalla REST, non da az (che perde gli accenti).
function Set-CardPrDescription {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$File
    )
    if ($Role -notin 'dev', 'responsabile') { throw "Il ruolo '$Role' non puo scrivere la descrizione della PR: solo dev e responsabile" }
    if (-not (Test-Path -LiteralPath $File)) { throw "File non trovato: '$File'" }
    $text = (Get-Content -LiteralPath $File -Raw -Encoding UTF8).Trim()
    if (-not $text) { throw 'il file della descrizione e vuoto' }
    $pr = Get-LinkedAdoPr -CardId $Id
    if (-not $pr -or $pr.State -ne 'active') {
        # Niente PR ancora: il testo resta sulla card e lo smistatore lo mette nella PR quando la apre. Il tetto si controlla
        # gia qui, con la riga del link che avra la PR, perche un testo che poi non ci sta si scoprirebbe solo all'apertura.
        $capWithoutLink = (Get-AdoPrTextLimit) - ("[Card $Id](" + (Get-AdoUrlCard -Id $Id) + ")").Length - 2
        if ($text.Length -gt $capWithoutLink) {
            throw "la descrizione e di $($text.Length) caratteri: con il link alla card ne restano al massimo $capWithoutLink per il testo. Accorciala"
        }
        [void](Add-CardComment -Id $Id -Role $Role -Text (ConvertTo-PrDescriptionCommentText $text))
        return "La card $Id non ha ancora una PR: descrizione salvata sulla card ($($text.Length) caratteri), la metto nella PR quando lo smistatore la apre."
    }
    $current = Get-AdoPrDescription -Project $pr.Project -Repo $pr.Repo -Id $pr.Id
    $head = ([string]$current -split "`r?`n")[0].Trim()
    if ($head -notmatch "^\[Card $Id\]\(") { $head = "[Card $Id]($(Get-AdoUrlCard -Id $Id))" }
    $description = "$head`n`n$text"
    $cap = Get-AdoPrTextLimit
    if ($description.Length -gt $cap) {
        throw "la descrizione e di $($description.Length) caratteri, compreso il link alla card: Azure DevOps ne ammette al massimo $cap. Accorciala"
    }
    Set-AdoPrDescription -Project $pr.Project -Repo $pr.Repo -Id $pr.Id -Description $description
    "Descrizione della PR $($pr.Id) scritta ($($description.Length) caratteri su $cap)."
}

# Legge la Feature a cui si vuole aggiungere una card e rifiuta quello che D52 non ammette: un work item che non e una
# Feature, un'area diversa, una Feature Removed o gia in develop (Resolved o Closed), una Feature senza card di chiusura (e una Feature
# della spec, sezione 18: la sua card si crea senza -Feature).
function Assert-FeatureAccepts($Config, [int]$Feature, [string]$Area) {
    $f = Get-AdoFeature -Id $Feature
    if ($f.Type -ne 'Feature') { throw "il work item $Feature non e una Feature (e: $($f.Type))" }
    if ($f.State -ieq $Config.States.featureRemoved) { throw "la Feature $Feature e $($f.State): non si aggiungono card a una Feature rimossa" }
    if ($f.State -ieq $Config.States.featureResolved -or $f.State -ieq $Config.States.featureClosed) {
        throw "la Feature $Feature e $($f.State): la funzionalita e gia in develop, il lavoro nuovo va in una Feature nuova"
    }
    # D60: una Feature senza card di chiusura raggruppa le card per priorita e pausa, e le sue card vanno in develop una per una, come le
    # isolate: possono stare in aree (repo) diverse. Con la card di chiusura e una funzionalita D52 e sta in un'area sola.
    $d52 = $null -ne (Get-FeatureGroupComposition $Config.States @(Get-AdoFeatureChildren -ChildrenIds @($f.ChildrenIds)))
    if ($d52 -and $f.Area -ine $Area) { throw "l'area '$Area' e diversa da quella della Feature $Feature ('$($f.Area)'): una funzionalita con la card di chiusura sta in un'area sola" }
}

# Una card appena nata deve essere in bozza: solo allora le si da il tag agenti (e gli altri), cioe il via agli agenti.
# StatoIniziale (D52, gruppo 5): la chiave dello stato in cui la card nasce, nella stessa scrittura dei tag (nuova: la correzione tecnica,
# che il responsabile prende da New; pronto: la Bug allinea-develop, che parte da dev). Lo usano solo le Bug che crea lo smistatore:
# New-Card, cioe card.ps1 crea, non lo espone. Senza, resta in bozza e il via lo da una persona.
function Set-CardBornTag($Config, $Card, [string[]]$Tag, [string]$InitialState) {
    if ($Card.State -ne $Config.States.draft) {
        throw "La card $($Card.Id) e nata nello stato '$($Card.State)' invece di '$($Config.States.draft)': non la sposto e non le do il tag $($Config.States.tagAgents), controllare a mano"
    }
    if ($InitialState) { [void](Set-AdoCard -Id $Card.Id -AddTag $Tag -State $Config.States.$InitialState) }
    else { [void](Set-AdoCard -Id $Card.Id -AddTag $Tag) }
}

function New-Card {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$File,
        # Gli id delle card che devono essere unite prima di questa (link Predecessor).
        [int[]]$Dopo,
        # Niente da provare nell'ambiente di Test: dopo la revisione la card va dritta in Ready to merge.
        [switch]$NoTest,
        # In Human test la prova una persona (il richiedente), non il collaudatore.
        [switch]$HumanTest,
        # D52, con -Tipo Feature: la funzionalita e una correzione (tag bug sulla Feature, ramo bugfix/...).
        [switch]$Bug,
        # D60, con -Tipo Feature: la Feature raggruppa soltanto (priorita e pausa), senza card di chiusura: le sue card vanno in develop una per una.
        [switch]$Group,
        # D52: l'id della Feature di cui la card e una figlia.
        [int]$Feature
    )
    if (-not [string]::IsNullOrWhiteSpace($env:ATTREZZI_RUOLO)) {
        throw "'crea' non e permesso dentro una sessione di ruolo"
    }
    $config = Get-Config
    $createFeature = $Type -eq 'Feature'
    $child = $PSBoundParameters.ContainsKey('Feature')
    # D52 e costruita a gruppi: finche l'interruttore e spento nessuna Feature nasce e nessuna card si lega a una Feature.
    if (($createFeature -or $child) -and -not $config.Limits.activeFeatureGroups) {
        throw 'D52 non è ancora attiva: nessuna Feature si crea e nessuna card si lega a una Feature (activeFeatureGroups in config/limiti.json)'
    }
    if ($Type -notin @('User Story', 'Bug', 'Feature')) { throw "Tipo non valido: '$Type' (User Story | Bug | Feature)" }
    if ($Bug -and -not $createFeature) { throw '-Bug vale solo con -Tipo Feature: segna la funzionalita come correzione' }
    if ($Group -and -not $createFeature) { throw '-Raggruppa vale solo con -Tipo Feature' }
    if ($Group -and $Bug) { throw '-Raggruppa e -Bug non vanno insieme: -Bug riguarda il ramo della funzionalita, che una Feature che raggruppa non ha' }
    if ($child -and $Feature -le 0) { throw "-Feature vuole l'id di una Feature: '$Feature'" }
    if ($createFeature) {
        if ($child) { throw 'una Feature non ha una Feature padre: -Feature non vale con -Tipo Feature' }
        foreach ($n in 'Dopo', 'NoTest', 'HumanTest') {
            if ($PSBoundParameters.ContainsKey($n)) { throw "-$n non vale con -Tipo Feature: la Feature non ha ne un ordine ne una prova sua" }
        }
    }
    if (-not (Test-Path -LiteralPath $File)) { throw "File non trovato: '$File'" }

    $sections = @{}
    $current = $null
    foreach ($line in (Get-Content -LiteralPath $File -Encoding UTF8)) {
        if ($line -match '^##\s+(.+?)\s*$') { $current = $Matches[1]; $sections[$current] = [System.Collections.Generic.List[string]]::new(); continue }
        if ($null -ne $current) { $sections[$current].Add($line) }
    }
    $text = @{}
    foreach ($name in 'Descrizione', 'Criteri di accettazione', 'Recinto', 'Riferimenti') {
        if (-not $sections.ContainsKey($name)) { throw "Manca la sezione '## $name' nel file" }
        $t = ($sections[$name] -join "`n").Trim()
        if (-not $t) { throw "La sezione '## $name' e vuota" }
        $text[$name] = $t
    }

    [void](Get-MapEntry -Area $Area -Map $config.Map)
    # D60: ogni card sta in una funzionalita. Una card senza Feature lo smistatore non la fa partire da New.
    if (-not $createFeature -and -not $child) { throw "ogni card sta in una Feature: serve -Feature <id>. Se la Feature non c'e, creala prima: -Tipo Feature -Raggruppa per raggruppare card che vanno in develop una per una, -Tipo Feature per una funzionalita D52 da provare intera" }
    if ($child) { Assert-FeatureAccepts $config $Feature $Area }

    $description = "## Descrizione`n$($text['Descrizione'])`n`n## Recinto`n$($text['Recinto'])`n`n## Riferimenti`n$($text['Riferimenti'])"
    # Senza tag: il tag agenti e il via agli agenti, lo si da solo dopo aver visto che la card e nata in bozza.
    # Assegnata a chi la crea: solo lo smistatore del suo utente la fa avanzare, con il suo traffico (spec, sezione 19).
    $io = Get-AdoCurrentUser
    if ([string]::IsNullOrWhiteSpace($io.Email)) {
        throw "Non trovo l'indirizzo dell'utente del PAT: la card nascerebbe senza assegnatario e nessuno smistatore la prenderebbe. Non la creo"
    }
    $criteria = $text['Criteri di accettazione']

    if ($createFeature) {
        # La Feature non si fa avanzare da uno smistatore: niente tag agenti. Il tag bug (con -Bug) c'e fin dalla nascita.
        $tagFeature = @(if ($Bug) { $config.States.tagBug })
        $f = New-AdoCard -Type 'Feature' -Title $Title -Area $Area -Description $description -AssignedTo $io.Email -Tag $tagFeature
        if ($Group) { return [pscustomobject]@{ Id = $f.Id; Closing = $null } }
        # La card di chiusura: figlia della Feature, senza codice suo, con i criteri della funzionalita intera (la Feature non ha il campo).
        $closing = $null
        try {
            $closing = New-AdoCard -Type 'User Story' -Title "Collaudo funzionalità: $Title" -Area $Area -Description $description `
                -Criteria $criteria -AssignedTo $io.Email -Parent $f.Id
            Set-CardBornTag $config $closing @($config.States.tagAgents, $config.States.tagClosing)
        }
        catch {
            $state = if ($closing) { "la card di chiusura $($closing.Id) e nata ma non e a posto" } else { 'la sua card di chiusura no' }
            throw "La Feature $($f.Id) e nata ma ${state}: $($_.Exception.Message). Non creare un'altra Feature: la card di chiusura va completata a mano (figlia della Feature $($f.Id), tag $($config.States.tagAgents) e $($config.States.tagClosing))"
        }
        return [pscustomobject]@{ Id = $f.Id; Closing = $closing }
    }

    $parent = @{}
    if ($child) { $parent.Parent = $Feature }
    $card = New-AdoCard -Type $Type -Title $Title -Area $Area -Description $description `
        -Criteria $criteria -AssignedTo $io.Email -Dopo $Dopo @parent
    # no-test-deploy deciso nell'analisi: niente da provare nell'ambiente di Test, dopo la revisione dritta in Ready to merge
    $tag = @($config.States.tagAgents) + @(if ($NoTest) { $config.States.tagNoTestDeploy }) + @(if ($HumanTest) { $config.States.tagHumanTest })
    Set-CardBornTag $config $card $tag
    $card
}

# D52, gruppo 5: le Bug che crea lo smistatore, figlie della Feature e nell'area della Feature (una funzionalita sta in un'area sola).
# Senza l'indirizzo dell'utente la Bug nascerebbe senza padrone e nessuno smistatore la prenderebbe: non si crea (come New-Card).
# DopoNascita (un blocco, riceve la Bug): gira appena la Bug esiste, prima di tag e stato. Lo smistatore ci scrive il commento che segna
# la Bug sulla card di chiusura: se tag o stato falliscono la Bug resta a meta, ma il nuovo tentativo sa che c'e e non ne crea un'altra;
# l'errore dice cosa completare a mano. La configurazione la da chi chiama.
function New-FeatureGroupBug($Config, $Feature, [string]$Title, [string]$Description, [string]$Criteria, [string]$AssignedTo, [string[]]$Tag, [string]$InitialState, [scriptblock]$AfterBirth) {
    if ([string]::IsNullOrWhiteSpace($AssignedTo)) {
        throw "Non trovo l'indirizzo dell'utente dello smistatore: la Bug nascerebbe senza assegnatario e nessuno smistatore la prenderebbe. Non la creo"
    }
    $parameters = @{ Type = 'Bug'; Title = $Title; Area = [string]$Feature.Area; Description = $Description; AssignedTo = $AssignedTo; Parent = [int]$Feature.Id }
    if ($Criteria) { $parameters.Criteria = $Criteria }
    $bug = New-AdoCard @parameters
    try {
        if ($AfterBirth) { [void](& $AfterBirth $bug) }
        Set-CardBornTag $Config $bug $Tag -InitialState $InitialState
    }
    catch {
        $state = if ($InitialState) { $Config.States.$InitialState } else { $Config.States.draft }
        throw "La Bug $($bug.Id) e nata ma non e a posto: $($_.Exception.Message). Non ricrearla: completarla a mano (tag $($Tag -join ' e '), stato $state)"
    }
    $bug
}

# La Bug di una correzione scritta dal responsabile (Get-CorrezioniScritte): titolo e descrizione sono i suoi. Tecnica: nasce in New con il tag
# agenti, il responsabile della Bug ne scrive i criteri. Di prodotto: resta in bozza (con il tag agenti, come ogni card appena nata) finche
# la persona che deve scegliere non la porta in New.
function New-FeatureGroupCorrectionCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Feature,
        [Parameter(Mandatory)][int]$Closing,
        [Parameter(Mandatory)]$Correction,
        [string]$AssignedTo,
        [scriptblock]$AfterBirth
    )
    $description = "## Descrizione`n$($Correction.Description)`n`n## Riferimenti`nCorrezione della funzionalita '$($Feature.Title)' (Feature #$($Feature.Id)), scritta dal responsabile sulla card di chiusura #$Closing."
    $initial = if ($Correction.Type -eq 'tecnico') { 'new' } else { '' }
    New-FeatureGroupBug $Config $Feature ([string]$Correction.Title) $description $null $AssignedTo @($Config.States.tagAgents) $initial $AfterBirth
}

# La Bug che allinea il ramo della funzionalita a develop quando la PR ramo -> develop e in conflitto: tecnica, con i tag agenti e
# allinea-develop, e nasce in Ready to develop: ha gia i criteri e non serve il responsabile, parte dev (il suo dev unisce origin/develop
# nel ramo della card, il reviewer ne guarda solo la risoluzione).
function New-CardAlignDevelop {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Feature, [Parameter(Mandatory)][string]$Branch, [string]$AssignedTo, [scriptblock]$AfterBirth)
    $description = "## Descrizione`nLa PR $Branch → develop della funzionalita (Feature #$($Feature.Id)) ha conflitti con develop e non si puo unire.`n`n" +
        "Unisci origin/develop nel ramo di questa card (nato da $Branch) con un merge, mai con rebase, e risolvi i conflitti tenendo il comportamento di tutte e due le parti. " +
        "La PR di questa card va verso $Branch."
    New-FeatureGroupBug $Config $Feature "Allinea $Branch a develop" $description "la PR $Branch → develop non ha conflitti" $AssignedTo `
        @($Config.States.tagAgents, $Config.States.tagAlignDevelop) 'readyToDevelop' $AfterBirth
}
Export-ModuleMember -Function Add-CardCorrection, New-FeatureGroupCorrectionCard, New-CardAlignDevelop, Set-CardDeploy, Set-CardPrTitle, Set-CardPrDescription, Read-Card, Add-CardComment, Set-CardCriteria, Set-CardNoTest, Set-CardHumanTest, Move-Card, New-Card, New-CardTask, Close-CardTask
