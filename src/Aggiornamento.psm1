Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Stato.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Worktree.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Impostazioni.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Sessioni.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Supervisione.psm1') -Global

# D53: l'aggiornamento automatico della suite (smistatore, vista, supervisore, hook, skill). Chi lo esegue e il supervisore (src/Supervisore.ps1),
# che chiama Invoke-AggiornamentoSuite a ogni giro. Il modulo ha due strati. Le regole pure (sopra): il canale, il confronto delle versioni,
# il passo da fare data l'osservazione, il parsing delle PR, la forma della versione. Lo strato di I/O (sotto): git, i processi, l'attivita
# pianificata dello smistatore, i file dati. Le regole si provano con osservazioni finte, l'I/O con repo git temporanei.
#
# La copia della suite non si tocca a mano e si avanza solo in fast-forward, mai su lavoro non committato. Le impostazioni locali (canale,
# aggiornamento automatico, override di limiti e supervisore) stanno fuori dal repo, in impostazioni.json (Impostazioni.psm1).
# Lo stato per chi lo guarda (la vista) sta in aggiornamento.json nella cartella dati; la richiesta "aggiorna adesso" della vista e il file
# aggiorna-suite.richiesta, nella stessa cartella.

# I file di config che una persona puo avere modificato a mano e che l'aggiornamento sa migrare in impostazioni.json: file -> sezione.
$script:MigratableFile = [ordered]@{ 'config/limiti.json' = 'limiti'; 'config/supervisore.json' = 'supervisore' }
$script:InstallationTimeoutSeconds = 300
$script:TestCycleTimeoutSeconds = 300
# Gli esiti che chiudono una richiesta "aggiorna adesso": l'unico che la tiene viva e l'attesa delle sessioni.
$script:RequestTheHoldThatOutcomes = @('inAttesaSessioni')

# ---- le regole pure ----------------------------------------------------------------------------------------------

# Il canale da seguire: quello delle impostazioni se c'e; altrimenti il ramo gia estratto nella copia se e main o develop; altrimenti main.
function Get-UpdateChannel([string]$Channel, [string]$ExtractedBranch) {
    $allowed = Get-AllowedChannels
    if ($Channel -and $Channel -in $allowed) { return $Channel }
    if ($ExtractedBranch -in $allowed) { return $ExtractedBranch }
    'main'
}

# La prima versione (numeri separati da punti, almeno due) in un testo come "2.1.328 (Claude Code)" o "azure-cli 2.87.0 *"; $null se non c'e.
function ConvertTo-ComparableVersion([string]$Text) {
    if ($Text -match '(\d+(?:\.\d+){1,3})') { try { return [version]$Matches[1] } catch { } }
    $null
}

# I requisiti non soddisfatti. $Requisiti e il contenuto di config/requisiti.json (nome -> versione minima), $Trovate nome -> testo della
# versione installata ($null se il programma non c'e o non risponde). Si controllano solo i nomi che chi chiama sa leggere (le chiavi di
# $Trovate): un requisito nuovo che questa versione non sa misurare non blocca niente. Ogni mancanza e @{ Nome; Richiesta; Trovata }.
function Get-MissingRequirements($Requirements, [hashtable]$FoundVersions) {
    $missing = @()
    if ($null -eq $Requirements) { return $missing }
    foreach ($p in @($Requirements.PSObject.Properties)) {
        if (-not $FoundVersions.ContainsKey($p.Name)) { continue }
        $minimum = ConvertTo-ComparableVersion ([string]$p.Value)
        if ($null -eq $minimum) { continue }
        $foundVersion = ConvertTo-ComparableVersion ([string]$FoundVersions[$p.Name])
        if ($null -eq $foundVersion -or $foundVersion -lt $minimum) {
            $missing += @{ Name = $p.Name; Request = [string]$p.Value; Found = $(if ($null -ne $foundVersion) { $foundVersion.ToString() } else { $null }) }
        }
    }
    $missing
}

# Le PR entrate nel canale, dai messaggi dei commit sul primo genitore (dal piu nuovo): "Merged PR <n>: <titolo>" (Azure DevOps con
# squash) e "Merge pull request <n> from <ramo> into <ramo>" (merge). Nella seconda forma il titolo e il ramo di partenza: e l'unico
# nome che il messaggio porta. Un commit che non e una PR (un merge a mano) non e una voce.
function ConvertFrom-LogPrLines([string[]]$Lines) {
    foreach ($r in @($Lines | Where-Object { $_ })) {
        if ($r -match '^Merged PR (\d+):\s*(.*?)\s*$') { [pscustomobject]@{ Numero = [int]$Matches[1]; Title = $Matches[2] } }
        elseif ($r -match '^Merge pull request (\d+) from (\S+)') { [pscustomobject]@{ Numero = [int]$Matches[1]; Title = $Matches[2] } }
    }
}

# Come sta la copia rispetto all'origine del canale, dai quattro fatti di git: uguale, indietro (si puo avanzare in fast-forward), avanti
# (la copia ha commit che origine non ha) o divergente. senzaOrigine se origin/<canale> non c'e.
function Get-CopyRelation([string]$Head, [string]$Tip, [bool]$HeadIsAncestorOfTip, [bool]$TipIsAncestorOfHead) {
    if (-not $Tip) { return 'senzaOrigine' }
    if ($Head -eq $Tip) { return 'uguale' }
    if ($HeadIsAncestorOfTip) { return 'indietro' }
    if ($TipIsAncestorOfHead) { return 'avanti' }
    'divergente'
}

# I percorsi dall'uscita di `git status --porcelain` (anche i non tracciati: una copia con file suoi non si tocca). Un rinominato da due
# percorsi; le virgolette di git per i nomi con spazi si tolgono.
function Get-ModifiedFiles([string]$Porcelain) {
    foreach ($line in @($Porcelain -split "`r?`n" | Where-Object { $_.Trim() })) {
        if ($line.Length -lt 4) { continue }
        foreach ($part in ($line.Substring(3) -split ' -> ')) { $part.Trim().Trim('"') }
    }
}

# Il passo da fare. L'osservazione ($Oss) ha: Testa, Punta (commit di origin/<canale>, $null se non c'e), Scartato (l'ultimo commit scartato),
# Automatico, Richiesta ("aggiorna adesso" dalla vista), Relazione (Get-RelazioneCopia), Modifiche (i file di git status), e due blocchi di
# codice che costano (processi, disco) e si chiamano solo se si arriva a quel punto: Requisiti (le mancanze) e Occupazione (@{ Sessioni; Processi }).
# RamoCanaleLocaleDivergente: il ramo locale con il nome del canale esiste, non e quello estratto e non e antenato di origin/<canale>.
# Ritorna @{ Azione = niente|avanza; Esito; Migra; File; Requisiti; Occupazione }. Esito e il nome da scrivere in aggiornamento.json;
# 'invariato' lascia l'esito di prima. I casi sono in ordine: il primo che vale decide.
function Get-UpdateStep($Observation) {
    $nothing = {
        param($Outcome, $Extra = @{})
        $r = @{ Action = 'niente'; Outcome = $Outcome; Migrate = $false; File = @(); Requirements = @(); Occupancy = $null }
        foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] }
        $r
    }
    if ($Observation.Relation -eq 'senzaOrigine') { return (& $nothing 'invariato') }
    if ($Observation.Relation -eq 'uguale') { return (& $nothing 'aggiornato') }
    # lo stesso commit che gia ha fallito non si riprova finche origine non va oltre; una richiesta esplicita "Aggiorna adesso" lo riprova
    if ($Observation.Discarded -and [string]$Observation.Discarded -eq [string]$Observation.Tip -and -not $Observation.Request) { return (& $nothing 'invariato') }
    # una copia avanti o divergente non ha una versione "nuova" da prendere: lo si dice con o senza automatico e con o senza richiesta
    if ($Observation.Relation -eq 'avanti') { return (& $nothing 'copiaAvanti') }
    if ($Observation.Relation -eq 'divergente') { return (& $nothing 'divergente') }
    if (-not ($Observation.Automatic -or $Observation.Request)) { return (& $nothing 'daAggiornare') }
    # passare al ramo del canale con `checkout -B` lo porta su origin: se il ramo locale di quel nome ha commit che origin non ha, li perderebbe
    if ([bool](Get-Field $Observation 'DivergingLocalChannelBranch')) { return (& $nothing 'ramoCanaleDivergente') }
    $file = @($Observation.Changes | Where-Object { $_ })
    $migrate = $false
    if ($file.Count -gt 0) {
        if (@($file | Where-Object { $_ -notin $script:MigratableFile.Keys }).Count -gt 0) { return (& $nothing 'modificheLocali' @{ File = $file }) }
        $migrate = $true
    }
    $missing = @(& $Observation.Requirements)
    if ($missing.Count -gt 0) { return (& $nothing 'requisitiMancanti' @{ Requirements = $missing }) }
    $occ = & $Observation.Occupancy
    if ([int]$occ.Sessions -gt 0 -or [int]$occ.Processes -gt 0) { return (& $nothing 'inAttesaSessioni' @{ Occupancy = $occ }) }
    @{ Action = 'avanza'; Outcome = 'aggiornato'; Migrate = $migrate; File = $file; Requirements = @(); Occupancy = $occ }
}

# Il prossimo controllo con fetch e dovuto? Subito se c'e una richiesta dalla vista, se non c'e un controllo di prima o se sono passati i minuti.
function Test-CheckDue($LastCheck, [int]$Minutes, [datetime]$Now, [bool]$Request) {
    if ($Request) { return $true }
    $u = ConvertTo-DataUtc $LastCheck
    if ($null -eq $u) { return $true }
    ($Now.ToUniversalTime() - $u).TotalMinutes -ge $Minutes
}

# L'attesa delle sessioni dura da troppo? $Da e l'inizio dell'attesa.
function Test-HoldBeyond($Da, [datetime]$Now, [double]$Hours) {
    $d = ConvertTo-DataUtc $Da
    if ($null -eq $d) { return $false }
    ($Now.ToUniversalTime() - $d).TotalHours -ge $Hours
}

# La versione come si legge: "main 4f3a2b1 (25/11/2026)". $Versione e @{ canale; hash; data } come in aggiornamento.json.
function Format-SuiteVersion($Version) {
    if ($null -eq $Version) { return 'non nota' }
    $hash = [string](Get-Field $Version 'hash')
    $d = ConvertTo-DataUtc (Get-Field $Version 'data')
    $data = if ($d) { $d.ToLocalTime().ToString('dd/MM/yyyy', [cultureinfo]::InvariantCulture) } else { 'data non nota' }
    "$([string](Get-Field $Version 'channel')) $hash ($data)".Trim()
}

# Dall'indirizzo di origin (https://<org>.visualstudio.com/<progetto>/_git/<repo>, con o senza utente) l'indirizzo base del repo, da cui si
# fanno i link alle PR; $null se non ha la forma di un repo di Azure DevOps.
function ConvertTo-UrlRepoAdo([string]$Origin) {
    if ($Origin -notmatch '^(https://)(?:[^/@]+@)?([^/]+/.+?/_git/[^/]+?)/?$') { return $null }
    $Matches[1] + $Matches[2]
}

# I file di config che l'aggiornamento migra in impostazioni.json (nome del file -> sezione).
function Get-MigratableFiles { $script:MigratableFile }

# ---- i file dati -------------------------------------------------------------------------------------------------

function Get-UpdatePath([string]$DataFolder = (Get-DataFolder)) { Join-Path $DataFolder 'aggiornamento.json' }
function Get-UpdateRequestPath([string]$DataFolder = (Get-DataFolder)) { Join-Path $DataFolder 'aggiorna-suite.richiesta' }

# La richiesta "aggiorna adesso" della vista: un file con l'ora. Il supervisore la legge a ogni giro e la toglie quando ha un esito.
function Write-UpdateRequest([string]$DataFolder = (Get-DataFolder), [datetime]$Now = [datetime]::UtcNow) {
    if (-not (Test-Path -LiteralPath $DataFolder)) { New-Item -ItemType Directory -Path $DataFolder -Force | Out-Null }
    [IO.File]::WriteAllText((Get-UpdateRequestPath $DataFolder), $Now.ToUniversalTime().ToString('o'), [Text.UTF8Encoding]::new($false))
}

# Lo stato dell'aggiornamento per chi lo guarda (la vista): un file che manca o non si legge e uno stato vuoto, non un errore.
function Read-UpdateState([string]$DataFolder = (Get-DataFolder)) {
    try { Get-State -Path (Get-UpdatePath $DataFolder) -Attempts 3 -HoldMs 50 } catch { @{} }
}

# ---- l'I/O: git --------------------------------------------------------------------------------------------------

# Ramo, commit, data del commit e file modificati della copia.
function Get-LocalCopy([string]$Root) {
    $st = Invoke-Git $Root 'status', '--porcelain' -AllowError
    if ($st.Code -ne 0) { throw "git status in ${Root} e fallito: $($st.Output)" }
    [pscustomobject]@{
        Branch = Invoke-Git $Root 'rev-parse', '--abbrev-ref', 'HEAD'
        Head = Invoke-Git $Root 'rev-parse', 'HEAD'
        Data = Invoke-Git $Root 'log', '-1', '--format=%cI', 'HEAD'
        Changes = @(Get-ModifiedFiles ([string]$st.Output))
    }
}

function Get-OriginTip([string]$Root, [string]$Channel) {
    $h = Invoke-Git $Root 'rev-parse', '--verify', '--quiet', "refs/remotes/origin/$Channel^{commit}" -AllowError
    if ($h.Code -ne 0 -or -not $h.Output.Trim()) { return $null }
    [pscustomobject]@{ Hash = $h.Output.Trim(); Data = (Invoke-Git $Root 'log', '-1', '--format=%cI', "refs/remotes/origin/$Channel") }
}

function Test-Ancestor([string]$Root, [string]$Ancestor, [string]$Descendant) {
    (Invoke-Git $Root 'merge-base', '--is-ancestor', $Ancestor, $Descendant -AllowError).Code -eq 0
}

function Get-IncomingPr([string]$Root, [string]$Channel) {
    $lines = Invoke-Git $Root 'log', "HEAD..refs/remotes/origin/$Channel", '--first-parent', '--format=%s'
    @(ConvertFrom-LogPrLines @($lines -split "`r?`n"))
}

# I requisiti della versione nuova, letti dal commit di origine senza estrarlo. Nessun file: nessun requisito ($null).
function Get-NewVersionRequirements([string]$Root, [string]$Channel) {
    $r = Invoke-Git $Root 'show', "refs/remotes/origin/${Channel}:config/requisiti.json" -AllowError
    if ($r.Code -ne 0) { return $null }
    try { $r.Output | ConvertFrom-Json } catch { throw "config/requisiti.json di origin/$Channel non e un JSON valido: $($_.Exception.Message)" }
}

# ---- l'I/O: processi, attivita pianificata, versioni installate ----------------------------------------------------

# L'attivita dello smistatore si disabilita solo se e abilitata e si riabilita solo se l'ha disabilitata questo codice: una disabilitata da
# una persona resta com'e. Ritorna $true se l'ha disabilitata. Senza l'attivita (PC senza pianificazione) non fa niente.
function Disable-DispatcherTask {
    $o = Get-ScheduledTaskLocation
    $t = Get-ScheduledTask -TaskPath $o.Path -TaskName $o.Name -ErrorAction SilentlyContinue
    if ($null -eq $t -or [string]$t.State -eq 'Disabled') { return $false }
    Disable-ScheduledTask -TaskPath $o.Path -TaskName $o.Name -ErrorAction Stop | Out-Null
    $true
}

function Enable-DispatcherTask {
    $o = Get-ScheduledTaskLocation
    Enable-ScheduledTask -TaskPath $o.Path -TaskName $o.Name -ErrorAction Stop | Out-Null
}

# Cosa tiene ferma la copia: le card con una sessione aperta (la stessa definizione della vista, Get-IdCardConSessione), i mentori in corso
# (stato.json), le sessioni di diagnosi del supervisore (supervisore.json) e i giri dello smistatore di questa radice in esecuzione. Sono tutte
# sessioni di modelli che leggono gli script di questa copia. Uno stato che non si legge solleva: nel dubbio non si aggiorna.
function Get-SuiteOccupancy([string]$Root, [string]$DataFolder) {
    $state = Get-State -Path (Join-Path $DataFolder 'stato.json')
    $supervisor = Get-State -Path (Join-Path $DataFolder (Split-Path -Leaf (Get-DefaultSupervisorPath)))
    $diagnosis = @(@(Get-Field $supervisor 'diagnosisSessions') | Where-Object { $null -ne $_ }).Count
    [pscustomobject]@{ Sessions = (@(Get-CardIdWithSession $state).Count + (Get-InProgressMentorCount $state) + $diagnosis); Processes = @(Get-RootDispatcherProcesses $Root).Count }
}

# Le versioni installate dei programmi che i requisiti possono chiedere: nome -> testo della versione, $null se non c'e. Un nome che non si
# sa leggere non c'e nella tabella (Get-RequisitiMancanti lo ignora).
function Get-InstalledVersions {
    $v = @{ powershell = $PSVersionTable.PSVersion.ToString(); claude = $null }
    # claude si trova come lo trovano le sessioni (Get-EseguibileClaude, Sessioni.psm1): lo shim di npm non e l'eseguibile vero
    try { $v.claude = (@(& (Get-ClaudeExecutable) --version 2>&1 | ForEach-Object { "$_" } | Where-Object { $_.Trim() }) | Select-Object -First 1) }
    catch { $v.claude = $null }
    $v
}

# Un processo figlio `pwsh -NoProfile -File <script> <argomenti>` con un tempo massimo: scaduto, si chiude con i suoi figli. Ritorna
# @{ Codice; Timeout; Uscita } (Uscita: la coda dell'uscita standard e degli errori).
function Invoke-ChildProcess([Parameter(Mandatory)][string]$Script, [string[]]$Arguments = @(), [Parameter(Mandatory)][int]$TimeoutSeconds) {
    $pwsh = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
    foreach ($a in @('-NoProfile', '-NonInteractive', '-File', $Script) + @($Arguments)) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    $finished = $p.WaitForExit($TimeoutSeconds * 1000)
    if (-not $finished) { try { $p.Kill($true) } catch { }; [void]$p.WaitForExit(5000) }
    $text = (@($out.Result, $err.Result) -join "`n").Trim()
    if ($text.Length -gt 2000) { $text = $text.Substring($text.Length - 2000) }
    [pscustomobject]@{ Code = $(if ($finished) { $p.ExitCode } else { -1 }); Timeout = (-not $finished); Output = $text }
}

# ---- l'I/O: la migrazione e l'avanzamento ------------------------------------------------------------------------------

# Se le uniche modifiche locali sono in config/limiti.json e config/supervisore.json: le chiavi di primo livello che differiscono da HEAD
# vanno in impostazioni.json (senza sovrascrivere un override gia presente), poi il file si ripristina com'e in HEAD.
# La migrazione e definitiva: se poi l'aggiornamento torna indietro il file resta ripristinato, perche la versione a cui si torna ha gia D53
# e legge impostazioni.json.
function Invoke-SettingsMigration([string]$Root, [string]$DataFolder, [string[]]$File) {
    foreach ($f in $File) {
        $section = $script:MigratableFile[$f]
        $path = Join-Path $Root $f
        $text = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false))
        $current = try { $text | ConvertFrom-Json } catch { throw "$f ha modifiche locali che non sono un JSON valido ($($_.Exception.Message)): non le migro" }
        $inHead = Invoke-Git $Root 'show', "HEAD:$f"
        $different = Get-DifferentKeys -Current $current -Reference ($inHead | ConvertFrom-Json)
        if ($different.Count -gt 0) { [void](Add-NewOverrides -Section $section -Values ([hashtable]$different) -DataFolder $DataFolder) }
        [void](Invoke-Git $Root 'checkout', '--', $f)
    }
}

# Riporta la copia com'era prima dell'avanzamento: sullo stesso ramo `reset --keep` (la copia era pulita), altrimenti torna al ramo di prima
# (o al commit, se non era su un ramo) e rimette il ramo del canale dov'era ($CanalePrima: il suo commit, o $null se non esisteva).
function Restore-PreviousCopy([string]$Root, [string]$Prima, [string]$BranchBefore, [string]$Channel, [string]$ChannelBefore) {
    if ($BranchBefore -eq $Channel) { [void](Invoke-Git $Root 'reset', '--keep', $Prima); return }
    if ($BranchBefore -eq 'HEAD') { [void](Invoke-Git $Root 'checkout', '--detach', $Prima) }
    else { [void](Invoke-Git $Root 'checkout', $BranchBefore) }
    if ($ChannelBefore) { [void](Invoke-Git $Root 'branch', '-f', $Channel, $ChannelBefore) }
    elseif ((Invoke-Git $Root 'rev-parse', '--verify', '--quiet', "refs/heads/$Channel" -AllowError).Code -eq 0) { [void](Invoke-Git $Root 'branch', '-D', $Channel) }
}

# La radice come la vuole Install-Attrezzi.ps1: con le barre in avanti, come sta scritta negli hook di settings.json.
function ConvertTo-InstallationRoot([string]$Root) { $Root.Replace('\', '/') }

# I passi di verifica di una versione appena avanzata, come processi figli della copia aggiornata: l'installazione e un giro a vuoto dello
# smistatore e del supervisore (con -WhatIf escono con codice diverso da 0 se il giro si interrompe). Ritorna $null se vanno, altrimenti il testo dell'errore.
function Test-InstalledVersion([string]$Root) {
    $i = Invoke-ChildProcess -Script (Join-Path $Root 'setup/Install-Attrezzi.ps1') -Arguments @('-Rules', '-Hook', '-Schedule', '-MainRoot', (ConvertTo-InstallationRoot $Root)) -TimeoutSeconds $script:InstallationTimeoutSeconds
    if ($i.Timeout) { return "Install-Attrezzi.ps1 non e finito entro $($script:InstallationTimeoutSeconds) secondi" }
    if ($i.Code -ne 0) { return "Install-Attrezzi.ps1 e uscito con codice $($i.Code): $($i.Output)" }
    $g = Invoke-ChildProcess -Script (Join-Path $Root 'src/Smistatore.ps1') -Arguments @('-WhatIf') -TimeoutSeconds $script:TestCycleTimeoutSeconds
    if ($g.Timeout) { return "il giro di prova dello smistatore non e finito entro $($script:TestCycleTimeoutSeconds) secondi" }
    if ($g.Code -ne 0) { return "il giro di prova dello smistatore e uscito con codice $($g.Code): $($g.Output)" }
    # il supervisore della copia nuova: con -WhatIf non scrive niente e non aggiorna (Invoke-AggiornamentoSuite -DryRun non fa fetch ne avanza)
    $s = Invoke-ChildProcess -Script (Join-Path $Root 'src/Supervisore.ps1') -Arguments @('-WhatIf') -TimeoutSeconds $script:TestCycleTimeoutSeconds
    if ($s.Timeout) { return "il giro di prova del supervisore non e finito entro $($script:TestCycleTimeoutSeconds) secondi" }
    if ($s.Code -ne 0) { return "il giro di prova del supervisore e uscito con codice $($s.Code): $($s.Output)" }
    $null
}

# ---- il giro dell'aggiornamento ----------------------------------------------------------------------------------

# La versione come si salva in aggiornamento.json: canale, hash corto (7), data del commit.
function ConvertTo-StateVersion($Channel, $Hash, $Data) {
    [ordered]@{ channel = [string]$Channel; hash = ([string]$Hash).Substring(0, [math]::Min(7, ([string]$Hash).Length)); data = [string]$Data }
}

# Un giro: controlla se c'e una versione nuova e, se le regole dicono di si, avanza la copia e verifica. Scrive aggiornamento.json (tranne
# con -DryRun, dove dice soltanto cosa farebbe e non scrive niente, nemmeno i refs di git). $Log riceve (livello, messaggio), $Prova (messaggio)
# per -DryRun, $Invia (tipo, dati) per Telegram: lo script del supervisore li collega al suo log e ai suoi topic.
# Ritorna lo stato scritto (o che si scriverebbe).
# Il parametro si chiama -DryRun e non -WhatIf: -WhatIf e il nome riservato di SupportsShouldProcess, che cambierebbe anche il
# comportamento dei cmdlet chiamati qui dentro. Il supervisore gli passa il suo -WhatIf.
function Invoke-SuiteUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$DataFolder, [Parameter(Mandatory)]$SupervisorConfig,
        [datetime]$Now = [datetime]::UtcNow, [switch]$DryRun,
        [scriptblock]$Log = { param($Level, $Message) }, [scriptblock]$Test = { param($Message) }, [scriptblock]$Send = { param($Type, $Data) }
    )
    $Now = $Now.ToUniversalTime()
    $path = Get-UpdatePath $DataFolder
    $fileRequest = Get-UpdateRequestPath $DataFolder
    $state = Get-State -Path $path
    $settings = Get-Settings $DataFolder
    $loc = Get-LocalCopy $Root
    $channel = Get-UpdateChannel $settings.Channel $loc.Branch
    $request = Test-Path -LiteralPath $fileRequest

    # il controllo con fetch ogni minutiControlloAggiornamenti, o subito se la vista l'ha chiesto; fra un controllo e l'altro si valuta lo
    # stesso quello che c'e (un'attesa di sessioni si scioglie al giro dopo, senza rete)
    $lastCheck = Get-Field $state 'lastCheck'; $checkError = Get-Field $state 'checkError'
    if (Test-CheckDue $lastCheck ([int]$SupervisorConfig.updatesCheckMinutes) $Now $request) {
        if ($DryRun) { & $Test 'aggiornamento: git fetch origin (controllo dovuto)' }
        else {
            $f = Invoke-Git $Root 'fetch', 'origin', '--quiet' -AllowError
            $lastCheck = $Now.ToString('o')
            $checkError = if ($f.Code -eq 0) { $null } else { "git fetch origin e fallito: $($f.Output)" }
            if ($checkError) { & $Log 'AVVISO' "aggiornamento: $checkError" }
        }
    }

    $tip = Get-OriginTip $Root $channel
    $relation = Get-CopyRelation $loc.Head $(if ($tip) { $tip.Hash } else { $null }) `
        $(if ($tip) { Test-Ancestor $Root $loc.Head $tip.Hash } else { $false }) $(if ($tip) { Test-Ancestor $Root $tip.Hash $loc.Head } else { $false })
    $pr = @()
    if ($relation -eq 'indietro') {
        # l'indirizzo come e scritto in config, non quello riscritto da insteadOf (`remote get-url` lo espande)
        $base = ConvertTo-UrlRepoAdo (Invoke-Git $Root 'config', '--get', 'remote.origin.url' -AllowError).Output.Trim()
        $pr = @(Get-IncomingPr $Root $channel | ForEach-Object { [ordered]@{ numero = $_.Numero; title = $_.Title; url = $(if ($base) { "$base/pullrequest/$($_.Numero)" } else { $null }) } })
    }

    # C4: il ramo locale con il nome del canale, se non e quello estratto, deve essere antenato di origin/<canale>
    $localChannel = $null; $divergingLocalChannel = $false
    if ($tip -and $loc.Branch -ne $channel) {
        $h = Invoke-Git $Root 'rev-parse', '--verify', '--quiet', "refs/heads/$channel^{commit}" -AllowError
        if ($h.Code -eq 0 -and $h.Output.Trim()) {
            $localChannel = $h.Output.Trim()
            $divergingLocalChannel = -not (Test-Ancestor $Root $localChannel $tip.Hash)
        }
    }

    $observation = @{
        DivergingLocalChannelBranch = $divergingLocalChannel
        Head = $loc.Head; Tip = $(if ($tip) { $tip.Hash } else { $null }); Discarded = Get-Field $state 'discarded'
        Automatic = $settings.Automatic; Request = $request; Relation = $relation; Changes = $loc.Changes
        # blocchi senza chiusura: leggono Radice, canale e CartellaDati di questa funzione (visibili a chi e chiamato da qui) e restano nel modulo,
        # dove i test sostituiscono git, i processi e le versioni
        Requirements = { @(Get-MissingRequirements (Get-NewVersionRequirements $Root $channel) (Get-InstalledVersions)) }
        Occupancy = { Get-SuiteOccupancy $Root $DataFolder }
    }
    $step = $null; $failure = $null
    try { $step = Get-UpdateStep $observation }
    catch { $failure = $_.Exception.Message; & $Log 'ERRORE' "aggiornamento: $failure" }

    $installed = ConvertTo-StateVersion $channel $loc.Head $loc.Data
    $available = if ($tip -and $relation -ne 'uguale') { ConvertTo-StateVersion $channel $tip.Hash $tip.Data } else { $null }
    $outcome = [ordered]@{ outcome = 'errore'; when = $Now.ToString('o'); error = $failure }
    $discarded = Get-Field $state 'discarded'
    $flaggedHold = [bool](Get-Field $state 'flaggedHold')

    if ($step) {
        $previous = Get-Field $state 'lastOutcome'
        switch ($step.Outcome) {
            'invariato' { $outcome = if ($previous) { $previous } else { [ordered]@{ outcome = 'aggiornato'; when = $Now.ToString('o') } } }
            'modificheLocali' { $outcome = [ordered]@{ outcome = 'modificheLocali'; when = $Now.ToString('o'); file = @($step.File) } }
            'requisitiMancanti' {
                $outcome = [ordered]@{ outcome = 'requisitiMancanti'; when = $Now.ToString('o')
                    list = @($step.Requirements | ForEach-Object { [ordered]@{ name = $_.Name; request = $_.Request; found = $_.Found } }) }
            }
            'inAttesaSessioni' {
                # l'attesa conta dal primo giro in cui c'e stata, finche il commit da installare e lo stesso
                $same = $previous -and (Get-Field $previous 'outcome') -eq 'inAttesaSessioni' -and (Get-Field $previous 'commit') -eq $tip.Hash
                # il file riletto da una data fa un DateTime: si rimette in testo ISO UTC, com'era scritto
                $dal = if ($same) { (ConvertTo-DataUtc (Get-Field $previous 'from')).ToString('o') } else { $Now.ToString('o') }
                $outcome = [ordered]@{ outcome = 'inAttesaSessioni'; when = $Now.ToString('o'); from = $dal; commit = $tip.Hash
                    sessioni = [int]$step.Occupancy.Sessions; processes = [int]$step.Occupancy.Processes
                    beyondThreshold = (Test-HoldBeyond $dal $Now ([double]$SupervisorConfig.updateHoldHours)) }
            }
            default { $outcome = [ordered]@{ outcome = $step.Outcome; when = $Now.ToString('o') } }
        }
        # gia aggiornato e gia detto: la data dell'esito e quella dell'aggiornamento, non dell'ultimo controllo
        if ($step.Outcome -eq 'aggiornato' -and $previous -and (Get-Field $previous 'outcome') -eq 'aggiornato') { $outcome = $previous }
    }

    if ($step -and $step.Action -eq 'avanza') {
        if ($DryRun) {
            $migrate = if ($step.Migrate) { ', migrando prima le modifiche locali di ' + (@($step.File) -join ', ') + ' in impostazioni.json' } else { '' }
            & $Test "aggiornamento: avanzerei $($loc.Branch) da $($loc.Head.Substring(0, 7)) a $($tip.Hash.Substring(0, 7)) (canale $channel)$migrate, poi Install-Attrezzi.ps1 e un giro di prova dello smistatore"
        }
        else {
            $r = Invoke-Progress -Root $Root -DataFolder $DataFolder -Channel $channel -Loc $loc -LocalChannel $localChannel -Tip $tip -Step $step -Pr $pr -Now $Now -Log $Log -Send $Send
            $outcome = $r.Outcome
            if ($r.Discarded) { $discarded = $r.Discarded }
            if ($r.Outcome.outcome -eq 'aggiornato') { $flaggedHold = $false }
            $loc = Get-LocalCopy $Root
            $installed = ConvertTo-StateVersion $channel $loc.Head $loc.Data
            $tip2 = Get-OriginTip $Root $channel
            $available = if ($tip2 -and $tip2.Hash -ne $loc.Head) { ConvertTo-StateVersion $channel $tip2.Hash $tip2.Data } else { $null }
            if ($r.Outcome.outcome -eq 'aggiornato') { $pr = @() }
        }
    }
    elseif ($DryRun -and $step) {
        $detail = if ($step.Outcome -eq 'inAttesaSessioni') { " ($($step.Occupancy.Sessions) sessioni, $($step.Occupancy.Processes) processi dello smistatore)" } else { '' }
        & $Test "aggiornamento: $($step.Outcome)$detail"
    }

    # attesa oltre soglia: lo dice la vista (oltreSoglia nell'esito) e Telegram una volta
    if (-not $DryRun -and (Get-Field $outcome 'outcome') -eq 'inAttesaSessioni' -and (Get-Field $outcome 'beyondThreshold') -and -not $flaggedHold) {
        try { & $Send 'attesa' @{ To = Format-SuiteVersion $available; Hours = [int]$SupervisorConfig.updateHoldHours }; $flaggedHold = $true }
        catch { & $Log 'ERRORE' "aggiornamento: avviso dell'attesa non mandato: $($_.Exception.Message)" }
    }

    $new = [ordered]@{
        channel = $channel; automatic = [bool]$settings.Automatic; installed = $installed; available = $available
        lastCheck = $lastCheck; checkError = $checkError; lastOutcome = $outcome
        discarded = $discarded; flaggedHold = $flaggedHold; incomingPr = @($pr)
    }
    if (-not $DryRun) {
        Save-State -State $new -Path $path
        # una richiesta si chiude con un esito, tranne l'attesa delle sessioni: finche aspetta resta, anche con l'automatico spento
        if ($request -and (Get-Field $outcome 'outcome') -notin $script:RequestTheHoldThatOutcomes) { Remove-Item -LiteralPath $fileRequest -Force -ErrorAction SilentlyContinue }
    }
    $new
}

# L'avanzamento vero. Ritorna @{ Esito; Scartato }: Esito e il record per aggiornamento.json. Disabilita l'attivita dello smistatore per il
# tempo dell'operazione e la riabilita in finally (solo se l'ha disabilitata lei); dopo aver disabilitato ricontrolla sessioni e processi,
# perche un giro poteva partire fra la decisione e la disabilitazione.
function Invoke-Progress {
    [CmdletBinding()]
    param($Root, $DataFolder, $Channel, $Loc, $LocalChannel, $Tip, $Step, $Pr, [datetime]$Now, [scriptblock]$Log, [scriptblock]$Send)
    $when = $Now.ToString('o')
    $prima = $Loc.Head; $branchBefore = $Loc.Branch
    $disabled = $false
    try {
        try {
            $disabled = Disable-DispatcherTask
            $occ = Get-SuiteOccupancy $Root $DataFolder
            if ([int]$occ.Sessions -gt 0 -or [int]$occ.Processes -gt 0) {
                & $Log 'INFO' 'aggiornamento: nel frattempo e partita una sessione, aspetto'
                return @{ Outcome = [ordered]@{ outcome = 'inAttesaSessioni'; when = $when; from = $when; commit = $Tip.Hash; sessioni = [int]$occ.Sessions; processes = [int]$occ.Processes; beyondThreshold = $false }; Discarded = $null }
            }
            if ($Step.Migrate) {
                try { Invoke-SettingsMigration $Root $DataFolder @($Step.File) }
                catch {
                    & $Log 'ERRORE' "aggiornamento: migrazione delle modifiche locali non riuscita: $($_.Exception.Message)"
                    return @{ Outcome = [ordered]@{ outcome = 'modificheLocali'; when = $when; file = @($Step.File); error = $_.Exception.Message }; Discarded = $null }
                }
                & $Log 'INFO' "aggiornamento: le modifiche locali di $(@($Step.File) -join ', ') sono in impostazioni.json, i file sono ripristinati"
            }
            if ($branchBefore -eq $Channel) { [void](Invoke-Git $Root 'merge', '--ff-only', "refs/remotes/origin/$Channel") }
            else { [void](Invoke-Git $Root 'checkout', '-B', $Channel, "refs/remotes/origin/$Channel") }
            $failure = Test-InstalledVersion $Root
        }
        catch { $failure = $_.Exception.Message }
        if ($failure) {
            $timeHead = (Invoke-Git $Root 'rev-parse', 'HEAD' -AllowError).Output.Trim()
            $timeBranch = (Invoke-Git $Root 'rev-parse', '--abbrev-ref', 'HEAD' -AllowError).Output.Trim()
            if ($timeHead -ne $prima -or $timeBranch -ne $branchBefore) {
                try { Restore-PreviousCopy $Root $prima $branchBefore $Channel $LocalChannel }
                catch {
                    # la copia non e tornata: non e verificata e non e quella di prima. Mai "aggiornato": errore, con dove e rimasta, e un avviso urgente
                    $time = (Invoke-Git $Root 'rev-parse', 'HEAD' -AllowError).Output.Trim()
                    $msg = "il ritorno alla versione di prima non e riuscito ($($_.Exception.Message)); copia lasciata a $time, dopo l'errore: $failure"
                    & $Log 'ERRORE' "aggiornamento: $msg"
                    try { & $Send 'copiaRotta' @{ Hash = $time; Prima = $prima; Error = $msg } } catch { & $Log 'ERRORE' "aggiornamento: avviso urgente non mandato: $($_.Exception.Message)" }
                    return @{ Outcome = [ordered]@{ outcome = 'errore'; when = $when; error = $msg; copyLeftAt = $time; discardedCommit = $Tip.Hash }; Discarded = $Tip.Hash }
                }
                # la versione di prima si reinstalla: l'installazione della nuova poteva aver cambiato giunzioni, hook o pianificazione
                $re = Invoke-ChildProcess -Script (Join-Path $Root 'setup/Install-Attrezzi.ps1') -Arguments @('-Rules', '-Hook', '-Schedule', '-MainRoot', (ConvertTo-InstallationRoot $Root)) -TimeoutSeconds $script:InstallationTimeoutSeconds
                if ($re.Timeout -or $re.Code -ne 0) { $failure += " | anche la reinstallazione della versione di prima non e riuscita: $(if ($re.Timeout) { 'timeout' } else { "codice $($re.Code) $($re.Output)" })" }
            }
            & $Log 'ERRORE' "aggiornamento a $($Tip.Hash.Substring(0, 7)) fallito, tornato a $($prima.Substring(0, 7)): $failure"
            try { & $Send 'fallito' @{ To = $Tip.Hash.Substring(0, 7); Error = $failure } } catch { & $Log 'ERRORE' "aggiornamento: avviso del fallimento non mandato: $($_.Exception.Message)" }
            return @{ Outcome = [ordered]@{ outcome = 'fallitoTornatoIndietro'; when = $when; error = $failure; discardedCommit = $Tip.Hash }; Discarded = $Tip.Hash }
        }
        & $Log 'INFO' "aggiornamento: $($prima.Substring(0, 7)) -> $($Tip.Hash.Substring(0, 7)) (canale $Channel), $(@($Pr).Count) PR"
        try {
            & $Send 'aggiornato' @{
                From = (Format-SuiteVersion (ConvertTo-StateVersion $Channel $prima $Loc.Data)); To = (Format-SuiteVersion (ConvertTo-StateVersion $Channel $Tip.Hash $Tip.Data))
                Pr = @($Pr | ForEach-Object { [pscustomobject]@{ Numero = $_.numero; Title = $_.title; Url = $_.url } })
            }
        }
        catch { & $Log 'ERRORE' "aggiornamento: avviso dell'aggiornamento non mandato: $($_.Exception.Message)" }
        @{ Outcome = [ordered]@{ outcome = 'aggiornato'; when = $when; from = $prima.Substring(0, 7); to = $Tip.Hash.Substring(0, 7) }; Discarded = $null }
    }
    finally {
        if ($disabled) {
            try { Enable-DispatcherTask }
            catch { & $Log 'ERRORE' "aggiornamento: l'attivita dello smistatore non si riabilita (riabilitala da Utilita di pianificazione): $($_.Exception.Message)" }
        }
    }
}

Export-ModuleMember -Function Get-UpdateChannel, ConvertTo-ComparableVersion, Get-MissingRequirements, ConvertFrom-LogPrLines, Get-CopyRelation,
    Get-ModifiedFiles, Get-UpdateStep, Test-CheckDue, Test-HoldBeyond, Format-SuiteVersion, ConvertTo-UrlRepoAdo, Get-MigratableFiles,
    Get-UpdatePath, Get-UpdateRequestPath, Write-UpdateRequest, Read-UpdateState,
    Get-LocalCopy, Get-OriginTip, Test-Ancestor, Get-IncomingPr, Get-NewVersionRequirements, Disable-DispatcherTask, Enable-DispatcherTask,
    Get-SuiteOccupancy, Get-InstalledVersions, Invoke-ChildProcess, Invoke-SettingsMigration, Restore-PreviousCopy, ConvertTo-InstallationRoot, Test-InstalledVersion,
    Invoke-SuiteUpdate, Invoke-Progress
