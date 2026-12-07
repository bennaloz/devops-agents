Set-StrictMode -Version Latest

foreach ($m in 'Comune', 'Config', 'Ado', 'Worktree', 'Memoria') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global }

# La memoria dei ruoli (D46) letta da git e da Azure DevOps. Lo usano memoria.ps1 (leggi e scrivi), la composizione del
# brief all'avvio di una sessione (gruppo C) e la vista (gruppo D): per questo qui sta tutto cio che dice dove sta la
# memoria e quale parte vale. Il formato dei file e in Memoria.psm1 (pure funzioni sui testi), qui non si legge un file.

# Il ramo e la PR della memoria sono uno solo: le lezioni in prova stanno tutte sul ramo, nella stessa PR verso develop.
$script:MemoryBranch = 'memoria/in-prova'
# La PR della memoria sta nel repo degli attrezzi, non in quello di un prodotto.
$script:MemoryAdoRepo = 'DevOps.Agents'
$script:MemoryFolder = 'memoria'

function Get-MemoryBranch { $script:MemoryBranch }
function Get-TrialRef { "origin/$script:MemoryBranch" }
function Get-MemoryAdoRepo { $script:MemoryAdoRepo }
# Il repo della memoria sta nel progetto della board.
function Get-MemoryProject { [string](Get-Config).Map.boardProject }

function Get-MemoryFolder([string]$Role) { if ($Role) { "$script:MemoryFolder/$Role" } else { $script:MemoryFolder } }
# Il percorso (relativo alla radice git) del file di un ruolo: <nome> e "comune" o il nome di un repo.
function Get-MemoryPath([Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$Name) { "$(Get-MemoryFolder $Role)/$Name.md" }

# ---- git ----------------------------------------------------------------------------------------------------------

# Il testo di un file a un riferimento git, o $null se non c'e. L'uscita di git si decodifica in UTF-8: le lezioni hanno
# accenti, e con la tabella di caratteri della console "Perché" non si riconoscerebbe piu.
function Get-GitText([string]$Folder, [string]$Ref, [string]$Path) {
    $prima = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $r = Invoke-Git $Folder 'show', "${Ref}:$Path" -AllowError
    }
    finally { [Console]::OutputEncoding = $prima }
    if ($r.Code -eq 0) { $r.Output } else { $null }
}

function Test-GitRef([string]$Folder, [string]$Ref) {
    (Invoke-Git $Folder 'rev-parse', '--verify', '--quiet', $Ref -AllowError).Code -eq 0
}

# Gli id che il ruolo ha avuto in tutta la storia: develop, il ramo in prova su origin e il reflog del ramo locale (dove
# restano le lezioni di una PR abbandonata, dopo che il ramo e ripartito da develop). Un id non si riusa: la card o il
# commento che lo citano punterebbero a un'altra lezione. Restituisce le righe "### <id>" trovate, in modo che si possano
# dare a Get-ProssimoIdLezione come testo. Il reflog di git scade (30 giorni per i commit non raggiungibili): oltre,
# un id di una lezione abbandonata puo tornare, ed e il limite noto.
function Get-HistoricalRoleHeaders {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Role)
    $dir = Get-MemoryFolder $Role
    $text = [System.Text.StringBuilder]::new()
    $refs = @('origin/develop', (Get-TrialRef)) | Where-Object { Test-GitRef $Folder $_ }
    if ($refs) {
        [void]$text.AppendLine((Invoke-Git $Folder (@('log', '--format=', '-p', '--no-renames') + $refs + @('--', $dir)) -AllowError).Output)
    }
    $local = "refs/heads/$script:MemoryBranch"
    if (Test-GitRef $Folder $local) {
        [void]$text.AppendLine((Invoke-Git $Folder 'log', '-g', '--format=', '-p', '--no-renames', $local, '--', $dir -AllowError).Output)
    }
    $foundVersions = [regex]::Matches($text.ToString(), '(?m)^[ +-](###\s+' + [regex]::Escape($Role) + '-\d+)\s*$')
    @($foundVersions | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique) -join "`n"
}

# ---- Azure DevOps --------------------------------------------------------------------------------------------------

# Le PR della memoria, di ogni stato. Un errore si propaga: chi legge ripiega su develop, chi scrive si ferma.
function Get-PrMemory {
    [CmdletBinding()]
    param([string]$Project, [string]$RepoAdo)
    if (-not $Project) { $Project = Get-MemoryProject }
    if (-not $RepoAdo) { $RepoAdo = Get-MemoryAdoRepo }
    @(Get-AdoBranchPr -Project $Project -Repo $RepoAdo -Branch $script:MemoryBranch)
}

# Da dove parte una scrittura (cartella = un clone con i riferimenti aggiornati da un fetch). Restituisce
#   Base   il riferimento da cui ripartire: origin/memoria/in-prova oppure origin/develop
#   Forza  vero se il push dovra riscrivere il ramo remoto (--force-with-lease): si riparte da develop e il ramo vecchio
#          e stato unito o bocciato
#   Pr     la PR attiva del ramo, o $null (la scrittura la crea)
#   Motivo perche questa base
# Le lezioni di un ramo si buttano solo se qualcuno le ha chiuse: PR unita (la testa e in develop) o chiusa su quella
# testa. Un ramo con commit non in develop e nessuna PR che li copra (il push era riuscito e la creazione della PR no)
# riparte dal ramo, e la scrittura crea la PR. Se le PR non si leggono, lancia: meglio non scrivere che indovinare.
function Get-WriteBase {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Folder, [string]$Project, [string]$RepoAdo)
    $prs = @(Get-PrMemory -Project $Project -RepoAdo $RepoAdo)
    $activate = $prs | Where-Object State -eq 'active' | Select-Object -First 1
    $ref = Get-TrialRef
    $result = { param($base, $force, $pr, $reason) [pscustomobject]@{ Base = $base; Force = $force; Pr = $pr; Reason = $reason } }

    if (-not (Test-GitRef $Folder $ref)) { return & $result 'origin/develop' $false $activate 'il ramo in prova non c e su origin' }
    if ($activate) { return & $result $ref $false $activate 'c e una PR attiva' }
    if ((Invoke-Git $Folder 'merge-base', '--is-ancestor', $ref, 'origin/develop' -AllowError).Code -eq 0) {
        return & $result 'origin/develop' $true $null 'la testa del ramo in prova e gia in develop'
    }
    $head = Invoke-Git $Folder 'rev-parse', $ref
    $closed = $prs | Where-Object { $_.State -ne 'active' -and $_.SourceCommit -eq $head } | Select-Object -First 1
    if ($closed) { return & $result 'origin/develop' $true $null "la PR $($closed.Id) ($($closed.State)) ha chiuso la testa del ramo" }
    & $result $ref $false $null 'il ramo ha commit che nessuna PR copre: si riparte da li e la PR si crea'
}

# ---- la lettura per chi serve la memoria a una sessione --------------------------------------------------------------

# Il fetch e la lettura delle PR sono le due chiamate lente (rete) e non dipendono dal ruolo ne dal repo: si fanno al piu una
# volta ogni 4 minuti per radice nello stesso processo. Lo smistatore e un processo per giro (la cache gli vale per tutti i
# lanci del giro, uno per card), la vista e un processo lungo che rilegge ogni ruolo e ogni repo al suo ritmo. Dentro i 4
# minuti una lezione appena unita o una PR appena aperta puo non vedersi: per l'avvio di una sessione e un ritardo accettabile.
# Sono 4 e non 5 perche la vista rilegge le lezioni ogni 300 secondi: con la stessa durata un ciclo potrebbe cadere ancora
# dentro la cache e vedere i dati nuovi solo dieci minuti dopo; con meno di 300 secondi ogni ciclo trova la cache scaduta.
# Le scritture (Get-BaseScrittura) non passano di qui: decidono su Get-PrMemoria, sempre fresco.
$script:RemoteReadingDuration = [timespan]::FromMinutes(4)
$script:RemoteReadings = @{}
# Il solo punto in cui si legge l'ora: i test la sostituiscono per far passare i 4 minuti.
function Get-MemoryNow { [datetime]::UtcNow }

# L'esito di fetch e PR per una radice: Fetch (il motivo se e fallito, o $null), PrAttiva (vero se c'e una PR attiva del ramo in
# prova) ed ErrorePr (il motivo se le PR non si sono lette). Si ricorda anche un fallimento: riprovare a ogni lettura una rete
# che non risponde allungherebbe ogni lancio. Se il fetch stesso lancia (radice inesistente) non si ricorda niente.
function Get-RemoteRead {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root, [string]$Project, [string]$RepoAdo)
    $key = "$Root|$Project|$RepoAdo"
    $now = Get-MemoryNow
    $note = $script:RemoteReadings[$key]
    if ($note -and ($now - $note.When) -lt $script:RemoteReadingDuration) { return $note }
    $fetch = Invoke-Git $Root 'fetch', '--prune', 'origin' -AllowError
    $note = @{ When = $now; Fetch = $null; ActivePr = $false; PrError = $null }
    if ($fetch.Code -ne 0) { $note.Fetch = "fetch fallito, letti i riferimenti git che ci sono: $($fetch.Output)" }
    # le PR si leggono solo se develop c'e: senza non c'e memoria da servire e la chiamata sarebbe sprecata
    if (Test-GitRef $Root 'origin/develop') {
        try { $note.ActivePr = $null -ne (Get-PrMemory -Project $Project -RepoAdo $RepoAdo | Where-Object State -eq 'active' | Select-Object -First 1) }
        catch { $note.PrError = "le PR della memoria non si leggono, solo develop: $($_.Exception.Message)" }
    }
    $script:RemoteReadings[$key] = $note
    $note
}

# I testi di comune.md e <repo>.md del ruolo, su develop e sul ramo in prova. Il ramo in prova si legge solo se c'e una PR
# attiva da li verso develop: una PR abbandonata vuol dire lezioni bocciate, e una lezione non confermata, in dubbio,
# non si serve. Non lancia mai: se git o Azure DevOps falliscono ripiega (solo develop, e se anche develop non si legge,
# niente memoria) e lo dice nel risultato.
#   Disponibile   falso se develop non si legge: File e vuoto
#   InProvaUsato  vero se i testi in prova sono quelli del ramo; falso e normale senza PR attiva
#   Motivi        i guasti che hanno ridotto la lettura (fetch, PR illeggibili, develop assente); vuoto se tutto e andato
#   File          Nome ('comune' o il repo), Develop, InProva (testi, $null se il file o il ramo non ci sono): si
#                 compongono con Get-LezioniConEtichetta
function Get-RoleMemory {
    [CmdletBinding()]
    param(
        # la radice git da cui leggere (un clone con origin): la copia principale degli attrezzi
        [Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$Repo,
        [string]$Project, [string]$RepoAdo
    )
    $reasons = [System.Collections.Generic.List[string]]::new()
    $file = @()
    $available = $false
    $inTrial = $false
    try {
        $reading = Get-RemoteRead -Root $Root -Project $Project -RepoAdo $RepoAdo
        if ($reading.Fetch) { $reasons.Add($reading.Fetch) }
        if (-not (Test-GitRef $Root 'origin/develop')) {
            $reasons.Add("origin/develop non si legge in ${Root}: niente memoria")
        }
        else {
            $available = $true
            if ($reading.PrError) { $reasons.Add($reading.PrError) }
            elseif ($reading.ActivePr) {
                if (Test-GitRef $Root (Get-TrialRef)) { $inTrial = $true }
                else { $reasons.Add("c'e una PR attiva ma $(Get-TrialRef) non si legge: solo develop") }
            }
            $file = @(foreach ($name in @('comune', $Repo) | Select-Object -Unique) {
                    $p = Get-MemoryPath -Role $Role -Name $name
                    [pscustomobject]@{
                        Name    = $name
                        Develop = Get-GitText $Root 'origin/develop' $p
                        InTrial = $(if ($inTrial) { Get-GitText $Root (Get-TrialRef) $p } else { $null })
                    }
                })
        }
    }
    catch { $reasons.Add("la memoria non si legge: $($_.Exception.Message)"); $available = $false; $inTrial = $false; $file = @() }
    [pscustomobject]@{ Role = $Role; Repo = $Repo; Available = $available; TrialUsed = $inTrial; Reasons = @($reasons); File = $file }
}

Export-ModuleMember -Function Get-MemoryBranch, Get-TrialRef, Get-MemoryAdoRepo, Get-MemoryProject, Get-MemoryFolder, Get-MemoryPath,
    Get-GitText, Test-GitRef, Get-HistoricalRoleHeaders, Get-PrMemory, Get-WriteBase, Get-RoleMemory
