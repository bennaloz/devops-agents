Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# Il worktree di una card: una cartella isolata, creata sempre da origin/develop con git -C sulla copia principale del
# repo (la cartella della voce di config/mappa.json), che non si tocca mai. Nessuna scrittura su Azure DevOps.

$script:WorktreeRoot = 'C:\develop\GIT\_wt'
$script:SlugWords = 5

function Invoke-Git([string]$Folder, [string[]]$Arguments, [switch]$AllowError) {
    # stderr di git e informazione, non un errore PowerShell: la decisione la prende il codice di uscita.
    $ErrorActionPreference = 'Continue'
    # Nessun prompt di credenziali: un giro non scritto per aspettare una persona resterebbe appeso e fermerebbe tutte
    # le card. Senza credenziali git fallisce e la card va in on-hold.
    $prima = @{}
    foreach ($name in 'GIT_TERMINAL_PROMPT', 'GCM_INTERACTIVE') { $prima[$name] = [Environment]::GetEnvironmentVariable($name) }
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
    try {
        $out = & git -C $Folder @Arguments 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        foreach ($name in $prima.Keys) { [Environment]::SetEnvironmentVariable($name, $prima[$name]) }
    }
    if ($AllowError) { return [pscustomobject]@{ Code = $code; Output = (@($out) -join "`n") } }
    if ($code -ne 0) { throw "git $($Arguments -join ' ') in ${Folder} e fallito: $(@($out) -join ' ')" }
    (@($out) -join "`n").Trim()
}

# Le prime cinque parole del titolo, minuscole, senza accenti, unite da trattini.
function ConvertTo-TitleSlug([string]$Title) {
    $withoutAccents = (-join ($Title.Normalize([Text.NormalizationForm]::FormD).ToCharArray() |
            Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })).ToLowerInvariant()
    $words = @($withoutAccents -split '[^a-z0-9]+' | Where-Object { $_ })
    (@($words | Select-Object -First $script:SlugWords)) -join '-'
}

function Get-CardBranch($Card) {
    $prefix = if ("$($Card.Type)" -eq 'Bug') { 'fix' } else { 'feature' }
    $slug = ConvertTo-TitleSlug "$($Card.Title)"
    if ($slug) { "$prefix/$($Card.Id)-$slug" } else { "$prefix/$($Card.Id)" }
}

# Il ramo della funzionalita (D52): feature/f<id Feature>-<slug>, o bugfix/f<id>-<slug> se la Feature ha il tag bug (il nome del tag
# lo da chi chiama, da stati.json). Prefissi e forma f<id> stanno in Comune. Il prefisso e il titolo possono cambiare dopo la
# creazione: la ricerca e per id.
function Get-FeatureGroupBranchName($Feature, [Parameter(Mandatory)][string]$TagBug) {
    $prefix = Get-FeatureGroupBranchPrefix -Correction:(@($Feature.Tag) -contains $TagBug)
    $abbreviation = Get-FeatureGroupAbbreviation ([int]$Feature.Id)
    $slug = ConvertTo-TitleSlug "$($Feature.Title)"
    if ($slug) { "$prefix/$abbreviation-$slug" } else { "$prefix/$abbreviation" }
}

# Il ramo della funzionalita pubblicato su origin, trovato per id come New-WorktreeDaRemoto cerca il ramo di una card, dopo un fetch;
# null se non c'e. Piu di uno: errore, quale valga lo decide una persona. Serve a Publish-RamoFunzionalita, che deve sapere com'e
# origin adesso: per leggerlo in un giro senza toccare la copia principale c'e Get-AdoRamoCard -FeatureId (REST).
function Find-FeatureGroupBranch {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Main, [Parameter(Mandatory)][int]$IdFeature)
    Invoke-Git $Main 'fetch', '--prune', 'origin' | Out-Null
    $folders = @(Get-FeatureGroupBranchPrefixes | ForEach-Object { "refs/remotes/origin/$_/" })
    $remotes = @((Invoke-Git $Main (@('for-each-ref', '--format=%(refname:short)') + $folders)) -split "`n" |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -match (Get-FeatureGroupBranchRegex $IdFeature -Root 'origin/') })
    if ($remotes.Count -gt 1) { throw "Su origin c'e piu di un ramo della funzionalita ${IdFeature}: $($remotes -join ', '). Quale continuare lo decide una persona" }
    if ($remotes.Count -eq 1) { return $remotes[0].Substring('origin/'.Length) }
    $null
}

# Il ramo della funzionalita su origin: se Find- non lo trova lo crea da origin/develop e lo pubblica, senza ramo locale (la
# copia principale non si tocca). Un push rifiutato perche il ramo esiste gia (un altro smistatore e arrivato prima) non e un
# errore: fetch e si usa quello. Se anche dopo il fetch il ramo non c'e, il rifiuto e un errore vero. Restituisce il nome del ramo.
function Publish-FeatureGroupBranch {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Main, [Parameter(Mandatory)]$Feature, [Parameter(Mandatory)][string]$TagBug)
    $found = Find-FeatureGroupBranch -Main $Main -IdFeature ([int]$Feature.Id)
    if ($found) { return $found }
    $branch = Get-FeatureGroupBranchName $Feature -TagBug $TagBug
    $push = Invoke-Git $Main 'push', 'origin', "refs/remotes/origin/develop:refs/heads/$branch" -AllowError
    if ($push.Code -eq 0) { return $branch }
    $found = Find-FeatureGroupBranch -Main $Main -IdFeature ([int]$Feature.Id)
    if ($found) { return $found }
    throw "git push del ramo $branch della funzionalita $($Feature.Id) rifiutato: $($push.Output)"
}

# Con -Base (D52, il ramo della funzionalita) il ramo della card nasce con -B da origin/<base>, o da origin/<ramo della card> se e gia
# pubblicato (mai da un ramo locale). Un ramo locale rimasto da un tentativo di prima si riporta li solo se un ref remoto lo contiene:
# con commit non pubblicati ci si ferma. Senza base nasce da origin/develop.
function New-WorktreeCard {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)]$Card, [string]$WorktreeRoot = $script:WorktreeRoot, [string]$Base)

    $folder = Join-Path (Join-Path $WorktreeRoot ([string]$AreaEntry.repo)) "card-$($Card.Id)"
    if (Test-Path -LiteralPath $folder) {
        # gia creato: si restituisce quello che c'e, con il ramo che ha davvero
        return [pscustomobject]@{ Folder = $folder; Branch = (Invoke-Git $folder 'branch', '--show-current') }
    }
    $branch = Get-CardBranch $Card
    $main = [string]$AreaEntry.folder
    # Con la base si pota (--prune): il ramo della card gia unito e cancellato da Azure DevOps resterebbe come ref remoto vecchio, e il
    # worktree ripartirebbe da lui invece che dalla base. Senza base resta com'e.
    Invoke-Git $main $(if ($Base) { 'fetch', '--prune', 'origin' } else { 'fetch', 'origin' }) | Out-Null
    if ($Base) {
        # Come New-WorktreeDaRemoto: un ramo locale della card con commit che nessun ref remoto contiene e lavoro non pubblicato, e -B
        # lo butterebbe via. Si riparte dal ramo della card su origin se c'e (il lavoro gia fatto), altrimenti dalla base.
        if ((Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/heads/$branch" -AllowError).Code -eq 0) {
            $tip = Invoke-Git $main 'rev-parse', "refs/heads/$branch"
            if (-not (Invoke-Git $main 'for-each-ref', '--contains', $tip, 'refs/remotes/')) {
                throw "Il ramo locale $branch ha commit non pubblicati (nessun ramo remoto li contiene): non lo riporto alla base $Base"
            }
        }
        $fromRemote = (Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/remotes/origin/$branch" -AllowError).Code -eq 0
        $departure = if ($fromRemote) { "origin/$branch" } else { "origin/$Base" }
        Invoke-Git $main 'worktree', 'add', '--no-track', '-B', $branch, $folder, $departure | Out-Null
        return [pscustomobject]@{ Folder = $folder; Branch = $branch }
    }
    $exists = (Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/heads/$branch" -AllowError).Code -eq 0
    if ($exists) { Invoke-Git $main 'worktree', 'add', $folder, $branch | Out-Null }
    else { Invoke-Git $main 'worktree', 'add', '--no-track', '-b', $branch, $folder, 'origin/develop' | Out-Null }
    [pscustomobject]@{ Folder = $folder; Branch = $branch }
}

# Il worktree di una card presa in carico da un altro PC: il lavoro e sul ramo della card pubblicato su origin, che si
# trova per id (feature/<id>-... o fix/<id>-...), non per titolo, che nel frattempo puo essere cambiato. Un ramo locale
# con lo stesso nome si porta al remoto solo se non ha commit non pubblicati: altrimenti ci si ferma.
function New-WorktreeFromRemote {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)]$Card, [string]$WorktreeRoot = $script:WorktreeRoot)

    $folder = Join-Path (Join-Path $WorktreeRoot ([string]$AreaEntry.repo)) "card-$($Card.Id)"
    $id = [int]$Card.Id
    if (Test-Path -LiteralPath $folder) {
        # gia creato: va bene solo se e sul ramo di questa card
        $currentBranch = Invoke-Git $folder 'branch', '--show-current'
        if ($currentBranch -notmatch "^(feature|fix)/$id(-.*)?$") { throw "La cartella $folder e sul ramo '$currentBranch', che non e della card ${id}: non la uso" }
        return [pscustomobject]@{ Folder = $folder; Branch = $currentBranch }
    }
    $main = [string]$AreaEntry.folder
    Invoke-Git $main 'fetch', '--prune', 'origin' | Out-Null
    $remotes = @((Invoke-Git $main 'for-each-ref', '--format=%(refname:short)', 'refs/remotes/origin/feature/', 'refs/remotes/origin/fix/') -split "`n" |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -match "^origin/(feature|fix)/$id(-.*)?$" })
    # nessun ramo pubblicato: non c'e lavoro da riprendere, decide chi chiama (ripartire da develop, o la PR e gia unita)
    if ($remotes.Count -eq 0) { return $null }
    if ($remotes.Count -gt 1) { throw "Su origin c'e piu di un ramo della card ${id}: $($remotes -join ', '). Quale continuare lo decide una persona" }
    $remote = $remotes[0]
    $branch = $remote.Substring('origin/'.Length)
    $local = (Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/heads/$branch" -AllowError).Code -eq 0
    if ($local -and (Invoke-Git $main 'merge-base', '--is-ancestor', "refs/heads/$branch", $remote -AllowError).Code -ne 0) {
        throw "Il ramo locale $branch ha commit non pubblicati che $remote non contiene: non lo sovrascrivo"
    }
    Invoke-Git $main 'worktree', 'add', '-B', $branch, $folder, $remote | Out-Null
    [pscustomobject]@{ Folder = $folder; Branch = $branch }
}

# Il worktree della card di chiusura (D52): in sola lettura, nella cartella standard delle card, detached su origin/<ramo della funzionalita>.
# Senza un ramo suo nessun commit si puo pubblicare per sbaglio. Lo crea chi lancia un ruolo che deve leggere il codice (il collaudatore)
# e a ogni lancio lo riporta a origin/<ramo> aggiornato (fetch --prune e checkout --detach --force): una sorella entrata nel ramo si
# vede, e cio che un ruolo ha toccato nei file tracciati non resta. Lo toglie Remove-WorktreeCard in Ready to release.
function Update-ClosingWorktree {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)]$Card, [Parameter(Mandatory)][string]$Branch, [string]$WorktreeRoot = $script:WorktreeRoot)
    $folder = Join-Path (Join-Path $WorktreeRoot ([string]$AreaEntry.repo)) "card-$($Card.Id)"
    $main = [string]$AreaEntry.folder
    Invoke-Git $main 'fetch', '--prune', 'origin' | Out-Null
    if ((Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/remotes/origin/$Branch" -AllowError).Code -ne 0) {
        throw "Su origin non c'e il ramo $Branch della funzionalita: il worktree della card di chiusura $($Card.Id) non si puo creare"
    }
    if (Test-Path -LiteralPath $folder) {
        $registered = Get-RegisteredWorktree $main $folder
        if (-not $registered) { throw "La cartella '$folder' non e un worktree di ${main}: non la uso per la card di chiusura" }
        if ($registered.Branch) { throw "Il worktree $folder e sul ramo '$($registered.Branch)', non e detached: non e quello della card di chiusura, non lo uso" }
        Invoke-Git $folder 'checkout', '--detach', '--force', "origin/$Branch" | Out-Null
    }
    else { Invoke-Git $main 'worktree', 'add', '--detach', $folder, "origin/$Branch" | Out-Null }
    [pscustomobject]@{ Folder = $folder; Branch = $null }
}

function ConvertTo-ComparablePath([string]$Path) {
    [IO.Path]::GetFullPath($Path).Replace('\', '/').TrimEnd('/').ToLowerInvariant()
}

# Il worktree collegato che git elenca con quel percorso, o $null: un clone, o una cartella qualunque, non c'e.
# Il primo blocco di `worktree list` e la copia principale, che non e mai un worktree collegato.
function Get-RegisteredWorktree([string]$Main, [string]$Folder) {
    $lines = (Invoke-Git $Main 'worktree', 'list', '--porcelain') -split "`n"
    $entries = @(); $current = $null
    foreach ($line in $lines) {
        $line = $line.TrimEnd("`r")
        if ($line -like 'worktree *') { $current = @{ Path = $line.Substring(9); Branch = $null }; $entries += , $current }
        elseif ($line -like 'branch *' -and $current) { $current.Branch = $line.Substring(7) }
    }
    $want = ConvertTo-ComparablePath $Folder
    $foundVersion = @($entries | Select-Object -Skip 1 | Where-Object { (ConvertTo-ComparablePath $_.Path) -eq $want }) | Select-Object -First 1
    if ($foundVersion) { [pscustomobject]$foundVersion }
}

# Rimuove worktree e ramo locale di una card. Si rifiuta se il worktree ha lavoro non salvato. Il ramo locale si
# cancella solo se origin/<destinazione> lo contiene (dopo un fetch; la destinazione e develop, o il ramo della funzionalita D52): git branch -d confronta col develop locale, che puo
# essere vecchio. Il ramo remoto lo cancella Azure DevOps al completamento della PR.
function Remove-WorktreeCard {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)][int]$Id, [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$Folder, [string]$WorktreeRoot = $script:WorktreeRoot,
        # card ceduta a un collega: il ramo locale si toglie anche se non e in develop, purche un ramo remoto lo contenga.
        # Rimasto, al ritorno della card bloccherebbe la presa in carico se il collega ha riscritto il ramo.
        [switch]$DeletePublishedBranch,
        # il ramo in cui la PR della card e stata unita (D52: il ramo della funzionalita)
        [string]$Destination = 'develop'
    )
    # Si rimuove una cosa sola: il worktree della card, nel posto in cui lo crea New-WorktreeCard. Qualunque altra
    # cartella (un clone, il worktree di un altra card o di Titolare) e rifiutata, anche se sta sotto la radice.
    $expected = Join-Path (Join-Path $WorktreeRoot ([string]$AreaEntry.repo)) "card-$Id"
    if ((ConvertTo-ComparablePath $Folder) -ne (ConvertTo-ComparablePath $expected)) {
        throw "La cartella '$Folder' non e il worktree della card ${Id}, che sta in '$expected': non la rimuovo"
    }
    $main = [string]$AreaEntry.folder
    # Il fetch prima di tutto: serve a sapere cosa e pubblicato, e --prune toglie i riferimenti ai rami che Azure
    # DevOps ha cancellato al completamento della PR (uno per card, altrimenti).
    Invoke-Git $main 'fetch', '--prune', 'origin' | Out-Null
    $detached = $false
    if (Test-Path -LiteralPath $Folder) {
        $registered = Get-RegisteredWorktree $main $Folder
        if (-not $registered) {
            throw "La cartella '$Folder' non e un worktree di ${main} (git worktree list non la elenca): non la rimuovo"
        }
        # D52: un worktree detached e quello della card di chiusura, in sola lettura (Update-WorktreeChiusura): non ha un ramo suo ne lavoro da
        # salvare, e il ramo $Ramo e quello della funzionalita, che non e suo e non si cancella.
        $detached = -not $registered.Branch
        if (-not $detached -and $registered.Branch -ne "refs/heads/$Branch") {
            throw "Il worktree $Folder e sul ramo '$($registered.Branch)', non su '$Branch': non lo rimuovo"
        }
        if (-not $detached) {
            if (Invoke-Git $Folder 'status', '--porcelain') {
                throw "Il worktree $Folder ha lavoro non salvato (git status non e vuoto): non lo rimuovo"
            }
            # Commit non pubblicati: il ramo non e contenuto in nessun ramo remoto (ne in origin/<destinazione> dopo il merge).
            $tip = Invoke-Git $main 'rev-parse', "refs/heads/$Branch"
            if (-not (Invoke-Git $main 'for-each-ref', '--contains', $tip, 'refs/remotes/')) {
                throw "Il ramo $Branch ha commit non pubblicati (nessun ramo remoto li contiene): non rimuovo il worktree $Folder"
            }
        }
        # Stato pulito e commit pubblicati: restano al piu file ignorati (node_modules, bin, obj) che git non toglie sempre.
        [void](Invoke-Git $main $(if ($detached) { 'worktree', 'remove', '--force', $Folder } else { 'worktree', 'remove', $Folder }) -AllowError)
        if (Get-RegisteredWorktree $main $Folder) {
            throw "git non e riuscito a togliere il worktree $Folder, che risulta ancora registrato: non cancello la cartella"
        }
        # Non piu registrato: quello che resta sono gli avanzi ignorati da git.
        if (Test-Path -LiteralPath $Folder) { Remove-Item -LiteralPath $Folder -Recurse -Force }
    }
    Invoke-Git $main 'worktree', 'prune' | Out-Null

    $deleted = $false
    $present = -not $detached -and (Invoke-Git $main 'rev-parse', '--verify', '--quiet', "refs/heads/$Branch" -AllowError).Code -eq 0
    $published = $present -and $DeletePublishedBranch -and [bool](Invoke-Git $main 'for-each-ref', '--contains', "refs/heads/$Branch", 'refs/remotes/')
    if ($present -and ($published -or (Invoke-Git $main 'merge-base', '--is-ancestor', $Branch, "origin/$Destination" -AllowError).Code -eq 0)) {
        Invoke-Git $main 'branch', '-D', $Branch | Out-Null
        $deleted = $true
    }
    [pscustomobject]@{ Folder = $Folder; Branch = $Branch; DeletedBranch = $deleted }
}

# L'impronta di un worktree: ramo, commit di testa, elenco di git status e hash del diff dei file gia modificati. Due
# impronte uguali dicono che fra l'una e l'altra nessuno ha scritto un file tracciato o nuovo, ne fatto un commit, ne
# cambiato ramo. I file che git ignora (bin, obj, node_modules) non contano: una build o un giro di test li producono
# per mestiere. Sono solo stringhe, perche l'impronta si salva nello stato fra un giro e l'altro.
function Get-WorktreeFingerprint {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Folder)
    # git status va letto senza il Trim di Invoke-Git: le sue righe cominciano con uno spazio che fa parte del codice
    $state = Invoke-Git $Folder 'status', '--porcelain' -AllowError
    if ($state.Code -ne 0) { throw "git status in ${Folder} e fallito: $($state.Output)" }
    $diff = Invoke-Git $Folder 'diff', 'HEAD'
    @{
        branch  = Invoke-Git $Folder 'rev-parse', '--abbrev-ref', 'HEAD'
        head = Invoke-Git $Folder 'rev-parse', 'HEAD'
        state = [string]$state.Output
        diff  = if ($diff) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($diff))) } else { '' }
    }
}

# Cosa e cambiato fra due impronte, una frase per differenza; nessuna se il worktree e com'era.
function Compare-WorktreeFingerprint {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Prima, [Parameter(Mandatory)]$Dopo, [int]$MaxFiles = 10)
    $differences = @()
    if ([string]$Prima['branch'] -ne [string]$Dopo['branch']) { $differences += "il ramo e passato da '$($Prima['branch'])' a '$($Dopo['branch'])'" }
    if ([string]$Prima['head'] -ne [string]$Dopo['head']) {
        $short = { param($c) $c = [string]$c; $c.Substring(0, [math]::Min(7, $c.Length)) }
        $differences += "il commit di testa e passato da $(& $short $Prima['head']) a $(& $short $Dopo['head'])"
    }
    $lines = { param($t) @([string]$t -split "`r?`n" | Where-Object { $_.Trim() }) }
    $rPrima = & $lines $Prima['state']; $rDopo = & $lines $Dopo['state']
    $changed = @($rDopo | Where-Object { $_ -notin $rPrima }) + @($rPrima | Where-Object { $_ -notin $rDopo } | ForEach-Object { "$_ (com'era prima)" })
    if ($changed.Count -gt 0) {
        $list = (@($changed | Select-Object -First $MaxFiles) | ForEach-Object { $_.Trim() }) -join '; '
        $rest = $changed.Count - $MaxFiles
        $differences += "git status e cambiato: $list$(if ($rest -gt 0) { " e altri $rest" })"
    }
    elseif ([string]$Prima['diff'] -ne [string]$Dopo['diff']) { $differences += 'i file che erano gia modificati sono cambiati ancora' }
    $differences
}

Export-ModuleMember -Function Invoke-Git, Get-RegisteredWorktree, Get-FeatureGroupBranchName, Find-FeatureGroupBranch, Publish-FeatureGroupBranch, New-WorktreeCard, New-WorktreeFromRemote, Update-ClosingWorktree, Remove-WorktreeCard, Get-WorktreeFingerprint, Compare-WorktreeFingerprint
