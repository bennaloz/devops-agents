Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# Il codice sorgente su GitHub: rami e PR di un repo, per le aree di config/mappa.json con "source": "github".
# La board resta su Azure DevOps (Ado.psm1): qui non si legge ne si scrive nessuna card. Chi chiama non usa questo modulo
# direttamente: le funzioni di Ado.psm1 sui repo (Get-AdoPr, New-AdoPr, Complete-AdoPr, ...) guardano la sorgente dell'area
# e passano da qui, e restituiscono gli stessi oggetti per le due sorgenti.

$script:GitHubApi = 'https://api.github.com'
$script:GitHubWeb = 'https://github.com'
$script:TimeoutSec = 30
$script:ApiVersion = '2022-11-28'

# I file del token di GitHub, accanto ai PAT di Azure DevOps e con la stessa forma (pat-*.txt: l'hook deny-pat li copre).
# Il pieno (Contents e Pull requests in scrittura, Checks e Actions in lettura e scrittura) lo usa lo smistatore; quello in
# lettura le sessioni dei ruoli, come GH_TOKEN, per `gh pr view` o `gh run view --log-failed`.
function Get-GitHubFilePatPath([ValidateSet('smistatore', 'lettura')][string]$Type, [string]$ClaudeDir = (Join-Path $HOME '.claude')) {
    $name = if ($Type -eq 'smistatore') { 'pat-github.txt' } else { 'pat-github-lettura.txt' }
    Join-Path $ClaudeDir $name
}

function Get-GhHeader {
    $token = Read-FilePat (Get-GitHubFilePatPath 'smistatore')
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "Token di GitHub mancante: scrivilo in $(Get-GitHubFilePatPath 'smistatore') (un fine-grained PAT sui repo della mappa)"
    }
    @{ Authorization = "Bearer $token"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = $script:ApiVersion; 'User-Agent' = 'DevOps.Agents' }
}

function Invoke-Gh {
    param(
        [Parameter(Mandatory)][string]$Method,
        # il percorso dopo l'indirizzo delle API, con la barra iniziale: /repos/<owner>/<repo>/pulls
        [Parameter(Mandatory)][string]$Path,
        $Body = $null,
        [string]$Accept
    )
    $header = Get-GhHeader
    if ($Accept) { $header.Accept = $Accept }
    $url = "$script:GitHubApi$Path"
    $call = @{ Method = $Method; Uri = $url; Headers = $header; TimeoutSec = $script:TimeoutSec }
    if ($null -ne $Body) {
        $call.Body = $Body | ConvertTo-Json -Depth 10 -Compress
        $call.ContentType = 'application/json'
    }
    try { Invoke-RestMethod @call }
    catch {
        $msg = [string]$_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $errorBody = [string]$_.ErrorDetails.Message
            if ($errorBody.Length -gt 500) { $errorBody = $errorBody.Substring(0, 500) + '...' }
            $msg = "$msg - $errorBody"
        }
        $auth = [string]$header.Authorization
        foreach ($secret in @($auth, ($auth -replace '^Bearer ', ''))) { if ($secret) { $msg = $msg.Replace($secret, '***') } }
        throw "Chiamata a GitHub fallita ($Method $url): $msg"
    }
}

# owner/nome -> /repos/owner/nome, con le due parti controllate: un valore sbagliato in mappa.json si vede qui.
function Get-GhBaseRepo([string]$RepoGh) {
    if ($RepoGh -notmatch '^[\w.-]+/[\w.-]+$') { throw "githubRepo '$RepoGh' non e nella forma <owner>/<repo>" }
    "/repos/$RepoGh"
}

function Get-GhOwner([string]$RepoGh) { $RepoGh.Split('/')[0] }

# Lo stato di una PR di GitHub con i nomi di Azure DevOps, che usa chi decide: aperta = active, unita = completed,
# chiusa senza merge = abandoned.
function ConvertTo-GhPrState($Pr) {
    if ([string](Get-Field $Pr 'state') -eq 'open') { return 'active' }
    if (Get-Field $Pr 'merged_at') { return 'completed' }
    'abandoned'
}

function Get-GhHeadCommit($Pr) { [string](Get-Field (Get-Field $Pr 'head') 'sha') }

# Le PR del ramo verso la destinazione, di ogni stato, dalla piu recente.
function Get-GhPrsOfBranch([string]$RepoGh, [string]$Branch, [string]$Destination, [ValidateSet('all', 'open')][string]$State = 'all') {
    $head = [uri]::EscapeDataString("$(Get-GhOwner $RepoGh):$Branch")
    $r = Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/pulls?head=$head&base=$([uri]::EscapeDataString($Destination))&state=$State&per_page=100"
    @(@($r) | Where-Object { $_ } | Sort-Object { [int]$_.number } -Descending)
}

function Get-GhBranchPr([string]$RepoGh, [string]$Branch, [string]$Destination = 'develop') {
    @(Get-GhPrsOfBranch $RepoGh $Branch $Destination 'all' | ForEach-Object {
            [pscustomobject]@{ Id = [int]$_.number; State = (ConvertTo-GhPrState $_); SourceCommit = (Get-GhHeadCommit $_) }
        })
}

# Un controllo (check run o status) diventa verde / rossa / inCorso, come le valutazioni delle policy di Azure DevOps.
function Get-GhCheckOutcome($Check) {
    $state = [string](Get-Field $Check 'status')
    if (Get-Field $Check 'state') {
        # status classico (commit status API): success, failure, error, pending
        switch ([string]$Check.state) { 'success' { return 'verde' } { $_ -in 'failure', 'error' } { return 'rossa' } default { return 'inCorso' } }
    }
    if ($state -ne 'completed') { return 'inCorso' }
    switch ([string](Get-Field $Check 'conclusion')) {
        { $_ -in 'success', 'neutral', 'skipped' } { return 'verde' }
        { $_ -in 'failure', 'timed_out', 'cancelled', 'action_required', 'startup_failure' } { return 'rossa' }
        default { return 'inCorso' }
    }
}

# Da dove viene un controllo, dal suo link: un run di Azure Pipelines (buildId, il log lo legge Get-AdoErroriBuild) o un run di
# GitHub Actions (si rilancia con rerun-failed-jobs). Altrimenti niente: si vede il link e basta.
function Get-GhCheckOrigin($Check) {
    $url = [string](@((Get-Field $Check 'details_url'), (Get-Field $Check 'target_url'), (Get-Field $Check 'html_url')) | Where-Object { $_ } | Select-Object -First 1)
    $build = [regex]::Match($url, '[?&]buildId=(\d+)')
    $run = [regex]::Match($url, '/actions/runs/(\d+)')
    [pscustomobject]@{
        Url        = $url
        BuildIdAdo = if ($build.Success) { [int]$build.Groups[1].Value } else { $null }
        RunActions = if ($run.Success) { [long]$run.Groups[1].Value } else { $null }
    }
}

# Tutti i controlli sul commit di testa: i check run (Actions, Azure Pipelines, altre app) e gli status classici.
# Su GitHub un controllo e sempre legato a un commit: un esito vecchio non vale per un push nuovo, da solo.
function Get-GhChecks([string]$RepoGh, [string]$Commit) {
    $base = Get-GhBaseRepo $RepoGh
    $cr = Invoke-Gh -Method Get -Path "$base/commits/$Commit/check-runs?per_page=100"
    $st = Invoke-Gh -Method Get -Path "$base/commits/$Commit/status"
    @(@(Get-Field $cr 'check_runs') + @(Get-Field $st 'statuses') | Where-Object { $_ })
}

# La PR attiva del ramo con la sua validazione, nella stessa forma di Get-AdoPr: Id, Stato, Validazione (verde, rossa, inCorso,
# conflitti, assente), BuildId (solo per un controllo di Azure Pipelines), UrlLog, UltimoCommit. In piu RunActions, il run di
# GitHub Actions del controllo scelto.
function Get-GhPr([string]$RepoGh, [string]$Branch, [switch]$AlsoCompleted, [string]$Destination = 'develop') {
    $foundVersions = @(Get-GhPrsOfBranch $RepoGh $Branch $Destination $(if ($AlsoCompleted) { 'all' } else { 'open' }))
    $pr = $foundVersions | Where-Object { (ConvertTo-GhPrState $_) -eq 'active' } | Select-Object -First 1
    if (-not $pr -and $AlsoCompleted) {
        $unit = $foundVersions | Where-Object { (ConvertTo-GhPrState $_) -eq 'completed' } | Select-Object -First 1
        if ($unit) {
            return [pscustomobject]@{ Id = [int]$unit.number; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = (Get-GhHeadCommit $unit); RunActions = $null
                # D61: il commit di merge in develop serve a riconoscere il deploy di develop che contiene la card
                CommitMerge = $(if (Get-Field $unit 'merge_commit_sha') { [string]$unit.merge_commit_sha } else { $null }) }
        }
    }
    if (-not $pr) { return $null }

    # L'elenco non porta mergeable: si rilegge la PR. null = GitHub lo sta ancora calcolando.
    $pr = Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/pulls/$([int]$pr.number)"
    $head = Get-GhHeadCommit $pr
    $mergeable = Get-Field $pr 'mergeable'
    $mergeState = [string](Get-Field $pr 'mergeable_state')

    $outcomes = @(foreach ($c in (Get-GhChecks $RepoGh $head)) {
            $o = Get-GhCheckOrigin $c
            [pscustomobject]@{ Validation = (Get-GhCheckOutcome $c); BuildId = $o.BuildIdAdo; RunActions = $o.RunActions; Url = $o.Url }
        })
    $chosen = $null
    if ($mergeState -eq 'dirty' -or $mergeable -eq $false) { $validation = 'conflitti' }
    else {
        $inProgress = @($outcomes | Where-Object Validation -eq 'inCorso')
        $failures = @($outcomes | Where-Object Validation -eq 'rossa')
        if ($inProgress.Count -gt 0) { $validation = 'inCorso'; $chosen = $inProgress[-1] }
        elseif ($failures.Count -gt 0) { $validation = 'rossa'; $chosen = $failures[-1] }
        elseif ($null -eq $mergeable -or $mergeState -eq 'unknown') { $validation = 'inCorso' }
        else { $validation = 'verde'; if ($outcomes.Count -gt 0) { $chosen = $outcomes[-1] } }
    }
    [pscustomobject]@{
        Id           = [int]$pr.number
        State        = 'active'
        Validation  = $validation
        BuildId      = if ($chosen) { $chosen.BuildId } else { $null }
        UrlLog       = if ($chosen -and $chosen.Url) { $chosen.Url } else { $null }
        LastCommit = $head
        RunActions   = if ($chosen) { $chosen.RunActions } else { $null }
    }
}

# Apre la PR e restituisce numero e indirizzo. Con una card, AB#<id> nella descrizione: se sul repo c'e l'app Azure Boards
# la PR compare anche sulla card; il collegamento che usa lo smistatore e il link che aggiunge Ado.psm1.
function New-GhPr([string]$RepoGh, [string]$Branch, [string]$Title, [string]$Description, [int]$CardId = 0, [string]$Destination = 'develop') {
    $body = if ($CardId -gt 0) { "$Description`n`nAB#$CardId" } else { $Description }
    $r = Invoke-Gh -Method Post -Path "$(Get-GhBaseRepo $RepoGh)/pulls" -Body @{ title = $Title; head = $Branch; base = $Destination; body = $body }
    [pscustomobject]@{ Id = [int]$r.number; Url = [string]$r.html_url }
}

function Get-GhPrById([string]$RepoGh, [int]$Id) { Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/pulls/$Id" }

function Get-GhPrDescription([string]$RepoGh, [int]$Id) { [string](Get-Field (Get-GhPrById $RepoGh $Id) 'body') }

function Set-GhPr([string]$RepoGh, [int]$Id, [hashtable]$Fields) {
    [void](Invoke-Gh -Method Patch -Path "$(Get-GhBaseRepo $RepoGh)/pulls/$Id" -Body $Fields)
}

# Merge con merge commit (come noFastForward su Azure DevOps: Remove-WorktreeCard riconosce il ramo assorbito con
# merge-base --is-ancestor) sul commit verificato, poi cancella il ramo sorgente. Un ramo gia cancellato da GitHub
# (l'opzione del repo) non e un errore.
function Complete-GhPr([string]$RepoGh, [int]$Id, [string]$Commit) {
    $pr = Get-GhPrById $RepoGh $Id
    if (-not $Commit) { $Commit = Get-GhHeadCommit $pr }
    $base = Get-GhBaseRepo $RepoGh
    [void](Invoke-Gh -Method Put -Path "$base/pulls/$Id/merge" -Body @{ merge_method = 'merge'; sha = $Commit })
    $branch = [string](Get-Field (Get-Field $pr 'head') 'ref')
    if ($branch) {
        try { [void](Invoke-Gh -Method Delete -Path "$base/git/refs/heads/$branch") } catch { Write-Verbose "ramo $branch non cancellato: $_" }
    }
}

# I controlli rossi della PR attiva del ramo da rilanciare: i run di GitHub Actions li rilancia qui (rerun-failed-jobs, una volta
# per run), le build di Azure Pipelines le restituisce a chi chiama, che le rilancia con il PAT di Azure DevOps.
# Su GitHub non ci sono validazioni scadute: con -Scadute non c'e niente da fare.
function Start-GhReevaluation([string]$RepoGh, [string]$Branch, [switch]$Expired, [string]$Destination = 'develop') {
    $empty = [pscustomobject]@{ Actions = 0; BuildAdo = @() }
    if ($Expired) { return $empty }
    $pr = Get-GhPrsOfBranch $RepoGh $Branch $Destination 'open' | Select-Object -First 1
    if (-not $pr) { return $empty }
    $redChecks = @(Get-GhChecks $RepoGh (Get-GhHeadCommit $pr) | Where-Object { (Get-GhCheckOutcome $_) -eq 'rossa' } | ForEach-Object { Get-GhCheckOrigin $_ })
    $run = @($redChecks | Where-Object RunActions | ForEach-Object RunActions | Sort-Object -Unique)
    foreach ($id in $run) { [void](Invoke-Gh -Method Post -Path "$(Get-GhBaseRepo $RepoGh)/actions/runs/$id/rerun-failed-jobs") }
    [pscustomobject]@{ Actions = $run.Count; BuildAdo = @($redChecks | Where-Object BuildIdAdo | ForEach-Object BuildIdAdo | Sort-Object -Unique) }
}

# I nomi dei rami su origin che cominciano con il prefisso dato (heads/feature/42 trova feature/42 e feature/42-titolo).
function Get-GhBranches([string]$RepoGh, [string]$Prefix) {
    $r = Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/git/matching-refs/heads/$Prefix"
    @(@($r) | Where-Object { $_ } | ForEach-Object { [string](Get-Field $_ 'ref') -replace '^refs/heads/', '' })
}

# Il contenuto di un file del repo sul ramo dato (lo YAML di una pipeline di Azure Pipelines che costruisce un repo GitHub).
function Get-GhFile([string]$RepoGh, [string]$Path, [string]$Branch) {
    $p = (($Path.TrimStart('/') -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    [string](Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/contents/$($p)?ref=$([uri]::EscapeDataString($Branch))" -Accept 'application/vnd.github.raw+json')
}

# D62: i file toccati da una PR (anche il nome di prima di un rinominato), per il controllo del recinto. Una pagina da 100
# alla volta: GitHub ne restituisce al massimo 3000.
function Get-GhPrFiles([string]$RepoGh, [int]$Id) {
    $file = [System.Collections.Generic.List[string]]::new()
    $page = 1
    do {
        $entries = @(@(Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/pulls/$Id/files?per_page=100&page=$page") | Where-Object { $_ })
        foreach ($v in $entries) { foreach ($p in @((Get-Field $v 'filename'), (Get-Field $v 'previous_filename'))) { if ($p) { $file.Add([string]$p) } } }
        $page++
    } while ($entries.Count -ge 100)
    @($file | Select-Object -Unique)
}

# D61: vero se Commit e contenuto in In (e un suo antenato, o e lui): il confronto di GitHub fra i due dice ahead o identical.
function Test-GhCommitContained([string]$RepoGh, [string]$Commit, [string]$In) {
    if ($Commit -ieq $In) { return $true }
    $r = Invoke-Gh -Method Get -Path "$(Get-GhBaseRepo $RepoGh)/compare/$Commit...$In"
    [string](Get-Field $r 'status') -in 'ahead', 'identical'
}

function Get-GhPrUrl([string]$RepoGh, [int]$Id) { "$script:GitHubWeb/$RepoGh/pull/$Id" }

# Il link alla PR salvato sulla card (relazione Hyperlink): repo e numero, o null se non e una PR di GitHub.
function ConvertFrom-GhPrUrl([string]$Url) {
    $m = [regex]::Match($Url, '^https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)/?$')
    if (-not $m.Success) { return $null }
    [pscustomobject]@{ RepoGh = $m.Groups[1].Value; Id = [int]$m.Groups[2].Value }
}

Export-ModuleMember -Function Get-GitHubFilePatPath, Get-GhHeader, Invoke-Gh, ConvertTo-GhPrState, Get-GhBranchPr, Get-GhCheckOutcome,
    Get-GhCheckOrigin, Get-GhChecks, Get-GhPr, New-GhPr, Get-GhPrById, Get-GhPrDescription, Set-GhPr, Complete-GhPr, Start-GhReevaluation,
    Get-GhBranches, Get-GhFile, Get-GhPrUrl, ConvertFrom-GhPrUrl, Test-GhCommitContained, Get-GhPrFiles
