Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
# Il codice sorgente puo stare su GitHub (area con "source": "github"): le funzioni sui repo qui sotto passano da GitHub.psm1.
Import-Module (Join-Path $PSScriptRoot 'GitHub.psm1') -Global

# Le chiamate REST ad Azure DevOps. Nessuna regola: solo lettura e scrittura.
# Il PAT lo carica soltanto Get-AdoIntestazione, dentro il processo che fa la chiamata.

# L'organizzazione Azure DevOps: la chiave 'organizzazione' di config/mappa.json (https://dev.azure.com/<org> oppure
# https://<org>.visualstudio.com). Senza la chiave vale l'esempio, cosi i test girano anche su una mappa minima.
function Read-AdoOrganization {
    $p = Join-Path (Split-Path -Parent $PSScriptRoot) 'config/mappa.json'
    try { $m = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $m = $null }
    if ($m -and $m.PSObject.Properties['organization'] -and -not [string]::IsNullOrWhiteSpace($m.organization)) {
        return ([string]$m.organization).TrimEnd('/')
    }
    'https://acme.visualstudio.com'
}
$script:Org = Read-AdoOrganization
$script:TimeoutSec = 30
$script:ReviewsPage = 200
# Il messaggio di un 401: chi lo legge (smistatore, card.ps1) sa cosa fare.
$script:ExpiredPatMessage = Get-ExpiredPatText
# I campi interi dei consumi sulla card: il nome sta qui e in nessun altro posto.
$script:TotalField = 'Custom.TotalTokens'
$script:FieldMinutes = 'Custom.AgentMinutes'
$script:Signature = '🤖 Generated with [Claude Code](https://claude.com/claude-code)'
# Il limite di Azure DevOps alla descrizione di una PR, firma compresa: la firma la aggiunge questo modulo, quindi e qui che
# si sa quanto resta al testo.
$script:PrDescriptionLimit = 4000
$script:SignatureSeparator = "`n`n"

# La descrizione come arriva ad Azure DevOps: il testo e la firma.
function Add-PrSignature([string]$Description) { "$Description$script:SignatureSeparator$script:Signature" }

# Il massimo di caratteri che chi compone la descrizione di una PR puo usare: il limite meno la firma e il suo separatore.
function Get-AdoPrTextLimit { $script:PrDescriptionLimit - $script:SignatureSeparator.Length - $script:Signature.Length }

function Get-AdoConsumptionFields {
    @{ Total = $script:TotalField; Minutes = $script:FieldMinutes }
}

function Get-AdoStates {
    $p = Join-Path (Split-Path -Parent $PSScriptRoot) 'config/stati.json'
    Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
}

# Il progetto della board: i commenti e la ricerca delle card attive vogliono il progetto prima di _apis.
function Get-AdoBoardProject {
    $p = Join-Path (Split-Path -Parent $PSScriptRoot) 'config/mappa.json'
    $m = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $m.PSObject.Properties['boardProject'] -or [string]::IsNullOrWhiteSpace($m.boardProject)) {
        throw "config/mappa.json: manca 'boardProject'"
    }
    [string]$m.boardProject
}

# Il link alla card sulla board: l'indirizzo dell'organizzazione sta solo qui.
function Get-AdoUrlCard {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [string]$Project)
    if (-not $Project) { $Project = Get-AdoBoardProject }
    "$script:Org/$([uri]::EscapeDataString($Project))/_workitems/edit/$Id"
}

# L'indirizzo dell'organizzazione, per chi deve ricavarne il nome (l'installatore dei PAT).
function Get-AdoOrganizationUrl { $script:Org }

function Get-AdoHeader {
    # il file puo essere cifrato con DPAPI o in chiaro: lo decide Read-FilePat
    $pat = Read-FilePat (Get-FilePatPath 'smistatore')
    if ([string]::IsNullOrWhiteSpace($pat)) { throw 'PAT mancante: lancia setup/Install-Attrezzi.ps1 -Pat' }
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$pat"))
    @{ Authorization = "Basic $b64" }
}

function Invoke-Ado {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Url,
        $Body = $null,
        [string]$ContentType = 'application/json'
    )
    $header = Get-AdoHeader
    $call = @{ Method = $Method; Uri = $Url; Headers = $header; TimeoutSec = $script:TimeoutSec }
    if ($null -ne $Body) {
        $call.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
        $call.ContentType = $ContentType
    }
    try {
        Invoke-RestMethod @call
    }
    catch {
        $msg = [string]$_.Exception.Message
        # Il corpo della risposta porta il motivo (scope mancante, campo non valido, ...).
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $errorBody = [string]$_.ErrorDetails.Message
            if ($errorBody.Length -gt 500) { $errorBody = $errorBody.Substring(0, 500) + '...' }
            $msg = "$msg - $errorBody"
        }
        # 401: il PAT non vale piu (scaduto o revocato); il rimedio e rinnovarlo, non cercare altrove
        $response = if ($_.Exception.PSObject.Properties['Response']) { $_.Exception.Response } else { $null }
        if ($response -and $response.PSObject.Properties['StatusCode'] -and [int]$response.StatusCode -eq 401) {
            $msg = "$msg - $script:ExpiredPatMessage"
        }
        $auth = [string]$header.Authorization
        foreach ($secret in @($auth, ($auth -replace '^Basic ', ''))) {
            if ($secret) { $msg = $msg.Replace($secret, '***') }
        }
        throw "Chiamata ad Azure DevOps fallita ($Method $Url): $msg"
    }
}

function ConvertTo-AdoUser($u) {
    if ($null -eq $u) { return $null }
    [pscustomobject]@{ Id = $u.id; Name = $u.displayName }
}

# In un Bug la descrizione e nel campo dei passi per riprodurre: System.Description non c'e. Lo scrive anche New-AdoCard.
function Get-DescriptionField([string]$Type) {
    if ($Type -eq 'Bug') { 'Microsoft.VSTS.TCM.ReproSteps' } else { 'System.Description' }
}

# Il campo dei criteri di accettazione: la Feature non lo ha (verificato sull'org), le card si. Null per il tipo che non lo ha.
# Il solo posto che ne sa il nome: lo leggono ConvertTo-Card, New-AdoCard e Set-AdoCard.
$script:CriteriaField = 'Microsoft.VSTS.Common.AcceptanceCriteria'
function Get-CriteriaField([string]$Type) {
    if ($Type -eq 'Feature') { $null } else { $script:CriteriaField }
}

# I tag di un work item (il testo di System.Tags, separato da punto e virgola) come elenco: il solo posto dove si leggono.
function ConvertTo-TagList($Text) {
    @(if ($Text) { ([string]$Text) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ } })
}

function ConvertTo-Card($wi) {
    $f = $wi.fields
    $field = { param($n) if ($f.PSObject.Properties[$n]) { $f.$n } else { $null } }
    $type = & $field 'System.WorkItemType'
    [pscustomobject]@{
        Id          = [int]$wi.id
        Revision         = [int]$wi.rev
        Type        = $type
        Title      = & $field 'System.Title'
        Description = & $field (Get-DescriptionField $type)
        Criteria     = & $field $script:CriteriaField
        State       = & $field 'System.State'
        Tag         = @(ConvertTo-TagList (& $field 'System.Tags'))
        Area        = & $field 'System.AreaPath'
        CreatedBy    = ConvertTo-AdoUser (& $field 'System.CreatedBy')
        # il padrone della card: solo lo smistatore del suo utente la fa avanzare (spec, sezione 19)
        AssignedTo  = ConvertTo-AdoUser (& $field 'System.AssignedTo')
        TotalConsumption = [int64](& $field $script:TotalField)
        AgentMinutes  = [int64](& $field $script:FieldMinutes)
        # D52: l'id del padre (link Parent), dalle relazioni che Get-AdoCard legge con la card; null senza padre
        ParentId       = (Get-ParentId $wi)
    }
}

function Get-AdoCard {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id)
    ConvertTo-Card (Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$($Id)?`$expand=relations&api-version=7.1")
}

# I campi lunghi (descrizione, criteri, passi) si scrivono in Markdown: in html un testo con a capo ed elenchi diventa
# una riga sola. Il formato vale solo se nella stessa patch il valore del campo cambia (verificato il 2026-11-17 sulla
# card 9), e su un campo gia in Markdown non torna indietro.
function New-OpMarkdown([string]$Field) {
    [ordered]@{ op = 'add'; path = "/multilineFieldsFormat/$Field"; value = 'Markdown' }
}

# Crea una card. Non imposta lo stato: lo decide Azure DevOps. Il progetto e il primo segmento dell'area.
# Per un Bug la descrizione va nei passi di riproduzione. <DA VERIFICARE: campo e uso dei criteri su un Bug, dal vivo>
function New-AdoCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Description,
        # i criteri di accettazione: non per una Feature, che non ha il campo (errore se dati)
        [string]$Criteria,
        [string[]]$Tag,
        # l'identita a cui assegnare la card (l'indirizzo, come lo da Get-AdoUtenteCorrente)
        [string]$AssignedTo,
        # Gli id delle card che devono essere unite prima di questa: relazioni Predecessor, scritte nella stessa creazione.
        [int[]]$Dopo,
        # L'id della Feature padre (D52): relazione Parent, scritta nella stessa creazione.
        [int]$Parent
    )
    $project = ($Area -split '\\')[0]
    $descriptionField = Get-DescriptionField $Type
    $ops = @(
        [ordered]@{ op = 'add'; path = '/fields/System.Title'; value = $Title }
        [ordered]@{ op = 'add'; path = '/fields/System.AreaPath'; value = $Area }
        New-OpMarkdown $descriptionField
        [ordered]@{ op = 'add'; path = "/fields/$descriptionField"; value = $Description }
    )
    $criteriaField = Get-CriteriaField $Type
    if ($Criteria -and -not $criteriaField) { throw "il tipo '$Type' non ha il campo dei criteri di accettazione: i criteri non si possono dare" }
    if ($Criteria) {
        $ops += New-OpMarkdown $criteriaField
        $ops += [ordered]@{ op = 'add'; path = "/fields/$criteriaField"; value = $Criteria }
    }
    if ($Tag) { $ops += [ordered]@{ op = 'add'; path = '/fields/System.Tags'; value = (@($Tag) -join '; ') } }
    if ($AssignedTo) { $ops += [ordered]@{ op = 'add'; path = '/fields/System.AssignedTo'; value = $AssignedTo } }
    foreach ($id in $Dopo) {
        $ops += [ordered]@{ op = 'add'; path = '/relations/-'; value = [ordered]@{ rel = $script:PredecessorDirectionRelation; url = "$script:Org/_apis/wit/workItems/$id" } }
    }
    if ($Parent) {
        $ops += [ordered]@{ op = 'add'; path = '/relations/-'; value = [ordered]@{ rel = $script:ParentDirectionRelation; url = "$script:Org/_apis/wit/workItems/$Parent" } }
    }
    $url = "$script:Org/$([uri]::EscapeDataString($project))/_apis/wit/workitems/`$$([uri]::EscapeDataString($Type))?api-version=7.1"
    ConvertTo-Card (Invoke-Ado -Method Post -Url $url -ContentType 'application/json-patch+json' `
        -Body (ConvertTo-Json -InputObject @($ops) -Depth 10 -Compress))
}

function Get-ActiveAdoCards {
    [CmdletBinding()]
    param()
    $s = Get-AdoStates
    $project = Get-AdoBoardProject
    $q = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$project' " +
         "AND [System.WorkItemType] IN ('User Story', 'Bug') AND [System.Tags] CONTAINS '$($s.tagAgents)' " +
         "AND [System.State] <> '$($s.draft)' AND [System.State] <> '$($s.closed)' ORDER BY [System.Id]"
    $r = Invoke-Ado -Method Post -Url "$script:Org/$([uri]::EscapeDataString($project))/_apis/wit/wiql?api-version=7.1" -Body @{ query = $q }
    # Le card rimosse si scartano qui, non nella query: un valore di stato che il processo non conosce romperebbe la WIQL.
    @(foreach ($w in @($r.workItems)) {
        if ($w) { $c = Get-AdoCard -Id $w.id; if ($c.State -ne $s.removed) { $c } }
    })
}

function Set-AdoCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Id,
        [string]$State,
        [string[]]$AddTag,
        [string[]]$RemoveTag,
        [string]$Criteria,
        [hashtable]$Fields
    )
    $ops = [System.Collections.Generic.List[object]]::new()
    $set = { param($field, $value) $ops.Add([ordered]@{ op = 'add'; path = "/fields/$field"; value = $value }) }

    if ($PSBoundParameters.ContainsKey('State')) { & $set 'System.State' $State }
    if ($PSBoundParameters.ContainsKey('Criteria')) {
        $ops.Add((New-OpMarkdown $script:CriteriaField))
        & $set $script:CriteriaField $Criteria
    }
    if ($Fields) { foreach ($k in $Fields.Keys) { & $set $k $Fields[$k] } }
    $requestedTag = [bool]($AddTag -or $RemoveTag)
    $currentReview = $null
    if ($requestedTag) {
        $current = Get-AdoCard -Id $Id
        $currentReview = $current.Revision
        $tag = [System.Collections.Generic.List[string]]::new()
        foreach ($t in $current.Tag) { $tag.Add($t) }
        foreach ($t in @($AddTag)) { if ($t -and ($tag -notcontains $t)) { $tag.Add($t) } }
        foreach ($t in @($RemoveTag)) { [void]$tag.RemoveAll([Predicate[string]] { param($x) $x -ieq $t }) }
        $changed = (($tag -join '; ') -ne (@($current.Tag) -join '; '))
        # 'replace' e non 'add': su System.Tags ADO tratta 'add' come un'unione, aggiunge i tag che mancano e non toglie gli
        # altri. Con 'add' -TogliTag non toglieva niente (card 11, 2026-11-19: on-hold rimasto dopo Set-AdoCard -TogliTag).
        if ($changed -and $tag.Count -gt 0) { $ops.Add([ordered]@{ op = 'replace'; path = '/fields/System.Tags'; value = ($tag -join '; ') }) }
        # Un valore vuoto in una op add non svuota il campo: serve una op remove.
        elseif ($changed) { $ops.Add([ordered]@{ op = 'remove'; path = '/fields/System.Tags' }) }
        # I tag si riscrivono tutti, partendo da quelli letti: se nel frattempo qualcuno ne ha aggiunto uno, la revisione non
        # e piu quella letta e la patch fallisce invece di cancellarlo senza dirlo.
        if ($changed) { $ops.Insert(0, [ordered]@{ op = 'test'; path = '/rev'; value = [int]$currentReview }) }
    }
    if ($ops.Count -eq 0) {
        if ($requestedTag) { return [int]$currentReview }
        throw 'Set-AdoCard: nessuna modifica richiesta'
    }

    $r = Invoke-Ado -Method Patch -Url "$script:Org/_apis/wit/workitems/$($Id)?api-version=7.1" `
        -Body (ConvertTo-Json -InputObject @($ops) -Depth 10 -Compress) -ContentType 'application/json-patch+json'
    [int]$r.rev
}

function Get-AdoStateHistory {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id)
    # Tutte le pagine: le revisioni piu' recenti sono in fondo, proprio quelle che un taglio perderebbe.
    $reviews = [System.Collections.Generic.List[object]]::new()
    $skip = 0
    do {
        $r = Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$Id/revisions?`$top=$script:ReviewsPage&`$skip=$skip&api-version=7.1"
        $page = @($r.value)
        foreach ($x in $page) { $reviews.Add($x) }
        $skip += $page.Count
    } while ($page.Count -ge $script:ReviewsPage)
    $previous = $null
    foreach ($revision in $reviews) {
        $state = $revision.fields.'System.State'
        $cb = $revision.fields.'System.ChangedBy'
        # Chi e l'id dell'identita: lo stesso tipo di valore di Id in Get-AdoUtenteCorrente (il nome non e confrontabile).
        $who = if ($cb.PSObject.Properties['id']) { $cb.id } else { $null }
        if ($state -ne $previous) {
            [pscustomobject]@{
                Revision    = [int]$revision.rev
                From     = $previous
                To      = $state
                Who    = $who
                WhoName = $cb.displayName
                When = $revision.fields.'System.ChangedDate'
            }
        }
        $previous = $state
    }
}

function Get-AdoComments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [int]$DopoId = 0)
    $base = "$script:Org/$([uri]::EscapeDataString((Get-AdoBoardProject)))/_apis/wit/workItems/$Id/comments"
    $url = "$base`?order=asc&api-version=7.1-preview.4"
    $all = [System.Collections.Generic.List[object]]::new()
    $tokenSeen = @{}
    while ($true) {
        $r = Invoke-Ado -Method Get -Url $url
        foreach ($c in @($r.comments)) { $all.Add($c) }
        $tok = if ($r.PSObject.Properties['continuationToken']) { [string]$r.continuationToken } else { '' }
        if (-not $tok -or $tokenSeen.Contains($tok)) { break }
        $tokenSeen[$tok] = $true
        $url = "$base`?order=asc&continuationToken=$([uri]::EscapeDataString($tok))&api-version=7.1-preview.4"
    }
    @(foreach ($c in $all) {
        if ($c.id -gt $DopoId) {
            [pscustomobject]@{ Id = [int]$c.id; Author = $c.createdBy.displayName; Text = $c.text; When = $c.createdDate }
        }
    })
}

function Add-AdoComment {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$Text, [string]$Mention)
    # In Markdown: in html a capo ed elenchi diventano una riga sola. La menzione in Markdown e @<id>, che Azure DevOps
    # rende come menzione e notifica (verificato il 2026-11-17 sulla card 9).
    if ($Mention) { $Text = "@<$Mention> $Text" }
    $r = Invoke-Ado -Method Post -Url "$script:Org/$([uri]::EscapeDataString((Get-AdoBoardProject)))/_apis/wit/workItems/$Id/comments?format=markdown&api-version=7.1-preview.4" -Body @{ text = $Text }
    [int]$r.id
}

# ---- sorgente del codice -------------------------------------------------------------------------------------------
# La board e sempre Azure DevOps; il codice di un'area sta su Azure Repos (il default) o su GitHub. La sorgente e un fatto
# della mappa: chiave "source" ("ado" o "github") e, per GitHub, "githubRepo" (<owner>/<repo>) nella voce dell'area, o
# nella voce "tools" per il repo di questa suite (la PR della memoria, D46). Un repo che la mappa non conosce e su Azure Repos.
function Read-AdoMap {
    $p = Join-Path (Split-Path -Parent $PSScriptRoot) 'config/mappa.json'
    try { Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
}

function Get-MapRepoEntries($Map) {
    if (-not $Map) { return @() }
    $entries = @(if ($Map.PSObject.Properties['areas']) { @($Map.areas) })
    if ($Map.PSObject.Properties['tools'] -and $Map.tools) {
        $a = $Map.tools
        $project = if ($a.PSObject.Properties['adoProject'] -and $a.adoProject) { $a.adoProject } elseif ($Map.PSObject.Properties['boardProject']) { $Map.boardProject } else { $null }
        $entries += [pscustomobject]@{ repo = (Get-Field $a 'repo'); adoProject = $project; source = (Get-Field $a 'source'); githubRepo = (Get-Field $a 'githubRepo') }
    }
    @($entries | Where-Object { $_ })
}

function Get-RepoSource {
    [CmdletBinding()]
    param([string]$Project, [Parameter(Mandatory)][string]$Repo)
    $areaEntry = Get-MapRepoEntries (Read-AdoMap) |
        Where-Object { [string](Get-Field $_ 'repo') -eq $Repo -and (-not $Project -or [string](Get-Field $_ 'adoProject') -eq $Project) } |
        Select-Object -First 1
    if ($areaEntry -and [string](Get-Field $areaEntry 'source') -eq 'github') {
        $gh = [string](Get-Field $areaEntry 'githubRepo')
        if (-not $gh) { throw "config/mappa.json: il repo $Repo ha sorgente github ma manca 'githubRepo'" }
        return [pscustomobject]@{ Type = 'github'; RepoGh = $gh }
    }
    [pscustomobject]@{ Type = 'ado'; RepoGh = $null }
}

# Il contrario: da owner/repo di GitHub il progetto e il nome del repo come li conosce la mappa (null se non c'e).
function Find-RepoFromGitHub([string]$RepoGh) {
    Get-MapRepoEntries (Read-AdoMap) |
        Where-Object { [string](Get-Field $_ 'source') -eq 'github' -and [string](Get-Field $_ 'githubRepo') -eq $RepoGh } |
        Select-Object -First 1 | ForEach-Object { [pscustomobject]@{ Project = [string]$_.adoProject; Repo = [string]$_.repo } }
}

function Get-AdoRepoUrl($Project, $Repo) {
    "$script:Org/$([uri]::EscapeDataString($Project))/_apis/git/repositories/$([uri]::EscapeDataString($Repo))"
}

# Tutte le PR di un ramo verso develop, di ogni stato, dalla piu recente: id, stato e commit sorgente. Serve a chi deve
# capire se le commit di un ramo sono gia coperte da una PR chiusa (la memoria dei ruoli, D46): Get-AdoPr ricorda solo
# l'attiva e la completata, e dell'abbandonata niente. Un errore non diventa una lista vuota.
function Get-AdoBranchPr {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch,
        # il ramo verso cui vanno le PR: develop, o il ramo della funzionalita (D52)
        [string]$Destination = 'develop'
    )
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return @(Get-GhBranchPr $src.RepoGh $Branch $Destination) }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/pullrequests?searchCriteria.sourceRefName=refs/heads/$Branch" +
        "&searchCriteria.targetRefName=refs/heads/$Destination&searchCriteria.status=all&api-version=7.1"
    $r = Invoke-Ado -Method Get -Url $url
    @(@($r.value) | Where-Object { $_ } | Sort-Object { [int]$_.pullRequestId } -Descending | ForEach-Object {
            [pscustomobject]@{ Id = [int]$_.pullRequestId; State = [string]$_.status; SourceCommit = (Get-CommitPr $_) }
        })
}

# Il commit di testa del ramo sorgente di una PR (lastMergeSourceCommit), o null se la PR non lo porta.
function Get-CommitPr($Pr) {
    $c = Get-AdoField $Pr 'lastMergeSourceCommit'
    if ($c) { [string](Get-AdoField $c 'commitId') } else { $null }
}

function Get-AdoPr {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch,
        # Dopo il merge la PR non e piu attiva: chi deve pulire (worktree, ramo) la cerca anche tra le completate.
        [switch]$AlsoCompleted,
        # il ramo verso cui va la PR: develop, o il ramo della funzionalita (D52)
        [string]$Destination = 'develop'
    )
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') {
        $g = Get-GhPr $src.RepoGh $Branch -AlsoCompleted:$AlsoCompleted -Destination $Destination
        # il log di un controllo di Azure Pipelines si apre sulla pagina della build, come per Azure Repos
        if ($g -and $g.BuildId) { $g.UrlLog = Get-AdoUrlBuild -Project $Project -Id $g.BuildId }
        return $g
    }
    $state = if ($AlsoCompleted) { 'all' } else { 'active' }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/pullrequests?searchCriteria.sourceRefName=refs/heads/$Branch" +
        "&searchCriteria.targetRefName=refs/heads/$Destination&searchCriteria.status=$state&api-version=7.1"
    $r = Invoke-Ado -Method Get -Url $url
    $foundVersions = @($r.value)
    $pr = $foundVersions | Where-Object { $_.status -eq 'active' } | Select-Object -First 1
    if (-not $pr -and $AlsoCompleted) {
        $completed = $foundVersions | Where-Object { $_.status -eq 'completed' } | Select-Object -First 1
        # Le policy di una PR chiusa non servono a nessuno: solo identita e stato.
        if ($completed) {
            # D61: il commit di merge in develop serve a riconoscere il deploy di develop che contiene la card
            $merge = Get-AdoField $completed 'lastMergeCommit'
            return [pscustomobject]@{ Id = [int]$completed.pullRequestId; State = $completed.status; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = (Get-CommitPr $completed)
                CommitMerge = $(if ($merge) { [string](Get-AdoField $merge 'commitId') } else { $null }) }
        }
    }
    if (-not $pr) { return $null }

    $projectId = $pr.repository.project.id
    $head = Get-CommitPr $pr
    $art = [uri]::EscapeDataString("vstfs:///CodeReview/CodeReviewId/$projectId/$($pr.pullRequestId)")
    $ev = Invoke-Ado -Method Get -Url "$script:Org/$projectId/_apis/policy/evaluations?artifactId=$art&api-version=7.1-preview.1"
    $build = @(@($ev.value) | Where-Object { $_.configuration.type.displayName -eq 'Build' -and $_.status -ne 'notApplicable' })

    # Ogni valutazione diventa verde / rossa / inCorso. Una build che non e' girata sul commit di testa del ramo
    # vale inCorso, qualunque sia il suo esito: un esito vecchio non fa partire niente dopo un nuovo push.
    # Il commit su cui e' girata la build e' nel contesto della valutazione (lastMergeSourceCommitId): la build stessa
    # porta in sourceVersion il commit di merge, mai la testa del ramo (verificato il 2026-11-17 sulla PR 967).
    $outcomes = foreach ($e in $build) {
        $ctx = if ($e.PSObject.Properties['context']) { $e.context } else { $null }
        $field = { param($n) if ($ctx -and $ctx.PSObject.Properties[$n]) { $ctx.$n } else { $null } }
        $bid = & $field 'buildId'
        # D47: una valutazione scaduta (develop e cambiato, la policy scade subito) torna in queued con isExpired: non e
        # in corso, nessuno la rifa da sola. Vale scaduta, e la rilancia lo smistatore quando serve (revisione, merge).
        $v = if ((& $field 'isExpired') -eq $true) { 'scaduta' }
             else { switch ($e.status) { 'approved' { 'verde' } { $_ -in 'rejected', 'broken' } { 'rossa' } default { 'inCorso' } } }
        if ($v -in 'verde', 'rossa') {
            $commit = & $field 'lastMergeSourceCommitId'
            if (-not $bid -or -not $commit -or $commit -ne $head -or (& $field 'buildIsNotCurrent') -eq $true) { $v = 'inCorso' }
        }
        [pscustomobject]@{ Validation = $v; BuildId = $bid }
    }
    $outcomes = @($outcomes)
    # Il giudice e' la PR unibile: conflitti verso develop fermano tutto; senza build applicabili (una modifica
    # fuori dai percorsi di ogni pipeline) la PR e' unibile appena il controllo di unione di ADO ha finito.
    $union = if ($pr.PSObject.Properties['mergeStatus']) { [string]$pr.mergeStatus } else { '' }
    $validation = if ($union -eq 'succeeded') { 'verde' } else { 'inCorso' }
    $buildId = $null
    if ($union -eq 'conflicts') { $validation = 'conflitti' }
    elseif ($outcomes.Count -gt 0) {
        # Prima si aspetta chi gira, poi una rossa (dev rifa il push e riparte tutto), poi le scadute da rilanciare.
        $inProgress = @($outcomes | Where-Object Validation -eq 'inCorso')
        $failures = @($outcomes | Where-Object Validation -eq 'rossa')
        $expired = @($outcomes | Where-Object Validation -eq 'scaduta')
        if ($inProgress.Count -gt 0) { $validation = 'inCorso'; $buildId = $inProgress[-1].BuildId }
        elseif ($failures.Count -gt 0) { $validation = 'rossa'; $buildId = $failures[-1].BuildId }
        elseif ($expired.Count -gt 0) { $validation = 'scaduta'; $buildId = $expired[-1].BuildId }
        else { $validation = 'verde'; $buildId = $outcomes[-1].BuildId }
    }
    $urlLog = if ($buildId) { Get-AdoUrlBuild -Project $Project -Id $buildId } else { $null }
    [pscustomobject]@{
        Id          = [int]$pr.pullRequestId
        State       = $pr.status
        Validation = $validation
        BuildId     = $buildId
        UrlLog      = $urlLog
        LastCommit = $head
    }
}

# I file che una PR cambia (ultima iterazione confrontata con la base della PR), come percorsi relativi alla radice del
# repo, con '/'. Le cartelle non ci sono; un file cancellato o rinominato si', perche anche quello e toccarlo.
function Get-AdoFilePr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$PrId)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return @(Get-GhPrFiles $src.RepoGh $PrId) }
    $base = (Get-AdoRepoUrl $Project $Repo) + "/pullRequests/$PrId/iterations"
    $iterations = Invoke-Ado -Method Get -Url "$base`?api-version=7.1"
    $latest = @(@($iterations.value) | Where-Object { $_ } | Sort-Object { [int]$_.id }) | Select-Object -Last 1
    if (-not $latest) { return @() }
    $file = [System.Collections.Generic.List[string]]::new()
    $skip = 0; $page = 2000
    do {
        $r = Invoke-Ado -Method Get -Url "$base/$([int]$latest.id)/changes?`$compareTo=0&`$top=$page&`$skip=$skip&api-version=7.1"
        $entries = @(@($r.changeEntries) | Where-Object { $_ })
        foreach ($c in $entries) {
            $item = Get-AdoField $c 'item'
            if (-not $item -or (Get-AdoField $item 'isFolder') -eq $true) { continue }
            foreach ($p in @((Get-AdoField $item 'path'), (Get-AdoField $c 'originalPath'))) {
                if ($p) { $file.Add(([string]$p).TrimStart('/')) }
            }
        }
        $skip += $entries.Count
    } while ($entries.Count -ge $page)
    @($file | Select-Object -Unique)
}

# Il contenuto di un file del repo sulla punta di un ramo, come testo; null se il file non c'e.
function Get-AdoFileRepo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Path,
        [string]$Branch = 'develop')
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') {
        try { return Get-GhFile $src.RepoGh $Path $Branch }
        catch { if ("$_" -match '\b404\b') { return $null }; throw }
    }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/items?path=$([uri]::EscapeDataString('/' + $Path.TrimStart('/')))" +
        "&versionDescriptor.version=$([uri]::EscapeDataString($Branch))&versionDescriptor.versionType=branch&includeContent=true&`$format=json&api-version=7.1"
    try { $r = Invoke-Ado -Method Get -Url $url }
    catch { if ("$_" -match '\b404\b|TF401174') { return $null }; throw }
    [string](Get-AdoField $r 'content')
}

function New-AdoPr {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Description,
        # 0 = nessuna card: la PR della memoria (D46) non e di una card.
        [int]$CardId = 0,
        # il ramo verso cui va la PR: develop, o il ramo della funzionalita (D52)
        [string]$Destination = 'develop'
    )
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') {
        $g = New-GhPr $src.RepoGh $Branch $Title (Add-PrSignature $Description) $CardId $Destination
        # Il collegamento fra la card e la PR, che Get-AdoPrCollegata ritrova: un link sulla card (sulle PR di Azure Repos lo fa workItemRefs).
        if ($CardId -gt 0) { Add-AdoCardLink -Id $CardId -Url $g.Url -Comment "PR $($g.Id) su GitHub" }
        return [int]$g.Id
    }
    $body = @{
        sourceRefName = "refs/heads/$Branch"
        targetRefName = "refs/heads/$Destination"
        title         = $Title
        description   = Add-PrSignature $Description
    }
    if ($CardId -gt 0) { $body.workItemRefs = @(@{ id = "$CardId" }) }
    $r = Invoke-Ado -Method Post -Url ((Get-AdoRepoUrl $Project $Repo) + '/pullrequests?api-version=7.1') -Body $body
    [int]$r.pullRequestId
}

function Get-AdoPrDescription {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$Id)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Get-GhPrDescription $src.RepoGh $Id }
    $r = Invoke-Ado -Method Get -Url ((Get-AdoRepoUrl $Project $Repo) + "/pullrequests/$($Id)?api-version=7.1")
    [string]$r.description
}

function Set-AdoPrDescription {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$Description)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Set-GhPr $src.RepoGh $Id @{ body = (Add-PrSignature $Description) } }
    [void](Invoke-Ado -Method Patch -Url ((Get-AdoRepoUrl $Project $Repo) + "/pullrequests/$($Id)?api-version=7.1") -Body @{ description = (Add-PrSignature $Description) })
}

function Set-AdoPrTitle {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$Title)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Set-GhPr $src.RepoGh $Id @{ title = $Title } }
    [void](Invoke-Ado -Method Patch -Url ((Get-AdoRepoUrl $Project $Repo) + "/pullrequests/$($Id)?api-version=7.1") -Body @{ title = $Title })
}

function Complete-AdoPr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$Id,
        # D52: il commit di testa che chi decide ha verificato. Se la testa e cambiata dopo, Azure DevOps rifiuta il completamento: il
        # commit riletto qui non deve prendere il posto di quello verificato. Senza, si legge l'ultimo (come prima).
        [string]$Commit)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Complete-GhPr $src.RepoGh $Id $Commit }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/pullrequests/$($Id)?api-version=7.1"
    if (-not $Commit) { $Commit = [string](Invoke-Ado -Method Get -Url $url).lastMergeSourceCommit.commitId }
    # Il ramo sorgente lo cancella Azure DevOps al completamento: niente push di cancellazione da fare da noi.
    $body = @{
        status = 'completed'; lastMergeSourceCommit = @{ commitId = $Commit }
        # noFastForward = merge commit: Remove-WorktreeCard riconosce il ramo assorbito con merge-base --is-ancestor, e
        # con squash o rebase il ramo non risulterebbe mai contenuto. Non si lascia al default dell'API.
        completionOptions = @{ deleteSourceBranch = $true; mergeStrategy = 'noFastForward' }
    }
    [void](Invoke-Ado -Method Patch -Url $url -Body $body)
}

# Rilancia le validazioni di build rosse (rejected o broken) della PR attiva del ramo: la stessa cosa del pulsante
# "Re-queue" della policy. Restituisce quante ne ha rilanciate (0 senza PR attiva o senza rosse). D38.
# Con -Scadute rilancia invece solo quelle scadute (context.isExpired), e nessun'altra. D47.
function Start-AdoReevaluation {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch,
        [switch]$Expired,
        # il ramo verso cui va la PR: develop, o il ramo della funzionalita (D52)
        [string]$Destination = 'develop')
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') {
        # GitHub Actions li rilancia GitHub.psm1; le build di Azure Pipelines che validano un repo GitHub si rilanciano qui
        # (retry dei job falliti), con il PAT di Azure DevOps.
        $g = Start-GhReevaluation $src.RepoGh $Branch -Expired:$Expired -Destination $Destination
        foreach ($b in @($g.BuildAdo)) {
            [void](Invoke-Ado -Method Patch -Url "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds/$($b)?retry=true&api-version=7.1")
        }
        return ([int]$g.Actions + @($g.BuildAdo).Count)
    }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/pullrequests?searchCriteria.sourceRefName=refs/heads/$Branch" +
        "&searchCriteria.targetRefName=refs/heads/$Destination&searchCriteria.status=active&api-version=7.1"
    $pr = @((Invoke-Ado -Method Get -Url $url).value) | Where-Object { $_.status -eq 'active' } | Select-Object -First 1
    if (-not $pr) { return 0 }
    $projectId = $pr.repository.project.id
    $art = [uri]::EscapeDataString("vstfs:///CodeReview/CodeReviewId/$projectId/$($pr.pullRequestId)")
    $ev = Invoke-Ado -Method Get -Url "$script:Org/$projectId/_apis/policy/evaluations?artifactId=$art&api-version=7.1-preview.1"
    $build = @(@($ev.value) | Where-Object { $_.configuration.type.displayName -eq 'Build' })
    # @(if ...): un elenco vuoto assegnato da un if diventa null, e `.Count` su null in StrictMode lancia un errore
    $toRetry = @(if ($Expired) {
        @($build | Where-Object { $_.PSObject.Properties['context'] -and $_.context -and $_.context.PSObject.Properties['isExpired'] -and $_.context.isExpired -eq $true })
    } else { @($build | Where-Object { $_.status -in 'rejected', 'broken' }) })
    foreach ($e in $toRetry) {
        [void](Invoke-Ado -Method Patch -Url "$script:Org/$projectId/_apis/policy/evaluations/$($e.evaluationId)?api-version=7.1-preview.1")
    }
    $toRetry.Count
}

# Accoda la pipeline di deploy sul ramo con i parametri scelti dal responsabile a true (D43) e gli altri deploy* dello YAML
# (Spenti) a false: un default true non fa partire un componente che nessuno ha scelto. Gli altri parametri non si toccano.
function Start-AdoDeployTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$PipelineId,
        [Parameter(Mandatory)][string]$Branch, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Parameters,
        [string[]]$Disabled = @()
    )
    $names = @($Parameters | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($names.Count -eq 0) { throw 'Start-AdoDeployTest: nessun parametro di deploy, non accodo niente' }
    $template = @{}
    foreach ($n in @($Disabled | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $template[$n] = 'false' }
    foreach ($n in $names) { $template[$n] = 'true' }
    $body = @{
        resources          = @{ repositories = @{ self = @{ refName = "refs/heads/$Branch" } } }
        templateParameters = $template
    }
    $r = Invoke-Ado -Method Post -Url "$script:Org/$([uri]::EscapeDataString($Project))/_apis/pipelines/$PipelineId/runs?api-version=7.1" -Body $body
    [int]$r.id
}

# I nomi dei parametri booleani della sezione parameters di uno YAML di pipeline che cominciano con deploy, nell'ordine.
# Niente parser YAML: la sezione va da "parameters:" a inizio riga alla chiave successiva a inizio riga; ogni elemento comincia
# con un trattino al rientro del primo, e vale se ha name e type: boolean (in qualunque ordine) al rientro delle sue chiavi,
# cioe quello del testo dopo il trattino: un type annidato (nel default di un object) non conta. Gli altri booleani
# (allowDatabaseDataLoss, forceRedeploy, ...) agiscono, non scelgono un componente: restano esclusi, sempre.
function ConvertFrom-YamlDeployParameters([string]$Yaml) {
    $inside = $false; $return = $null; $areaEntry = $null
    $entries = [System.Collections.Generic.List[hashtable]]::new()
    $value = { param($v) (($v -replace '\s+#.*$', '').Trim()).Trim('"', "'") }
    $key = { param($text, [int]$column)
        if ($text -match '^(name|type):\s*(.+)$' -and $column -eq $areaEntry['_indent'] -and -not $areaEntry.Contains($Matches[1])) { $areaEntry[$Matches[1]] = & $value $Matches[2] }
    }
    # il BOM di un file salvato con UTF-8 con firma starebbe davanti a "parameters:"
    foreach ($line in ($Yaml.TrimStart([char]0xFEFF) -split '\r?\n')) {
        if (-not $inside) { if ($line -match '^parameters:\s*(#.*)?$') { $inside = $true }; continue }
        if ($line -match '^\s*(#.*)?$') { continue }
        if ($line -match '^[^\s#-]') { break }   # la chiave successiva a inizio riga chiude la sezione
        if ($line -match '^((\s*)-\s+)(.*)$' -and ($null -eq $return -or $Matches[2].Length -eq $return)) {
            if ($null -eq $return) { $return = $Matches[2].Length }
            $areaEntry = @{ _indent = $Matches[1].Length }; $entries.Add($areaEntry)
            & $key $Matches[3] $Matches[1].Length
            continue
        }
        if ($null -eq $areaEntry) { continue }
        if ($line -match '^(\s*)(\S.*)$') { & $key $Matches[2] $Matches[1].Length }
    }
    @(foreach ($v in $entries) { if ($v['type'] -eq 'boolean' -and "$($v['name'])" -clike 'deploy*') { [string]$v['name'] } })
}

# I parametri che il responsabile puo scegliere per il deploy in Test (D43): i booleani deploy* dello YAML della pipeline,
# letto sul ramo dato. Il percorso dello YAML e il repo vengono dalla definizione della pipeline, il contenuto dal repo.
function Get-AdoDeployParameters {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$PipelineId, [Parameter(Mandatory)][string]$Branch)
    $base = "$script:Org/$([uri]::EscapeDataString($Project))"
    $def = Invoke-Ado -Method Get -Url "$base/_apis/pipelines/$($PipelineId)?api-version=7.1"
    $conf = Get-Field $def 'configuration'
    $path = [string](Get-Field $conf 'path')
    $repo = [string](Get-Field (Get-Field $conf 'repository') 'id')
    if (-not $path -or -not $repo) {
        throw "La pipeline $PipelineId non dice dove sta il suo YAML (configuration.path e repository): non so quali parametri di deploy ha"
    }
    $url = "$base/_apis/git/repositories/$([uri]::EscapeDataString($repo))/items?path=$([uri]::EscapeDataString($path))" +
        "&versionDescriptor.version=$([uri]::EscapeDataString($Branch))&versionDescriptor.versionType=branch&includeContent=true&`$format=json&api-version=7.1"
    # Una pipeline di Azure Pipelines su un repo GitHub: lo YAML si legge da GitHub (repository.type gitHub, id = owner/repo).
    if ([string](Get-Field (Get-Field $conf 'repository') 'type') -eq 'gitHub') {
        $full = [string](Get-Field (Get-Field $conf 'repository') 'fullName')
        if (-not $full) { $full = $repo }
        return ConvertFrom-YamlDeployParameters (Get-GhFile $full $path $Branch)
    }
    $item = Invoke-Ado -Method Get -Url $url
    ConvertFrom-YamlDeployParameters ([string](Get-Field $item 'content'))
}

# Il ramo della card pubblicato su origin, trovato per id come fa New-WorktreeDaRemoto (feature/<id>-... o fix/<id>-...);
# null se non c'e. Piu di uno e un errore: quale valga lo decide una persona.
# Con -FeatureId (D52) il ramo e quello della funzionalita, feature/f<id>-... o bugfix/f<id>-...: l'id e quello della Feature.
function Get-AdoCardBranch {
    [CmdletBinding(DefaultParameterSetName = 'DaCard')]
    param(
        [Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory, ParameterSetName = 'DaCard')][int]$CardId,
        [Parameter(Mandatory, ParameterSetName = 'DaFeature')][int]$FeatureId
    )
    $daFeature = $PSCmdlet.ParameterSetName -eq 'DaFeature'
    $prefixes = if ($daFeature) { Get-FeatureGroupBranchPrefixes } else { 'feature', 'fix' }
    $nameId = if ($daFeature) { Get-FeatureGroupAbbreviation $FeatureId } else { "$CardId" }
    $src = Get-RepoSource -Project $Project -Repo $Repo
    $branches = @(foreach ($type in $prefixes) {
        $names = if ($src.Type -eq 'github') { @(Get-GhBranches $src.RepoGh "$type/$nameId") }
                else {
                    $r = Invoke-Ado -Method Get -Url ((Get-AdoRepoUrl $Project $Repo) + "/refs?filter=$([uri]::EscapeDataString("heads/$type/$nameId"))&api-version=7.1")
                    @(@($r.value) | ForEach-Object { [string](Get-Field $_ 'name') -replace '^refs/heads/', '' })
                }
        foreach ($name in $names) {
            if ($daFeature) { if ($name -match (Get-FeatureGroupBranchRegex $FeatureId)) { $name } }
            elseif ($name -match "^($($prefixes -join '|'))/$nameId(-.*)?$") { $name }
        }
    })
    $di = if ($daFeature) { "della funzionalita $FeatureId" } else { "della card $CardId" }
    if ($branches.Count -gt 1) { throw "Su origin c'e piu di un ramo ${di}: $($branches -join ', '). Quale vale lo decide una persona" }
    if ($branches.Count -eq 1) { return $branches[0] }
    $null
}

function Get-AdoRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$RunId)
    $r = Invoke-Ado -Method Get -Url "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds/$($RunId)?api-version=7.1"
    # una run ancora in corso non ha il campo result: con StrictMode leggerlo direttamente rompe la lettura della card
    $outcome = if ($r.PSObject.Properties['result']) { $r.result } else { $null }
    # il commit su cui e girata la run (D52: il merge della card di chiusura lo confronta con la testa della PR)
    $commit = if ($r.PSObject.Properties['sourceVersion']) { [string]$r.sourceVersion } else { $null }
    [pscustomobject]@{ State = $r.status; Outcome = $outcome; Url = (Get-AdoUrlBuild -Project $Project -Id $RunId); SourceVersion = $commit }
}

# La pagina di un run (build o pipeline YAML) per chi legge la card: un link, non l'URL delle API.
function Get-AdoUrlBuild {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$Id)
    "$script:Org/$([uri]::EscapeDataString($Project))/_build/results?buildId=$Id"
}

# La pagina di una PR per chi legge la vista: un link, non l'URL delle API.
function Get-AdoUrlPr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][int]$Id)
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Get-GhPrUrl $src.RepoGh $Id }
    "$script:Org/$([uri]::EscapeDataString($Project))/_git/$([uri]::EscapeDataString($Repo))/pullrequest/$Id"
}

# ---- task figli della card -----------------------------------------------------------------------------------------
# Il tipo e le relazioni sono quelli del processo (verificati dal vivo); gli stati dei task stanno in config/stati.json.
$script:TaskType = 'Task'
$script:ParentDirectionRelation = 'System.LinkTypes.Hierarchy-Reverse'
$script:ChildrenDirectionRelation = 'System.LinkTypes.Hierarchy-Forward'
# La dipendenza fra card e il link standard Predecessor: sulla card successiva, verso la precedente.
$script:PredecessorDirectionRelation = 'System.LinkTypes.Dependency-Reverse'

function ConvertTo-Task($wi) {
    $f = $wi.fields
    $field = { param($n) if ($f.PSObject.Properties[$n]) { $f.$n } else { $null } }
    [pscustomobject]@{
        Id          = [int]$wi.id
        Title      = & $field 'System.Title'
        Description = & $field 'System.Description'
        State       = & $field 'System.State'
        Type        = & $field 'System.WorkItemType'
    }
}

# Crea un Task figlio della card, con la stessa area. Non imposta lo stato: nasce in quello iniziale del processo.
function New-AdoTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$CardId,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$Area
    )
    $project = ($Area -split '\\')[0]
    $ops = @(
        [ordered]@{ op = 'add'; path = '/fields/System.Title'; value = $Title }
        [ordered]@{ op = 'add'; path = '/fields/System.AreaPath'; value = $Area }
        New-OpMarkdown 'System.Description'
        [ordered]@{ op = 'add'; path = '/fields/System.Description'; value = $Description }
        [ordered]@{ op = 'add'; path = '/relations/-'; value = [ordered]@{ rel = $script:ParentDirectionRelation; url = "$script:Org/_apis/wit/workItems/$CardId" } }
    )
    $url = "$script:Org/$([uri]::EscapeDataString($project))/_apis/wit/workitems/`$$([uri]::EscapeDataString($script:TaskType))?api-version=7.1"
    ConvertTo-Task (Invoke-Ado -Method Post -Url $url -ContentType 'application/json-patch+json' `
        -Body (ConvertTo-Json -InputObject @($ops) -Depth 10 -Compress))
}

# I work item che la card collega con una relazione, nell'ordine dei loro id: prima la card con le relazioni, poi il batch.
# Con -ConRelazioni anche i work item letti portano le loro relazioni ($expand=relations nella stessa lettura).
function Get-AdoRelated([int]$CardId, [string]$Relation, [switch]$WithRelations) {
    $card = Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$($CardId)?`$expand=relations&api-version=7.1"
    $relations = if ($card.PSObject.Properties['relations']) { @($card.relations) } else { @() }
    $ids = @(foreach ($r in $relations) {
        if ($r -and $r.rel -eq $Relation) { [int](([string]$r.url -split '/')[-1]) }
    }) | Sort-Object
    Get-AdoBatch @($ids) -WithRelations:$WithRelations
}

# Un lotto di work item per id. Con -Omit (errorPolicy=Omit) un work item che non si legge e omesso invece di far fallire il lotto.
function Get-AdoBatch([int[]]$Ids, [switch]$WithRelations, [switch]$Omit) {
    if (@($Ids).Count -eq 0) { return @() }
    $url = "$script:Org/_apis/wit/workitems?ids=$(@($Ids) -join ',')$(if ($WithRelations) { '&$expand=relations' })$(if ($Omit) { '&errorPolicy=Omit' })&api-version=7.1"
    @((Invoke-Ado -Method Get -Url $url).value | Where-Object { $null -ne $_ })
}

# I Task figli della card, in ordine di id (e l'ordine in cui sono stati creati). Gli altri figli si scartano.
function Get-AdoTaskChildren {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$CardId)
    @(Get-AdoRelated $CardId $script:ChildrenDirectionRelation | ForEach-Object { ConvertTo-Task $_ } | Where-Object { $_.Type -eq $script:TaskType } | Sort-Object Id)
}

# L'id del padre (link Parent) di un work item letto con le relazioni, o null senza padre.
function Get-ParentId($Wi) {
    $relations = Get-AdoField $Wi 'relations'
    $parent = @(@($relations) | Where-Object { $_ -and $_.rel -eq $script:ParentDirectionRelation }) | Select-Object -First 1
    if ($parent) { [int](([string]$parent.url -split '/')[-1]) } else { $null }
}

# Le card che devono essere unite prima di questa (link Predecessor), con id, stato, tag (elenco) e l'id del padre (PadreId, null
# senza padre; il tipo del padre non si controlla), in ordine di id. Nessuna = elenco vuoto. Il padre viene dalle relazioni lette con il batch: niente chiamata in piu.
# I tag servono alla vista: una predecessora in New senza il tag agenti non la prende nessuno smistatore.
function Get-AdoCardPredecessors {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$CardId)
    @(Get-AdoRelated $CardId $script:PredecessorDirectionRelation -WithRelations | ForEach-Object {
        [pscustomobject]@{ Id = [int]$_.id; State = $_.fields.'System.State'; Tag = @(ConvertTo-TagList (Get-AdoField $_.fields 'System.Tags')); ParentId = (Get-ParentId $_) }
    } | Sort-Object Id)
}

# ---- Feature (D52) -------------------------------------------------------------------------------------------------
$script:FeatureType = 'Feature'

# Il padre di una card, in una lettura sola: i campi del work item (tipo, titolo, stato, tag, area) e, dalle sue relazioni, gli id
# delle figlie (link Child, in ordine di id). Il tipo dice se e una Feature: chi legge lo controlla.
function Get-AdoFeature {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id)
    $wi = Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$($Id)?`$expand=relations&api-version=7.1"
    $relations = @(@(Get-AdoField $wi 'relations') | Where-Object { $_ -and $_.rel -eq $script:ChildrenDirectionRelation })
    [pscustomobject]@{
        Id = [int]$wi.id; Type = (Get-AdoField $wi.fields 'System.WorkItemType'); Title = (Get-AdoField $wi.fields 'System.Title')
        State = (Get-AdoField $wi.fields 'System.State'); Tag = @(ConvertTo-TagList (Get-AdoField $wi.fields 'System.Tags'))
        Area = (Get-AdoField $wi.fields 'System.AreaPath')
        ChildrenIds = @(@($relations | ForEach-Object { [int](([string]$_.url -split '/')[-1]) }) | Sort-Object)
    }
}

# Le figlie della Feature (link Child), di ogni tipo e stato, con id, stato, tag e tipo, in ordine di id. Con -FigliIds (gli id
# che Get-AdoFeature ha gia letto) e una chiamata sola, a lotto con errorPolicy=Omit: una figlia che non si legge manca dall'elenco.
function Get-AdoFeatureChildren {
    [CmdletBinding(DefaultParameterSetName = 'DaFeature')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'DaFeature')][int]$FeatureId,
        [Parameter(Mandatory, ParameterSetName = 'DaIds')][AllowEmptyCollection()][int[]]$ChildrenIds
    )
    $wi = if ($PSCmdlet.ParameterSetName -eq 'DaIds') { Get-AdoBatch $ChildrenIds -Omit } else { Get-AdoRelated $FeatureId $script:ChildrenDirectionRelation }
    @($wi | ForEach-Object {
        [pscustomobject]@{ Id = [int]$_.id; State = (Get-AdoField $_.fields 'System.State'); Tag = @(ConvertTo-TagList (Get-AdoField $_.fields 'System.Tags')); Type = (Get-AdoField $_.fields 'System.WorkItemType'); Title = (Get-AdoField $_.fields 'System.Title') }
    } | Sort-Object Id)
}

# D60: il campo dell'ordine del backlog (lo stesso che Azure DevOps cambia quando si trascina una riga del backlog o una card dentro una colonna).
$script:RankField = 'Microsoft.VSTS.Common.StackRank'

# D60: le Feature aperte (non Closed, non Removed) nelle aree della mappa, con Id, Titolo, Stato, Tag, Area e Rank (null se mai ordinata).
# Solo le aree della mappa: le Feature di altri gruppi del progetto non si mostrano e non si riordinano. Letture a lotti di 200 (il massimo di ADO).
function Get-OpenAdoFeatures {
    [CmdletBinding()]
    param()
    $s = Get-AdoStates
    $project = Get-AdoBoardProject
    $map = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'config/mappa.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $areas = @($map.areas) | ForEach-Object { "[System.AreaPath] UNDER '$($_.area -replace "'", "''")'" }
    $q = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '$project' AND [System.WorkItemType] = '$script:FeatureType' " +
         "AND [System.State] <> '$($s.featureClosed)' AND [System.State] <> '$($s.featureRemoved)' AND ($(@($areas) -join ' OR ')) ORDER BY [System.Id]"
    $r = Invoke-Ado -Method Post -Url "$script:Org/$([uri]::EscapeDataString($project))/_apis/wit/wiql?api-version=7.1" -Body @{ query = $q }
    $ids = @(@($r.workItems) | Where-Object { $_ } | ForEach-Object { [int]$_.id })
    $read = @(for ($i = 0; $i -lt $ids.Count; $i += 200) { Get-AdoBatch @($ids[$i..([math]::Min($i + 199, $ids.Count - 1))]) -Omit })
    @($read | ForEach-Object {
        $rank = Get-AdoField $_.fields $script:RankField
        [pscustomobject]@{
            Id = [int]$_.id; Title = (Get-AdoField $_.fields 'System.Title'); State = (Get-AdoField $_.fields 'System.State')
            Tag = @(ConvertTo-TagList (Get-AdoField $_.fields 'System.Tags')); Area = (Get-AdoField $_.fields 'System.AreaPath')
            Rank = $(if ($null -ne $rank -and "$rank" -ne '') { [double]$rank } else { $null })
        }
    })
}

# D60: scrive l'ordine del backlog di un work item.
function Set-AdoRank {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][double]$Rank)
    [void](Set-AdoCard -Id $Id -Fields @{ $script:RankField = $Rank })
}

# Lo stato di una Feature: lo scrive come quello di una card.
function Set-AdoFeatureState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$FeatureId, [Parameter(Mandatory)][string]$State)
    Set-AdoCard -Id $FeatureId -State $State
}

function Set-AdoTaskState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$State)
    $ops = @([ordered]@{ op = 'add'; path = '/fields/System.State'; value = $State })
    $r = Invoke-Ado -Method Patch -Url "$script:Org/_apis/wit/workitems/$($Id)?api-version=7.1" `
        -Body (ConvertTo-Json -InputObject @($ops) -Depth 10 -Compress) -ContentType 'application/json-patch+json'
    [int]$r.rev
}

# Gli errori di una build fallita, come testo da dare a dev: i passi falliti, i test falliti con messaggio e stack, le
# righe ##[error]. dev non ha il PAT e non puo leggere il log da solo (card 9, 2026-11-17). Senza orari e senza i test
# passati: il log di "Run tests" ha centinaia di righe e quelle utili sono poche.
function Get-AdoBuildErrors {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$BuildId, [int]$MaxLines = 400,
        # D52: restituisce gli errori solo se un passo fallito ha test falliti o errori di compilazione (Test-RigaErroreCodice), altrimenti
        # null: un timeout, un agente perso, un passo di deploy sono infrastruttura, non codice. Senza passi falliti, null.
        [switch]$OnlyCode)
    $t = Invoke-Ado -Method Get -Url "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds/$BuildId/timeline?api-version=7.1"
    $failed = @(@($t.records) | Where-Object { $_.type -eq 'Task' -and $_.result -eq 'failed' })
    if ($failed.Count -eq 0) { if ($OnlyCode) { return $null }; return "La build $BuildId non ha nessun passo fallito nella timeline." }
    $out = [System.Collections.Generic.List[string]]::new()
    $code = $false
    foreach ($r in $failed) {
        $out.Add("Passo '$($r.name)' fallito.")
        $url = if ($r.PSObject.Properties['log'] -and $r.log -and $r.log.PSObject.Properties['url']) { [string]$r.log.url } else { $null }
        if (-not $url) { $out.Add('(nessun log per questo passo)'); continue }
        $lines = @(([string](Invoke-Ado -Method Get -Url "$url`?api-version=7.1")) -split "`r?`n" | ForEach-Object { $_ -replace '^\d{4}-\d\d-\d\dT[\d:.]+Z ?', '' })
        $inside = $false
        foreach ($line in $lines) {
            if (Test-CodeErrorLine $line) { $code = $true }
            if (Test-FailedTestLine $line) { $inside = $true; $out.Add(''); $out.Add($line.TrimEnd()); continue }
            if ($line -match '^\s*(Passed|Skipped) ' -or $line -match '^\[xUnit\.net') { $inside = $false; continue }
            if ($line -match '##\[error\]') { $inside = $false; $out.Add($line.TrimEnd()); continue }
            if ($inside) { $out.Add($line.TrimEnd()) }
        }
        if ($out.Count -ge $MaxLines) { break }
    }
    if ($OnlyCode -and -not $code) { return $null }
    (@($out) | Select-Object -First $MaxLines) -join "`n"
}

# Una riga di log che dice che il difetto e nel codice: un test fallito ("Failed <nome>") o un errore di compilazione (C#, MSBuild, NuGet,
# TypeScript). E il solo posto dove le espressioni stanno: Get-AdoErroriBuild le usa per estrarre gli errori e per -SoloCodice.
function Test-FailedTestLine([string]$Line) { $Line -match '^\s*Failed ' }
function Test-CodeErrorLine([string]$Line) { (Test-FailedTestLine $Line) -or $Line -match 'error (CS|MSB|NU|TS)\d+' }

# Perche e fallito un run, in poche righe: i messaggi delle issues dei record falliti della timeline e le ultime righe del log
# del primo passo fallito. Serve al supervisore (D51) per distinguere un guasto dell'infrastruttura (agente perso, timeout) da
# un errore del codice. Solo GET; il testo e tagliato a $MaxCaratteri.
function Get-AdoFailureReason {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$BuildId, [int]$LogLines = 15, [int]$MaxCharacters = 2000)
    $base = "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds/$BuildId"
    $t = Invoke-Ado -Method Get -Url "$base/timeline?api-version=7.1"
    $failed = @(@($t.records) | Where-Object { (Get-AdoField $_ 'result') -eq 'failed' })
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($r in $failed) {
        foreach ($i in @(Get-AdoField $r 'issues')) {
            $m = [string](Get-AdoField $i 'message')
            if ($m) { $out.Add($m.Trim()) }
        }
    }
    # le ultime righe del log del primo passo fallito (un Task): li' c'e il testo dell'errore quando le issues non lo dicono
    $step = @($failed | Where-Object { (Get-AdoField $_ 'type') -eq 'Task' }) | Select-Object -First 1
    $url = if ($step) { [string](Get-AdoField (Get-AdoField $step 'log') 'url') } else { '' }
    if ($url) {
        try {
            $lines = @(([string](Invoke-Ado -Method Get -Url "$url`?api-version=7.1")) -split "`r?`n" | ForEach-Object { ($_ -replace '^\d{4}-\d\d-\d\dT[\d:.]+Z ?', '').TrimEnd() } | Where-Object { $_ })
            foreach ($line in @($lines | Select-Object -Last $LogLines)) { $out.Add($line) }
        }
        catch { }
    }
    $text = @($out) -join "`n"
    if ($text.Length -gt $MaxCharacters) { $text = $text.Substring(0, $MaxCharacters) }
    $text
}

# L'ultimo run di una definizione su un ramo (qualunque stato), o $null: serve a sapere se un run fallito e ancora l'ultimo e se uno
# piu recente e riuscito. Solo GET.
function Get-AdoLastRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$DefinitionId, [Parameter(Mandatory)][string]$Branch)
    $url = "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds?definitions=$DefinitionId&branchName=$([uri]::EscapeDataString("refs/heads/$Branch"))&queryOrder=queueTimeDescending" + '&$top=1&api-version=7.1'
    $b = @((Invoke-Ado -Method Get -Url $url).value) | Select-Object -First 1
    if (-not $b) { return $null }
    [pscustomobject]@{ Id = [int]$b.id; State = [string](Get-AdoField $b 'status'); Outcome = [string](Get-AdoField $b 'result') }
}

# D61: l'ultimo run riuscito di una pipeline su un ramo (il deploy di develop in Test): id, commit deployato, fine, link; null se non ce n'e.
function Get-AdoLastSuccessfulRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$DefinitionId, [Parameter(Mandatory)][string]$Branch)
    $url = "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds?definitions=$DefinitionId&branchName=$([uri]::EscapeDataString("refs/heads/$Branch"))" +
        '&statusFilter=completed&resultFilter=succeeded&queryOrder=finishTimeDescending&$top=1&api-version=7.1'
    $b = @((Invoke-Ado -Method Get -Url $url).value) | Select-Object -First 1
    if (-not $b) { return $null }
    [pscustomobject]@{ Id = [int]$b.id; Commit = [string](Get-AdoField $b 'sourceVersion'); End = (ConvertTo-DataUtc (Get-AdoField $b 'finishTime')); Url = (Get-AdoUrlBuild -Project $Project -Id ([int]$b.id)) }
}

# D61: vero se il commit Commit e contenuto in In (e un suo antenato, o e lui): l'antenato comune dei due e Commit stesso.
function Test-AdoCommitContained {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$In)
    if ($Commit -ieq $In) { return $true }
    $src = Get-RepoSource -Project $Project -Repo $Repo
    if ($src.Type -eq 'github') { return Test-GhCommitContained $src.RepoGh $Commit $In }
    $url = (Get-AdoRepoUrl $Project $Repo) + "/diffs/commits?baseVersion=$Commit&baseVersionType=commit&targetVersion=$In&targetVersionType=commit" + '&$top=1&api-version=7.1'
    $r = Invoke-Ado -Method Get -Url $url
    [string](Get-AdoField $r 'commonCommit') -ieq $Commit
}

# Accoda un run nuovo della stessa definizione sullo stesso ramo, con la stessa versione di sorgente e gli stessi parametri del
# run originale (il rilancio di un run fallito per infrastruttura, D51: rifa quello che e fallito, non un'altra cosa). Non e un
# deploy ne un'approvazione: e la stessa POST del pulsante "Run new". Un ramo che non e un ramo (la validazione di una PR,
# "PR #12") non si rilancia da qui. Restituisce l'id del run nuovo.
function Start-AdoRunRetry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][int]$DefinitionId, [Parameter(Mandatory)][string]$Branch,
        [string]$SourceVersion, $TemplateParameters = $null)
    if ($Branch -match '^PR #' -or [string]::IsNullOrWhiteSpace($Branch)) { throw "Start-AdoRilancioRun: '$Branch' non e un ramo, non rilancio niente" }
    $body = @{ definition = @{ id = $DefinitionId }; sourceBranch = "refs/heads/$Branch" }
    if (-not [string]::IsNullOrWhiteSpace($SourceVersion)) { $body['sourceVersion'] = $SourceVersion }
    if ($null -ne $TemplateParameters) {
        $t = @{}
        foreach ($p in @($TemplateParameters.PSObject.Properties)) { $t[$p.Name] = [string]$p.Value }
        if ($t.Count -gt 0) { $body['templateParameters'] = $t }
    }
    $r = Invoke-Ado -Method Post -Url "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds?api-version=7.1" -Body $body
    [int]$r.id
}

# La PR collegata alla card piu recente (la crea New-AdoPr con il collegamento al work item), con il suo stato, o
# $null. Serve quando il ramo non c'e piu, per esempio dopo il merge: la card la ricorda comunque.
# Un link (relazione Hyperlink) sulla card: la PR di GitHub collegata. Un link che c'e gia non si aggiunge due volte.
function Add-AdoCardLink {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$Url, [string]$Comment)
    $w = Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$($Id)?`$expand=relations&api-version=7.1"
    $relations = if ($w.PSObject.Properties['relations']) { @($w.relations) } else { @() }
    if (@($relations | Where-Object { $_ -and $_.rel -eq 'Hyperlink' -and [string]$_.url -eq $Url }).Count -gt 0) { return }
    $value = [ordered]@{ rel = 'Hyperlink'; url = $Url }
    if ($Comment) { $value.attributes = @{ comment = $Comment } }
    [void](Invoke-Ado -Method Patch -Url "$script:Org/_apis/wit/workitems/$($Id)?api-version=7.1" -ContentType 'application/json-patch+json' `
        -Body (ConvertTo-Json -InputObject @([ordered]@{ op = 'add'; path = '/relations/-'; value = $value }) -Depth 10 -Compress))
}

function Get-LinkedAdoPr {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$CardId)
    $w = Invoke-Ado -Method Get -Url "$script:Org/_apis/wit/workitems/$($CardId)?`$expand=relations&api-version=7.1"
    $relations = if ($w.PSObject.Properties['relations']) { @($w.relations) } else { @() }
    $ids = @($relations | Where-Object { $_ -and $_.rel -eq 'ArtifactLink' -and [string]$_.url -match '^vstfs:///Git/PullRequestId/.*%2[fF](\d+)$' } |
            ForEach-Object { [int]([regex]::Match([string]$_.url, '%2[fF](\d+)$').Groups[1].Value) } | Sort-Object)
    if ($ids.Count -eq 0) {
        # Le PR di GitHub sono collegate con un link sulla card (New-AdoPr): l'ultima, per numero.
        $gh = @($relations | Where-Object { $_ -and $_.rel -eq 'Hyperlink' } | ForEach-Object { ConvertFrom-GhPrUrl ([string]$_.url) } | Where-Object { $_ } | Sort-Object Id)
        if ($gh.Count -eq 0) { return $null }
        $last = $gh[-1]
        $where = Find-RepoFromGitHub $last.RepoGh
        if (-not $where) { throw "La card $CardId e collegata alla PR $($last.Id) di $($last.RepoGh), che non e un repo di config/mappa.json" }
        $p = Get-GhPrById $last.RepoGh $last.Id
        return [pscustomobject]@{ Id = [int]$p.number; State = (ConvertTo-GhPrState $p); Title = [string]$p.title
            Project = $where.Project; Repo = $where.Repo; Branch = [string](Get-Field (Get-Field $p 'head') 'ref')
            CommitMerge = $(if (Get-Field $p 'merge_commit_sha') { [string]$p.merge_commit_sha } else { $null }) }
    }
    $pr = Invoke-Ado -Method Get -Url "$script:Org/_apis/git/pullrequests/$($ids[-1])?api-version=7.1"
    [pscustomobject]@{ Id = [int]$pr.pullRequestId; State = [string]$pr.status; Title = [string]$pr.title
        Project = [string]$pr.repository.project.name; Repo = [string]$pr.repository.name; Branch = ([string]$pr.sourceRefName -replace '^refs/heads/', '')
        CommitMerge = $(if (Get-AdoField $pr 'lastMergeCommit') { [string](Get-AdoField (Get-AdoField $pr 'lastMergeCommit') 'commitId') } else { $null }) }
}

function Get-AdoCurrentUser {
    [CmdletBinding()]
    param()
    $r = Invoke-Ado -Method Get -Url "$script:Org/_apis/connectionData?api-version=7.1-preview"
    $u = $r.authenticatedUser
    $count = if ($u.PSObject.Properties['properties'] -and $u.properties.PSObject.Properties['Account']) { [string]$u.properties.Account.'$value' } else { $null }
    [pscustomobject]@{ Id = $u.id; Name = $u.providerDisplayName; Email = $count }
}

# ---- le pipeline di tutta l'organizzazione (solo lettura, per la vista) --------------------------------------------

# Un campo che puo mancare nella risposta (con StrictMode leggerlo direttamente rompe): il valore o $null.
function Get-AdoField($Object, [string]$Name) {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.PSObject.Properties[$Name].Value } else { $null }
}

# Una data di Azure DevOps in UTC: Invoke-RestMethod la da gia come DateTime, ma un testo ISO e ammesso.
function ConvertTo-DataUtc($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    $d = [datetime]::MinValue
    if ([datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { $d } else { $null }
}

# Dove e fermo un run in corso, dalla timeline: l'approvazione o la validazione manuale che aspetta (con la fase che la richiede) oppure la fase che gira.
# Ritorna @{ Approvazione = bool; Fase = nome o $null }.
function Get-RunPhase($Record) {
    $target = @{}
    $work = @($Record | Where-Object { (Get-AdoField $_ 'type') -eq 'Job' } | ForEach-Object { [string](Get-AdoField $_ 'workerName') } | Where-Object { $_ })
    foreach ($r in $Record) { $target["$(Get-AdoField $r 'id')"] = $r }
    $inProgress = { param($r, $type) (Get-AdoField $r 'type') -eq $type -and (Get-AdoField $r 'state') -eq 'inProgress' }
    # un'attesa di una persona: l'approvazione di un environment (Checkpoint.Approval) o il task ManualValidation di un job agentless
    $app = @($Record | Where-Object { (& $inProgress $_ 'Checkpoint.Approval') -or ((& $inProgress $_ 'Task') -and "$(Get-AdoField (Get-AdoField $_ 'task') 'name')" -eq 'ManualValidation') }) | Select-Object -First 1
    if ($app) {
        # si sale dai genitori (approvazione, checkpoint) fino alla fase che l'ha chiesta
        $r = $app
        for ($i = 0; $i -lt 6 -and $null -ne $r -and (Get-AdoField $r 'type') -ne 'Stage'; $i++) { $r = $target["$(Get-AdoField $r 'parentId')"] }
        return @{ Approval = $true; Phase = $(if ($r) { [string](Get-AdoField $r 'name') } else { $null }); Workers = $work }
    }
    # un controllo dell'environment in corso (lock esclusivo, finestra oraria, funzione esterna: un Checkpoint che non e
    # un'approvazione) senza job che girano: il run aspetta di partire, non occupa un agente
    if (@($Record | Where-Object { & $inProgress $_ 'Job' }).Count -eq 0) {
        $chk = @($Record | Where-Object { "$(Get-AdoField $_ 'type')" -like 'Checkpoint*' -and (Get-AdoField $_ 'state') -eq 'inProgress' }) | Select-Object -First 1
        if ($chk) {
            $r = $chk
            for ($i = 0; $i -lt 6 -and $null -ne $r -and (Get-AdoField $r 'type') -ne 'Stage'; $i++) { $r = $target["$(Get-AdoField $r 'parentId')"] }
            # se il controllo non sta sotto uno stage, lo stage in attesa e quello che non e ancora partito per primo
            if ($null -eq $r) { $r = @($Record | Where-Object { (Get-AdoField $_ 'type') -eq 'Stage' -and (Get-AdoField $_ 'state') -ne 'completed' } | Sort-Object { [int](Get-AdoField $_ 'order') }) | Select-Object -First 1 }
            return @{ Approval = $false; WaitingFor = 'controllo'; Phase = $(if ($r) { [string](Get-AdoField $r 'name') } else { $null }); Workers = $work }
        }
    }
    # un run "in corso" senza job che girano, con un job in attesa sotto uno stage gia partito: quel job aspetta un agente,
    # quindi per chi guarda il run e in coda (succede ai rilasci quando gli agenti sono tutti occupati)
    if (@($Record | Where-Object { & $inProgress $_ 'Job' }).Count -eq 0) {
        $aliveStage = @($Record | Where-Object { & $inProgress $_ 'Stage' } | ForEach-Object { [string](Get-AdoField $_ 'id') })
        $hold = @($Record | Where-Object { (Get-AdoField $_ 'type') -eq 'Job' -and (Get-AdoField $_ 'state') -eq 'pending' } | Where-Object {
                $r = $_
                for ($i = 0; $i -lt 4 -and $null -ne $r -and (Get-AdoField $r 'type') -ne 'Stage'; $i++) { $r = $target["$(Get-AdoField $r 'parentId')"] }
                $null -ne $r -and [string](Get-AdoField $r 'id') -in $aliveStage
            }) | Select-Object -First 1
        if ($hold) { return @{ Approval = $false; WaitingFor = 'agente'; Phase = [string](Get-AdoField $hold 'name'); Workers = $work } }
    }
    # un run mandato su Forgejo dal relay (PipelinesLocalWorkers) e in attesa di un posto sul runner: il job agentless e in
    # corso, ma il lavoro e in coda; il relay scrive la posizione nel nome del job ("Forgejo: in coda, 3" e il simbolo di grado)
    $fj = @($Record | Where-Object { (& $inProgress $_ 'Job') -and "$(Get-AdoField $_ 'name')" -match '^Forgejo: in coda(?:, (\d+)°)?$' }) | Select-Object -First 1
    if ($fj) {
        $pos = if ("$(Get-AdoField $fj 'name')" -match '(\d+)°') { [int]$Matches[1] } else { $null }
        return @{ Approval = $false; WaitingFor = 'forgejo'; Phase = [string](Get-AdoField $fj 'name'); Position = $pos; Workers = $work }
    }
    # lo stage "__default" e quello implicito delle pipeline senza stage: non dice niente, si mostra il job
    $stage = @($Record | Where-Object { (& $inProgress $_ 'Stage') -and "$(Get-AdoField $_ 'name')" -notlike '__*' }) | Select-Object -First 1
    $job = if (-not $stage) { @($Record | Where-Object { & $inProgress $_ 'Job' }) | Select-Object -First 1 } else { $null }
    $x = if ($stage) { $stage } else { $job }
    @{ Approval = $false; Phase = $(if ($x) { [string](Get-AdoField $x 'name') } else { $null }); Workers = $work }
}

# Su che agenti gira un run, dai nomi degli agenti dei suoi job (workerName della timeline): "Azure Pipelines N" e "Hosted Agent"
# sono i Microsoft-hosted (cloud), ogni altro nome e un agente nostro (interno); job su tutti e due = misto. La coda del run non
# basta: e il pool predefinito della pipeline, e lo YAML lo sostituisce (una build-ci in coda su "Hosted Ubuntu" gira su un agente interno).
function Get-AgentFromWorkers([string[]]$Names) {
    $n = @($Names | Where-Object { $_ } | Sort-Object -Unique)
    if ($n.Count -eq 0) { return @{ Agent = ''; Name = '' } }
    $cloud = @($n | Where-Object { $_ -like 'Azure Pipelines*' -or $_ -like 'Hosted Agent*' })
    $type = if ($cloud.Count -eq $n.Count) { 'cloud' } elseif ($cloud.Count -eq 0) { 'interno' } else { 'misto' }
    $names = @($n | Where-Object { $_ -notin $cloud }) + @(if ($cloud.Count) { 'Microsoft-hosted' })
    @{ Agent = $type; Name = ($names -join ', ') }
}

# Un run validato o costruito su Forgejo (sistema PipelinesLocalWorkers): il job e' agentless e resta in attesa, quindi non ha
# agenti; il relay mette alla run il tag forgejo-<runner>, con il runner che la esegue (dev-<nome.cognome> o condiviso).
function Get-AgentFromTag([string[]]$Tag) {
    $t = @($Tag | Where-Object { $_ -like 'forgejo-*' } | Select-Object -First 1)
    if ($t.Count -eq 0) { return @{ Agent = ''; Name = '' } }
    @{ Agent = 'forgejo'; Name = $t[0].Substring('forgejo-'.Length) }
}

# L'agente abituale di una pipeline, per i run che non hanno ancora (o non si legge) la timeline: quello dell'ultimo run concluso
# che ha girato davvero (fra gli ultimi cinque).
# Si ricorda per un'ora, per non leggere due volte al minuto le stesse timeline.
$script:DefinitionAgents = @{}
function Get-UsualAgent([string]$Project, [int]$DefinitionId, [datetime]$Now) {
    $k = "$Project/$DefinitionId"
    $c = $script:DefinitionAgents[$k]
    if ($c -and ($Now - $c.Read).TotalMinutes -lt 60) { return $c }
    $base = "$script:Org/$([uri]::EscapeDataString($Project))/_apis/build/builds"
    $v = @{ Agent = ''; Name = ''; Read = $Now }
    try {
        # il primo degli ultimi run conclusi che un agente l'ha preso davvero: un run annullato in coda non ha job con un agente
        $u = @((Invoke-Ado -Method Get -Url ($base + "?definitions=$DefinitionId&statusFilter=completed" + '&$top=5&api-version=7.1')).value)
        foreach ($r in $u) {
            $rec = @((Invoke-Ado -Method Get -Url "$base/$([int]$r.id)/timeline?api-version=7.1").records)
            $a = Get-AgentFromWorkers @($rec | Where-Object { (Get-AdoField $_ 'type') -eq 'Job' } | ForEach-Object { [string](Get-AdoField $_ 'workerName') })
            if ($a.Agent) { $v.Agent = $a.Agent; $v.Name = $a.Name; break }
        }
    }
    catch { }
    $script:DefinitionAgents[$k] = $v
    $v
}

# La posizione vera in coda, dalle richieste dei pool di agenti (scope vso.agentpools del PAT): per ogni build con un job non
# ancora assegnato a un agente, la posizione nel suo pool (ordine di accodamento, come la serve ADO) e il nome del pool.
# Ritorna @{ <build id> = @{ Posizione; Pool } }. Senza permesso, o se un pool non risponde, quel pool non c'e: niente numeri inventati.
function Get-AdoPoolQueue {
    $outcome = @{}
    try { $pool = @((Invoke-Ado -Method Get -Url "$script:Org/_apis/distributedtask/pools?api-version=7.1").value) } catch { return $outcome }
    foreach ($p in $pool) {
        try { $rq = @((Invoke-Ado -Method Get -Url "$script:Org/_apis/distributedtask/pools/$([int]$p.id)/jobrequests?completedRequestCount=0&api-version=7.1").value) }
        catch { continue }
        $hold = @($rq | Where-Object { -not (Get-AdoField $_ 'assignTime') -and -not (Get-AdoField $_ 'result') } |
            Sort-Object @{ e = { ConvertTo-DataUtc (Get-AdoField $_ 'queueTime') } }, @{ e = { [int64](Get-AdoField $_ 'requestId') } })
        $i = 0
        foreach ($r in $hold) {
            $i++
            $id = [int](Get-AdoField (Get-AdoField $r 'owner') 'id')
            if ($id -and -not $outcome.ContainsKey($id)) { $outcome[$id] = @{ Position = $i; Pool = [string](Get-AdoField $p 'name'); Hosted = ((Get-AdoField $p 'isHosted') -eq $true) } }
        }
    }
    $outcome
}

# Gli agenti dei pool interni (non ospitati da Microsoft), con lo stato e il lavoro che stanno facendo (scope vso.agentpools).
# I pool senza agenti non ci sono. Senza permesso, o se un pool non risponde, quel pool non c'e.
function Get-AdoPoolAgents {
    # -Errori: chi vuole sapere se la lettura e riuscita (il supervisore, D51) passa una lista, e ci trova cosa non si e letto. Senza,
    # niente cambia: un pool che non risponde non c'e, come per la vista.
    param([System.Collections.Generic.List[string]]$Errors)
    $out = [System.Collections.Generic.List[object]]::new()
    try { $pool = @((Invoke-Ado -Method Get -Url "$script:Org/_apis/distributedtask/pools?api-version=7.1").value | Where-Object { (Get-AdoField $_ 'isHosted') -ne $true }) }
    catch { if ($null -ne $Errors) { $Errors.Add("pool degli agenti: $($_.Exception.Message)") }; return @() }
    foreach ($p in $pool) {
        try { $ag = @((Invoke-Ado -Method Get -Url "$script:Org/_apis/distributedtask/pools/$([int]$p.id)/agents?includeAssignedRequest=true&api-version=7.1").value) }
        catch { if ($null -ne $Errors) { $Errors.Add("agenti del pool $(Get-AdoField $p 'name'): $($_.Exception.Message)") }; continue }
        if ($ag.Count -eq 0) { continue }
        $agents = foreach ($a in ($ag | Sort-Object { [string](Get-AdoField $_ 'name') })) {
            $rq = Get-AdoField $a 'assignedRequest'
            $work = $null
            if ($rq) {
                $own = Get-AdoField $rq 'owner'
                $url = [string](Get-AdoField (Get-AdoField (Get-AdoField $own '_links') 'web') 'href')
                $work = [pscustomobject]@{ BuildId = [int](Get-AdoField $own 'id'); Pipeline = [string](Get-AdoField (Get-AdoField $rq 'definition') 'name'); Url = $url }
            }
            [pscustomobject]@{ Name = [string](Get-AdoField $a 'name'); Online = ((Get-AdoField $a 'status') -eq 'online'); Enabled = ((Get-AdoField $a 'enabled') -ne $false); Work = $work }
        }
        $out.Add([pscustomobject]@{ Pool = [string](Get-AdoField $p 'name'); Agents = @($agents) })
    }
    @($out)
}

# Il tipo di un run: rilascio (orchestrator o pipeline di deploy/release), PR (validazione), CI (build), pianificato, manuale.
function Get-RunType([string]$Name, [string]$Reason, [bool]$Orchestrator) {
    if ($Orchestrator) { return 'rilascio' }
    if ($Reason -eq 'pullRequest') { return 'pr' }
    if ($Name -match '(?i)release|deploy|rilascio') { return 'rilascio' }
    if ($Reason -eq 'pullRequest' -or $Name -match '(?i)pr-validation|\bpr\b') { return 'pr' }
    if ($Reason -in 'individualCI', 'batchedCI' -or $Name -match '(?i)build-ci|\bci\b') { return 'ci' }
    if ($Reason -eq 'schedule') { return 'pianificato' }
    if ($Reason -eq 'manual') { return 'manuale' }
    'altro'
}

# I run di build/pipeline di TUTTI i progetti: quelli in corso, in coda o in attesa di approvazione e i falliti o annullati
# nelle ultime $Ore ore. Un progetto che non risponde non ferma gli altri: finisce in Errori. Solo GET.
# Stato di ogni run attivo: inCorso | inCoda | inAttesa (approvazione). La timeline si legge solo per i run in corso.
function Get-AdoBuildPipeline {
    [CmdletBinding()]
    param([int]$Hours = 24, [datetime]$Now = (Get-Date), [int]$LastOrchestrator = 5)
    $org = $script:Org
    $da = [uri]::EscapeDataString($Now.ToUniversalTime().AddHours(-$Hours).ToString('o'))
    $projects = @((Invoke-Ado -Method Get -Url ($org + '/_apis/projects?$top=500&api-version=7.1')).value | ForEach-Object { [string]$_.name })
    $active = [System.Collections.Generic.List[object]]::new(); $failed = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new(); $orch = [System.Collections.Generic.List[object]]::new()
    $new = {
        param($b, $p, $state, $phase, $workers = @(), [bool]$orchestrator = $false, [string]$waitingFor = '')
        $ref = Get-AdoField $b 'sourceBranch'
        $def = Get-AdoField $b 'definition'; $who = Get-AdoField $b 'requestedFor'
        # i componenti rilasciati dall'orchestratore: i parametri deploy* a true
        $tp = Get-AdoField $b 'templateParameters'
        $comp = @(if ($tp) { $tp.PSObject.Properties | Where-Object { $_.Name -like 'deploy*' -and "$($_.Value)" -eq 'true' } | ForEach-Object { $_.Name } })
        # dove gira: dagli agenti dei job (solo per i run di cui si legge la timeline); gli altri li completa l'agente abituale
        $ag = Get-AgentFromWorkers @($workers)
        $fj = Get-AgentFromTag @(Get-AdoField $b 'tags')
        if ($fj.Agent) { $ag = $fj }
        $start = if ($state -eq 'inCoda') { Get-AdoField $b 'queueTime' } else { Get-AdoField $b 'startTime' }
        if (-not $start) { $start = Get-AdoField $b 'queueTime' }
        [pscustomobject]@{
            Id = [int]$b.id; Project = $p; Pipeline = [string](Get-AdoField $def 'name'); Branch = ([string]$ref -replace '^refs/heads/', '' -replace '^refs/pull/(\d+)/merge$', 'PR #$1')
            Author = [string](Get-AdoField $who 'displayName'); State = $state; Phase = $phase
            Start = (ConvertTo-DataUtc $start); End = (ConvertTo-DataUtc (Get-AdoField $b 'finishTime'))
            Outcome = [string](Get-AdoField $b 'result'); Components = $comp; Pool = $ag.Name; Agent = $ag.Agent; EstimatedAgent = $false; WaitingFor = $waitingFor
            SourceVersion = [string](Get-AdoField $b 'sourceVersion'); TemplateParameters = $tp
            Numero = [string](Get-AdoField $b 'buildNumber'); DefinitionId = [int](Get-AdoField $def 'id')
            Type = (Get-RunType ([string](Get-AdoField $def 'name')) ([string](Get-AdoField $b 'reason')) $orchestrator); Url = (Get-AdoUrlBuild -Project $p -Id ([int]$b.id))
        }
    }
    foreach ($p in $projects) {
        $base = "$org/$([uri]::EscapeDataString($p))/_apis/build/builds"
        try {
            $alive = @((Invoke-Ado -Method Get -Url ($base + '?statusFilter=inProgress,notStarted,postponed&$top=100&api-version=7.1')).value)
            $closed = @((Invoke-Ado -Method Get -Url ($base + "?statusFilter=completed&resultFilter=failed,canceled&minTime=$da" + '&$top=100&api-version=7.1')).value)
        }
        catch { $errors.Add("${p}: $($_.Exception.Message)"); continue }
        # i release-orchestrator (cercati per nome, in ogni progetto) hanno il loro blocco: gli ultimi run, in corso o conclusi
        $idOrch = @()
        try { $idOrch = @((Invoke-Ado -Method Get -Url ($base -replace '/builds$', '/definitions?name=*orchestrator*&api-version=7.1')).value | Where-Object { $_.name -match 'orchestrator' } | ForEach-Object { [int]$_.id }) } catch { }
        if ($idOrch.Count -gt 0) {
            try {
                $ob = @((Invoke-Ado -Method Get -Url ($base + "?definitions=$($idOrch -join ',')&queryOrder=queueTimeDescending" + '&$top=' + $LastOrchestrator + '&api-version=7.1')).value)
                $ids = @($ob | ForEach-Object { [int]$_.id })
                $alive = @($alive | Where-Object { [int]$_.id -notin $ids }); $closed = @($closed | Where-Object { [int]$_.id -notin $ids })
                foreach ($b in $ob) {
                    $st = Get-AdoField $b 'status'
                    if ($st -eq 'completed') { $orch.Add((& $new $b $p 'concluso' $null @() $true)); continue }
                    if ($st -ne 'inProgress') { $orch.Add((& $new $b $p 'inCoda' $null @() $true)); continue }
                    $f = @{ Approval = $false; Phase = $null; Workers = @() }
                    try { $f = Get-RunPhase @((Invoke-Ado -Method Get -Url "$base/$([int]$b.id)/timeline?api-version=7.1").records) } catch { }
                    $orch.Add((& $new $b $p $(if ($f.Approval) { 'inAttesa' } elseif ($f['WaitingFor']) { 'inCoda' } else { 'inCorso' }) $f.Phase $f.Workers $true ([string]$f['WaitingFor'])))
                }
            }
            catch { $errors.Add("${p} (orchestrator): $($_.Exception.Message)") }
        }
        foreach ($b in $alive) {
            if ((Get-AdoField $b 'status') -ne 'inProgress') { $active.Add((& $new $b $p 'inCoda' $null)); continue }
            $f = @{ Approval = $false; Phase = $null; Workers = @() }
            try { $f = Get-RunPhase @((Invoke-Ado -Method Get -Url "$base/$([int]$b.id)/timeline?api-version=7.1").records) } catch { }
            $active.Add((& $new $b $p $(if ($f.Approval) { 'inAttesa' } elseif ($f['WaitingFor']) { 'inCoda' } else { 'inCorso' }) $f.Phase $f.Workers $false ([string]$f['WaitingFor'])))
            # in coda su Forgejo: la posizione la dice il relay, non le richieste dei pool ADO
            if ($f['Position']) { $active[$active.Count - 1] | Add-Member QueuePosition $f.Position -Force; $active[$active.Count - 1] | Add-Member QueuePool 'Forgejo' -Force }
        }
        foreach ($b in $closed) { $failed.Add((& $new $b $p 'concluso' $null)) }
    }
    # i run senza agenti letti (in coda, conclusi, o in corso ma senza job partiti): l'agente abituale della pipeline, segnato come stima
    foreach ($b in @(@($active) + @($orch) + @($failed) | Where-Object { -not $_.Agent -and $_.DefinitionId -gt 0 })) {
        $a = Get-UsualAgent $b.Project $b.DefinitionId $Now
        if ($a.Agent) { $b.Agent = $a.Agent; $b.Pool = $a.Name; $b.EstimatedAgent = $true }
    }
    # la posizione in coda la dice ADO (richieste dei pool); si chiede solo se c'e qualcosa in coda
    $inQueue = @(@($active) + @($orch) | Where-Object State -eq 'inCoda')
    if ($inQueue.Count -gt 0) {
        $queue = Get-AdoPoolQueue
        foreach ($b in $inQueue) {
            if (-not $queue.ContainsKey([int]$b.Id)) { continue }
            $q = $queue[[int]$b.Id]
            $b | Add-Member QueuePosition $q.Position -Force; $b | Add-Member QueuePool $q.Pool -Force
            # il pool in cui il run aspetta e certo: vale piu dell'agente abituale stimato dall'ultimo run concluso (un orchestrator
            # fa i primi stage su agenti cloud e il deploy su quelli interni: la stima diceva cloud mentre aspettava un agente interno)
            $b.Agent = $(if ($q.Hosted) { 'cloud' } else { 'interno' }); $b.Pool = $q.Pool; $b.EstimatedAgent = $false
        }
    }
    $f24 = @($failed | Sort-Object End -Descending)
    $limit = $Now.ToUniversalTime().AddHours(-$Hours)
    $orderedOrch = @(@($orch | Where-Object State -ne 'concluso' | Sort-Object Start) + @($orch | Where-Object State -eq 'concluso' | Sort-Object End -Descending))
    $all = @($active) + @($orch)
    $failedOrch = @($orch | Where-Object { $_.Outcome -eq 'failed' -and $_.End -and $_.End -ge $limit }).Count
    $agentsErrors = [System.Collections.Generic.List[string]]::new()
    $poolAgents = @(Get-AdoPoolAgents -Errors $agentsErrors)
    [pscustomobject]@{
        ReadAgents = ($agentsErrors.Count -eq 0); AgentsErrors = @($agentsErrors)
        Active = @($active | Sort-Object Start); Orchestrators = $orderedOrch; PoolAgents = $poolAgents; Failed = $f24; Errors = @($errors); Hours = $Hours
        InProgress = @($all | Where-Object State -eq 'inCorso').Count; InQueue = @($all | Where-Object State -eq 'inCoda').Count
        OnHold = @($all | Where-Object State -eq 'inAttesa').Count; FailedCount = (@($f24 | Where-Object Outcome -eq 'failed').Count + $failedOrch)
    }
}

Export-ModuleMember -Function Get-AdoFilePr, Get-AdoFileRepo, Get-AdoLastSuccessfulRun, Test-AdoCommitContained, Get-RepoSource, Find-RepoFromGitHub, Add-AdoCardLink, Get-AdoFailureReason, Start-AdoRunRetry, Get-AdoLastRun, Get-AdoPoolAgents, Get-AdoBuildPipeline, Get-AdoPrTextLimit, Set-AdoPrTitle, Get-AdoPrDescription, Set-AdoPrDescription, Start-AdoReevaluation, Get-LinkedAdoPr, Get-AdoBuildErrors, Get-AdoConsumptionFields, Get-AdoUrlCard, New-AdoCard, Get-ActiveAdoCards, Get-AdoCard, Set-AdoCard, Get-AdoStateHistory, Get-AdoComments,
    Add-AdoComment, Get-AdoPr, Get-AdoBranchPr, New-AdoPr, Complete-AdoPr, Start-AdoDeployTest, Get-AdoDeployParameters, Get-AdoCardBranch, Get-AdoRun, Get-AdoUrlBuild, Get-AdoUrlPr, Get-AdoCurrentUser, Get-AdoOrganizationUrl,
    New-AdoTask, Get-AdoTaskChildren, Get-AdoCardPredecessors, Set-AdoTaskState, Get-AdoFeature, Get-AdoFeatureChildren, Set-AdoFeatureState, Get-OpenAdoFeatures, Set-AdoRank
