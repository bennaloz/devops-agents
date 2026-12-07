#requires -Version 7
# La riga di comando del mentore (D46): l'unico modo di toccare i file della memoria dei ruoli. Il formato, il tetto e gli
# id li decide Memoria.psm1; dove sta la memoria e da che base si scrive lo dice MemoriaRepo.psm1; qui ci sono i file del
# worktree, il commit, il push e la PR.
#   memoria.ps1 leggi <ruolo> <repo>       le lezioni di comune.md e <repo>.md, stabili e in prova
#   <JSON su stdin> | memoria.ps1 scrivi <ruolo> <repo|comune>     { "situazione", "cosaFare", "perche", "card" }
#   <JSON su stdin> | memoria.ps1 rivedi <id>                       gli stessi quattro campi, stesso id
#   memoria.ps1 togli <id>
#   <testo su stdin> | memoria.ps1 conflitto <card>   la correzione contraddice una regola scritta: nessuna lezione,
#                                                     un commento sulla card e una nota nella PR della memoria
# Il testo arriva solo da stdin (come per card.ps1): da argomento lo altererebbe l'interprete dei comandi.
# -Worktree e -Sorgente servono ai test: di norma stanno nei loro posti fissi.
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
param(
    [Alias('Comando')][Parameter(Position = 0)][string]$Command,
    [Alias('Argomento')][Parameter(Position = 1)][string]$Argument,
    [Alias('Argomento2')][Parameter(Position = 2)][string]$SecondArgument,
    [string]$Worktree = 'C:\develop\GIT\_wt\DevOps.Agents\memoria',
    # Il repo da cui nasce il worktree se manca, e da cui si legge: la copia principale degli attrezzi.
    [Alias('Sorgente')][string]$Source
)

foreach ($m in 'Comune', 'StoredData', 'Config', 'Ado', 'Card', 'Worktree', 'Memoria', 'MemoriaRepo', 'Stato') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global
}

$script:PrTitle = 'memoria dei ruoli: lezioni in prova (D46)'
$script:CommentRole = 'mentore'

function New-MemoryContext {
    param([Parameter(Mandatory)][string]$Worktree, [string]$Source)
    $config = Get-Config
    [pscustomobject]@{
        Worktree = $Worktree
        Source = $(if ($Source) { $Source } else { (Split-Path -Parent $PSScriptRoot) })
        Project = Get-MemoryProject
        Repo = Get-MemoryAdoRepo
        # <repo> di scrivi e leggi: comune o un repo di mappa.json, col nome esatto
        Repos = @($config.Map.areas | ForEach-Object { [string]$_.repo } | Select-Object -Unique)
        Roles = @($config.Roles.PSObject.Properties.Name)
        Cap = [int]$config.Limits.memoryCap
        MutexHoldSeconds = 120
    }
}

# ---- controlli, prima di toccare git e Azure DevOps ---------------------------------------------------------------

function Assert-Role($Ctx, [string]$Role) {
    if ($Role -notin $Ctx.Roles) { throw "ruolo sconosciuto: '$Role' (i ruoli sono le chiavi di config/ruoli.json: $($Ctx.Roles -join ', '))" }
}

# <repo|comune> diventa il nome di un file: solo i repo di mappa.json (nome esatto, maiuscole comprese) e comune, cosi
# niente esce dalla cartella del ruolo e nessun file nasce da un refuso.
function Assert-MemoryLocation($Ctx, [string]$Name) {
    if ($Name -cne 'comune' -and $Name -cnotin $Ctx.Repos) {
        throw "repo sconosciuto: '$Name' (comune o un repo di config/mappa.json: $($Ctx.Repos -join ', '))"
    }
}

function Assert-Fields($Fields) {
    $errors = @(Test-LessonFields $Fields)
    if ($errors.Count -gt 0) { throw "lezione rifiutata: $($errors -join '; ')" }
}

function Get-RoleFromId($Ctx, [string]$Id) {
    if ($Id -notmatch '^(.+)-\d+$') { throw "id di lezione non valido: '$Id' (la forma e <ruolo>-<NNN>)" }
    Assert-Role $Ctx $Matches[1]
    $Matches[1]
}

# ---- il worktree fisso e il mutex ---------------------------------------------------------------------------------

function Get-MemoryMutexName($Ctx) {
    $key = [IO.Path]::GetFullPath($Ctx.Worktree).Replace('\', '/').TrimEnd('/').ToLowerInvariant()
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($key))
    'Global\DevOps.Agents.Memoria-' + ([Convert]::ToHexString($hash).Substring(0, 16).ToLowerInvariant())
}

# Due mentori che scrivono insieme si metterebbero i piedi sul worktree: la seconda scrittura aspetta la prima.
function Invoke-ConMutex($Ctx, [scriptblock]$Block) {
    $m = [System.Threading.Mutex]::new($false, (Get-MemoryMutexName $Ctx))
    $taken = $false
    try {
        try { $taken = $m.WaitOne([TimeSpan]::FromSeconds($Ctx.MutexHoldSeconds)) }
        catch [System.Threading.AbandonedMutexException] { $taken = $true }   # il mentore precedente e morto a meta
        if (-not $taken) { throw "un'altra scrittura della memoria e in corso da piu di $($Ctx.MutexHoldSeconds) secondi: riprova fra poco" }
        & $Block
    }
    finally {
        if ($taken) { $m.ReleaseMutex() }
        $m.Dispose()
    }
}

# Il worktree fisso deve essere davvero un worktree registrato del repo sorgente: una cartella qualunque allo stesso
# percorso non e nostra e non la si tocca. Se la cartella e sparita ma git la ricorda, git worktree add si rifiuterebbe
# (il ramo risulta ancora in uso): si ripulisce con prune e si ricrea.
function Assert-WorktreeMemory($Ctx) {
    $registered = Get-RegisteredWorktree $Ctx.Source $Ctx.Worktree
    if (Test-Path -LiteralPath $Ctx.Worktree) {
        if (-not $registered) { throw "la cartella $($Ctx.Worktree) esiste ma non e un worktree registrato di $($Ctx.Source): non la tocco" }
        return
    }
    if ($registered) { Invoke-Git $Ctx.Source 'worktree', 'prune' | Out-Null }
    New-Item -ItemType Directory -Force (Split-Path -Parent $Ctx.Worktree) | Out-Null
    Invoke-Git $Ctx.Source 'fetch', 'origin' | Out-Null
    # il ramo lo posiziona Enter-BaseMemoria prima di ogni scrittura: qui basta un punto di partenza
    Invoke-Git $Ctx.Source 'worktree', 'add', '--no-track', '-B', (Get-MemoryBranch), $Ctx.Worktree, 'origin/develop' | Out-Null
}

# Prepara il worktree per scrivere, dalla base che dice Get-BaseScrittura (PR attiva: il ramo pubblicato; ramo unito o
# chiuso da una PR: develop, e il push forza con --force-with-lease, che rifiuta se qualcuno ha toccato il ramo dopo il
# fetch; ramo con commit che nessuna PR copre: il ramo, e la PR si crea dopo). Se le PR non si leggono lancia, prima di
# toccare niente. Restituisce la PR attiva (o $null) e se il push deve forzare.
function Enter-MemoryBase($Ctx) {
    Assert-WorktreeMemory $Ctx
    Invoke-Git $Ctx.Worktree 'fetch', '--prune', 'origin' | Out-Null
    $base = Get-WriteBase -Folder $Ctx.Worktree -Project $Ctx.Project -RepoAdo $Ctx.Repo
    # -f: un tentativo fallito prima potrebbe aver lasciato file modificati; la base buona e quella pubblicata
    Invoke-Git $Ctx.Worktree 'checkout', '-f', '--no-track', '-B', (Get-MemoryBranch), $base.Base | Out-Null
    Invoke-Git $Ctx.Worktree 'clean', '-fdq', '--', (Get-MemoryFolder) | Out-Null
    $base
}

function Get-MemoryFilePath($Ctx, [string]$Role, [string]$Name) { Join-Path $Ctx.Worktree (Get-MemoryPath -Role $Role -Name $Name) }

function Read-MemoryFile([string]$Path) {
    if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false)) } else { $null }
}

function Write-MemoryFile([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

# Il riassunto dell'apprendimento per la descrizione: la finestra e la costante di Get-RiassuntoApprendimento (la stessa della
# vista), sul registro nella cartella dati (il mentore parte con ATTREZZI_DATI, lo imposta Start-SessioneRuolo). Le origini
# delle lezioni, per dire quali hanno evitato un blocco, sono quelle di tutte le lezioni del worktree, stabili e in prova.
# Registro assente o illeggibile: nessun riassunto, e la lezione si scrive lo stesso: la descrizione e un contorno, non deve
# fermare la memoria.
function Get-DigestForPr($Ctx) {
    try {
        $root = Join-Path $Ctx.Worktree (Get-MemoryFolder)
        $lessons = if (Test-Path -LiteralPath $root) { @(Get-ChildItem -LiteralPath $root -Filter '*.md' -File -Recurse | ForEach-Object { Read-Lessons (Read-MemoryFile $_.FullName) }) } else { @() }
        Get-LearningDigest -Lines @(Get-LearningLines) -KnownLessons (ConvertTo-KnownLessons $lessons)
    }
    catch { $null }
}

# Le lezioni del worktree che su develop non ci sono identiche: sono la parte in prova, che la descrizione della PR elenca.
function Get-WorktreeLessonsInTrial($Ctx) {
    $root = Join-Path $Ctx.Worktree (Get-MemoryFolder)
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    foreach ($f in Get-ChildItem -LiteralPath $root -Filter '*.md' -File -Recurse) {
        $relations = ($f.FullName.Substring($Ctx.Worktree.TrimEnd('\', '/').Length + 1)) -replace '\\', '/'
        Get-LessonsWithLabel -Develop (Get-GitText $Ctx.Worktree 'origin/develop' $relations) -InTrial (Read-MemoryFile $f.FullName) |
            Where-Object InTrial
    }
}

# La parte comune delle tre scritture e di conflitto: base, modifica, commit, push, PR. $Modifica riceve il contesto e
# lancia un errore se non puo procedere (prima del commit: niente resta a meta). $Nota e la nota di conflitto, se c'e:
# in quel caso il commit puo essere vuoto, perche la PR ha bisogno di un commit sul ramo.
# Restituisce Id (quello che ha restituito $Modifica) e PrErrore. Un errore prima del push lancia; un errore dopo il push
# (la PR che non si crea o non si aggiorna) no: la lezione e pubblicata, e chi richiama deve poterlo dire senza far
# ripetere la scrittura. La PR si sistema alla scrittura dopo: il ramo con commit che nessuna PR copre riparte da li.
function Save-MemoryChange($Ctx, [scriptblock]$Change, [string]$Message, [string]$Note) {
    Invoke-ConMutex $Ctx {
        $base = Enter-MemoryBase $Ctx
        $outcome = & $Change $Ctx
        Invoke-Git $Ctx.Worktree 'add', '-A' | Out-Null
        $changed = (Invoke-Git $Ctx.Worktree 'diff', '--cached', '--quiet' -AllowError).Code -ne 0
        if ($changed) { Invoke-Git $Ctx.Worktree 'commit', '-q', '-m', $Message | Out-Null }
        elseif ($Note) { Invoke-Git $Ctx.Worktree 'commit', '-q', '--allow-empty', '-m', $Message | Out-Null }
        $refspec = "$(Get-MemoryBranch):$(Get-MemoryBranch)"
        $push = if ($base.Force) { @('push', '-q', '--force-with-lease', 'origin', $refspec) } else { @('push', '-q', 'origin', $refspec) }
        Invoke-Git $Ctx.Worktree $push | Out-Null

        $prError = $null
        try {
            $notes = @()
            if ($base.Pr) { $notes += @(Get-ConflictNote (Get-AdoPrDescription -Project $Ctx.Project -Repo $Ctx.Repo -Id $base.Pr.Id)) }
            if ($Note) { $notes += $Note }
            $description = New-MemoryPrDescription -Limit (Get-AdoPrTextLimit) -LessonsInTrial @(Get-WorktreeLessonsInTrial $Ctx) -Conflicts $notes -Digest (Get-DigestForPr $Ctx)
            if ($base.Pr) { Set-AdoPrDescription -Project $Ctx.Project -Repo $Ctx.Repo -Id $base.Pr.Id -Description $description }
            else { [void](New-AdoPr -Project $Ctx.Project -Repo $Ctx.Repo -Branch (Get-MemoryBranch) -Title $script:PrTitle -Description $description) }
        }
        catch { $prError = ($_.Exception.Message -split '\s*\r?\n\s*') -join ' ' }
        [pscustomobject]@{ Id = $outcome; PrError = $prError }
    }
}

# Il messaggio di scrivi, rivedi e togli. Con la PR non aggiornata dice comunque che la lezione e scritta, e il comando
# esce con 0: il mentore non deve riprovare, e creerebbe doppioni.
function Get-OutcomeMessage($Outcome, [string]$Verb) {
    if ($Outcome.PrError) { "lezione $($Outcome.Id) scritta; PR non aggiornata: $($Outcome.PrError)" } else { "Lezione $($Outcome.Id) $Verb." }
}

# ---- i comandi ----------------------------------------------------------------------------------------------------

function Invoke-WriteMemory($Ctx, [string]$Role, [string]$Where, $Fields) {
    Assert-Role $Ctx $Role
    Assert-MemoryLocation $Ctx $Where
    Assert-Fields $Fields
    $change = {
        param($c)
        $path = Get-MemoryFilePath $c $Role $Where
        $text = Read-MemoryFile $path
        if (Test-MemoryFull -Text $text -Cap $c.Cap) {
            throw ("$(Get-MemoryPath -Role $Role -Name $Where) ha gia $(@(Read-Lessons $text).Count) lezioni (tetto $($c.Cap)): consolida prima di aggiungere. " +
                'Unisci i doppioni (rivedi e togli), e per le lezioni confermate piu volte proponi nella PR la promozione a regola ' +
                '(CLAUDE.md del repo o brief del ruolo) togliendole dalla memoria.')
        }
        # un id non si riusa: conta tutta la storia (develop, ramo in prova, reflog), non solo i file di oggi
        $id = Get-NextLessonId -Role $Role -Texts @(Get-HistoricalRoleHeaders -Folder $c.Worktree -Role $Role)
        $block = ConvertTo-LessonText -Id $id -Situation ([string]$Fields.situation).Trim() -WhatToDo ([string]$Fields.whatToDo).Trim() `
            -Why ([string]$Fields.why).Trim() -Card ([string]$Fields.card).Trim()
        Write-MemoryFile $path (Add-LessonToText -Text $text -Lesson $block)
        $id
    }
    Save-MemoryChange $Ctx $change "chore(memoria): lezione per $Role in $Where (card $(([string]$Fields.card).Trim()))" $null
}

# Rivedere e togliere cercano l'id in tutti i file del ruolo: la lezione puo stare in comune.md o in un <repo>.md.
function Find-LessonFile($Ctx, [string]$Role, [string]$Id) {
    $dir = Join-Path $Ctx.Worktree (Get-MemoryFolder $Role)
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    foreach ($f in Get-ChildItem -LiteralPath $dir -Filter '*.md' -File) {
        if (@(Read-Lessons (Read-MemoryFile $f.FullName) | Where-Object Id -eq $Id).Count -gt 0) { return $f.FullName }
    }
    $null
}

function Invoke-ReviewMemory($Ctx, [string]$Id, $Fields) {
    $role = Get-RoleFromId $Ctx $Id
    Assert-Fields $Fields
    $change = {
        param($c)
        $file = Find-LessonFile $c $role $Id
        if (-not $file) { throw "non c'e nessuna lezione con id '$Id'" }
        $block = ConvertTo-LessonText -Id $Id -Situation ([string]$Fields.situation).Trim() -WhatToDo ([string]$Fields.whatToDo).Trim() `
            -Why ([string]$Fields.why).Trim() -Card ([string]$Fields.card).Trim()
        Write-MemoryFile $file (Set-LessonInText -Text (Read-MemoryFile $file) -Id $Id -Lesson $block)
        $Id
    }
    Save-MemoryChange $Ctx $change "chore(memoria): rivede la lezione $Id" $null
}

function Invoke-RemoveMemory($Ctx, [string]$Id) {
    $role = Get-RoleFromId $Ctx $Id
    $change = {
        param($c)
        $file = Find-LessonFile $c $role $Id
        if (-not $file) { throw "non c'e nessuna lezione con id '$Id'" }
        Write-MemoryFile $file (Remove-LessonFromText -Text (Read-MemoryFile $file) -Id $Id)
        $Id
    }
    Save-MemoryChange $Ctx $change "chore(memoria): toglie la lezione $Id" $null
}

function Invoke-MemoryConflict($Ctx, [int]$Card, [string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { throw 'manca il testo del conflitto (va dato su stdin): quale regola scritta contraddice la correzione' }
    $note = "Card ${Card}: $(($Text.Trim() -split '\s*\r?\n\s*') -join ' ')"
    $r = Save-MemoryChange $Ctx { param($c) } "chore(memoria): nota di conflitto per la card $Card" $note
    # la nota vive solo nella PR: se non ci e arrivata si fallisce prima di commentare la card, e il tentativo dopo non fa doppioni
    if ($r.PrError) { throw "la nota di conflitto non e nella PR della memoria: $($r.PrError)" }
    [void](Add-CardComment -Id $Card -Role $script:CommentRole -Text $Text.Trim())
    "Nota aggiunta alla PR della memoria e commento sulla card $Card."
}

# Le lezioni di comune.md e <repo>.md del ruolo, come le serve MemoriaRepo (develop, e il ramo in prova solo con una PR
# attiva). Se ha dovuto ripiegare lo dice in coda: il mentore sa che sta leggendo meno di quanto c'e.
function Invoke-ReadMemory($Ctx, [string]$Role, [string]$Repo) {
    Assert-Role $Ctx $Role
    Assert-MemoryLocation $Ctx $Repo
    $m = Get-RoleMemory -Root $Ctx.Source -Role $Role -Repo $Repo -Project $Ctx.Project -RepoAdo $Ctx.Repo
    $sections = @(foreach ($f in $m.File) {
            $lessons = @(Get-LessonsWithLabel -Develop $f.Develop -InTrial $f.InTrial)
            $body = if ($lessons.Count -gt 0) { (ConvertTo-LessonsText $lessons).TrimEnd() } else { '(nessuna lezione)' }
            "## memoria di $Role, $($f.Name):`n$body"
        })
    if (-not $m.Available) { $sections = @('(memoria non disponibile)') }
    (@($sections) + @($m.Reasons | ForEach-Object { "($_)" })) -join "`n`n"
}

# ---- la riga di comando: non parte quando lo script e caricato con il punto (i test) ---------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    try {
        # stdin come UTF-8: le lezioni hanno accenti, e la tabella della console li altererebbe
        [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
        $readStdin = { ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n") }
        $readFields = {
            $t = & $readStdin
            if ([string]::IsNullOrWhiteSpace($t)) { throw 'manca il JSON della lezione su stdin: { "situazione", "whatToDo", "perche", "card" }' }
            try { $t | ConvertFrom-StoredJson } catch { throw "stdin non e JSON valido: $($_.Exception.Message)" }
        }
        switch ($Command) {
            'leggi' {
                if (-not $Argument -or -not $SecondArgument) { throw 'uso: leggi <ruolo> <repo>' }
                Invoke-ReadMemory (New-MemoryContext -Worktree $Worktree -Source $Source) $Argument $SecondArgument
            }
            'scrivi' {
                if (-not $Argument -or -not $SecondArgument) { throw 'uso: scrivi <ruolo> <repo|comune> (il JSON su stdin)' }
                $ctx = New-MemoryContext -Worktree $Worktree -Source $Source
                # i controlli che non vogliono git ne rete vengono prima di tutto
                Assert-Role $ctx $Argument; Assert-MemoryLocation $ctx $SecondArgument
                $fields = & $readFields
                Assert-Fields $fields
                Get-OutcomeMessage (Invoke-WriteMemory $ctx $Argument $SecondArgument $fields) 'scritta'
            }
            'rivedi' {
                if (-not $Argument) { throw 'uso: rivedi <id> (il JSON su stdin)' }
                $ctx = New-MemoryContext -Worktree $Worktree -Source $Source
                [void](Get-RoleFromId $ctx $Argument)
                $fields = & $readFields
                Assert-Fields $fields
                Get-OutcomeMessage (Invoke-ReviewMemory $ctx $Argument $fields) 'rivista'
            }
            'togli' {
                if (-not $Argument) { throw 'uso: togli <id>' }
                Get-OutcomeMessage (Invoke-RemoveMemory (New-MemoryContext -Worktree $Worktree -Source $Source) $Argument) 'tolta'
            }
            'conflitto' {
                $card = 0
                if (-not [int]::TryParse($Argument, [ref]$card) -or $card -le 0) { throw 'uso: conflitto <id della card> (il testo su stdin)' }
                # in una sessione di agente la card la imposta lo smistatore (ATTREZZI_CARD), come per card.ps1: una sessione non
                # commenta le card degli altri. Fuori da una sessione (Titolare a mano) la variabile non c'e e vale l'argomento.
                if (-not [string]::IsNullOrWhiteSpace($env:ATTREZZI_CARD) -and "$card" -ne $env:ATTREZZI_CARD.Trim()) {
                    throw "conflitto vale solo per la card della sessione (ATTREZZI_CARD=$($env:ATTREZZI_CARD)), non per la $card"
                }
                Invoke-MemoryConflict (New-MemoryContext -Worktree $Worktree -Source $Source) $card (& $readStdin)
            }
            default { throw "comando sconosciuto: '$Command' (leggi | scrivi | rivedi | togli | conflitto)" }
        }
    }
    catch {
        [Console]::Error.WriteLine("memoria: $($_.Exception.Message)")
        exit 1
    }
}
