#requires -Version 7
# Un giro dello smistatore: legge le card con il tag degli agenti, costruisce per ognuna un'istantanea, chiede ad
# Get-Azioni cosa fare ed esegue le azioni. Nessun modello: se non c'e niente da fare non spende niente.
#   pwsh -NoProfile -File src/Smistatore.ps1 [-Card <id>] [-WhatIf]
# Con -WhatIf stampa le azioni e non scrive da nessuna parte (Azure DevOps, stato, registro, log, processi).
# Il codice di uscita e 0 anche se una card fallisce: l'errore va nel log e sulla card.
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
[CmdletBinding()]
param(
    [int]$Card = 0,
    [switch]$WhatIf,
    [Alias('CartellaDati')][string]$DataFolder,
    [Alias('Radice')][string]$Root,
    # Il file non segreto che l'installatore scrive con la scadenza dei PAT; serve ai test.
    [Alias('PercorsoPatInfo')][string]$PatInfoPath = (Join-Path $HOME '.claude/pat-info.json')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
foreach ($m in 'Comune', 'StoredData', 'Config', 'Ado', 'Stato', 'Decisioni', 'Collaudo', 'Sessioni', 'Worktree', 'Card') {
    Import-Module (Join-Path $PSScriptRoot "$m.psm1") -Global
}
# La stessa cartella dati di card.ps1: le sessioni lanciate la ricevono in ATTREZZI_DATI (la imposta Start-SessioneRuolo).
if (-not $DataFolder) { $DataFolder = Get-DataFolder }
$script:StatePath = Join-Path $DataFolder 'stato.json'
$script:QuotaPath = Join-Path $DataFolder 'quota.json'
$script:ThresholdPath = Get-DefaultQuotaThresholdPath $DataFolder
# Come Get-FaseSessione (Sessioni.psm1) chiede se un processo e vivo: da qui, dove i test sostituiscono Test-SessioneViva.
$script:LivenessTest = { param($ProcessId, $Startup) Test-AliveSession -ProcessId $ProcessId -Startup $Startup }
. (Join-Path $PSScriptRoot 'Istantanea.ps1')

# ---- log ---------------------------------------------------------------------------------------------------------

function Write-Log([string]$Level, [string]$Message) {
    $line = '{0} {1} {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($WhatIf) { return }
    $file = Get-FileLog $DataFolder (Get-Date)
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::AppendAllText($file, $line + "`n", [Text.UTF8Encoding]::new($false))
}

function Write-Test([string]$Message) { Write-Host "[WhatIf] $Message" }

# ---- piccoli aiuti -----------------------------------------------------------------------------------------------

function Get-StateName($Cfg, [string]$Key) { [string]$Cfg.States.$Key }

# Una riga nel registro dell'apprendimento (D46). Il registro e un di piu: se non si scrive il giro prosegue. Con -WhatIf
# non si scrive.
function Write-Learning([int]$Id, [string]$Repo, [string]$Type, [string]$Role, [string]$Reason, [string]$Lesson, [string]$Outcome) {
    if ($WhatIf) { return }
    try { Add-LearningLine -DataFolder $DataFolder -Card $Id -Repo $Repo -Type $Type -Role $Role -Reason $Reason -Lesson $Lesson -Outcome $Outcome }
    catch { Write-Log 'WARN' "card ${Id}: riga '$Type' non scritta nel registro dell'apprendimento: $($_.Exception.Message)" }
}

# Tag di attesa, commento [smistatore] con la menzione a Titolare e una riga di log. Telegram lo manda il supervisore (D51), che
# ritrova l'on-hold dalla card. Per e il valore di inAttesaPer.
# Causa: perche si e fermata la sessione, per chi deve decidere se l'on-hold si toglie da solo (D51): silenzio, morta,
# fallita, scritture. Senza Causa (ogni altra attesa) il segno si cancella, cosi non resta quello di un on-hold di prima.
# D57: il commento finisce con "Cosa fare". Il gesto viene dalle righe "Per Titolare:" dell'ultima sessione (di solito il
# responsabile, nella passata D42), altrimenti e quello predefinito; si tiene in indicazioniAttesa per vista e supervisore.
function Set-OnHold($Cfg, $CardAdo, $Sc, [string]$Titolare, [string]$Reason, $Target, [string]$Cause = '') {
    $latest = Get-LastCardSession $Sc
    $directions = Get-HoldDirections ([string](Get-Field (Get-Field $latest 'Session') 'text')) $Reason $Target $Cause
    $whatToDo = Format-WhatToDo $directions $Target
    [void](Set-AdoCard -Id $CardAdo.Id -AddTag @([string]$Cfg.States.tagOnHold))
    [void](Add-AdoComment -Id $CardAdo.Id -Text "[smistatore] $Reason`n`n$whatToDo" -Mention $Titolare)
    $Sc['holdDirections'] = $directions
    $Sc['onHoldFor'] = $Target
    $Sc['holdCause'] = if ($Cause) { $Cause } else { $null }
    $Sc['removedHoldByDispatcher'] = $null
    # un on-hold e un fatto che qualcuno deve poter ritrovare nel log
    Write-Log 'INFO' (Format-LogLine 'OnHold' @($CardAdo.Id, $Reason, $Target))
    $CardAdo.Tag = @($CardAdo.Tag) + [string]$Cfg.States.tagOnHold
    # chi si e fermato e l'ultimo ruolo che ha lavorato sulla card; il repo dalla mappa, qui la voce non c'e
    Write-Learning ([int]$CardAdo.Id) ([string](Get-Field (Find-MapEntry -Map $Cfg.Map -Area $CardAdo.Area) 'repo')) 'onHold' ([string](Get-Field $Sc 'lastRole')) $Reason
}

# D42: annulla la passata appena avviata (il responsabile non e partito): il tipo esce dall'elenco delle passate fatte e
# l'attesa in esame si dimentica, cosi la prossima volta la passata riparte invece di contare come fatta.
function Undo-HoldPass($Sc) {
    $key = [string](Get-Field (Get-Field $Sc 'holdUnderConsideration') 'key')
    $Sc['donePasses'] = @(@(Get-Field $Sc 'donePasses') | Where-Object { $null -ne $_ -and [string]$_ -ne $key })
    $Sc['holdUnderConsideration'] = $null
}

# ---- sessioni finite o silenziose (passo 2) ----------------------------------------------------------------------

# Cosa ha cambiato nel worktree della card una sessione di un ruolo in sola lettura, come frase per il commento; $null
# se niente, o se la sessione e partita senza impronta (dev, la copia principale, una sessione nata prima del controllo).
# Togliere Write ed Edit a un ruolo non gli toglie la shell: questo e il punto che se ne accorge. Se il worktree non si
# riesce a leggere lo dice, perche un controllo che salta in silenzio vale come se non ci fosse.
function Get-ReadOnlyWrites($S) {
    $prima = Get-Field $S 'fingerprint'
    if ($null -eq $prima) { return $null }
    $role = [string]$S['role']
    $folder = [string](Get-Field $S 'folder')
    try { $differences = @(Compare-WorktreeFingerprint -Prima $prima -Dopo (Get-WorktreeFingerprint -Folder $folder)) }
    catch { return "$role lavora in sola lettura, ma non sono riuscito a controllare che il worktree $folder sia rimasto com'era: $($_.Exception.Message)." }
    if ($differences.Count -eq 0) { return $null }
    "$role lavora in sola lettura, ma durante la sua sessione il worktree $folder e cambiato: $($differences -join '; ')."
}

# D51: a sessione finita con un result si tiene l'ultima lettura dell'uso delle finestre di token. Se la sessione e
# finita sul limite si scrive anche la pausa (reset piu margine). La pausa gia scritta resta se questa sessione non ne porta una.
function Save-SessionQuota($Outcome, $Now, $Limit, $Margin) {
    Update-QuotaFromOutcome -Outcome $Outcome -Now $Now -Limit $Limit -Margin $Margin -Path $script:QuotaPath
}

# La sessione chiusa senza risultato: se e viva (silenzio) si ferma, altrimenti si logga com'e finita; poi la riga nel
# registro dei consumi, vuota, con la causa al posto dell'esito.
function Write-ClosingWithoutResult([int]$Id, $AreaEntry, $S, $Outcome, $Phase) {
    $role = [string]$S['role']
    if ($Phase.Alive) {
        Write-Log 'WARN' "card ${Id}: sessione $($S['id']) ($role) in silenzio da piu di $($Phase.Silence) minuti, la chiudo"
        Stop-Session -Pid ([int]$S['pid']) -Startup (Get-Field $S 'startup')
    }
    else {
        Write-Log 'WARN' "card ${Id}: sessione $($S['id']) ($role) terminata senza un result, la chiudo come errore"
        $lastLines = Get-SessionErrors -Id $S['id'] -DataFolder $DataFolder
        if ($lastLines) { Write-Log 'WARN' "card ${Id}: ultime righe degli errori della sessione $($S['id']): $lastLines" }
    }
    $empty = [pscustomobject]@{ Turns = 0; TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0 }
    Write-SessionLog -DataFolder $DataFolder -Line (New-LogLine $Id $AreaEntry $S $empty (Get-Now).ToString('o') $Phase.Cause)
}

# I consumi di una sessione finita come si scrivono sulla card: token totali e minuti (per eccesso).
function Get-SessionConsumption($Outcome) {
    [pscustomobject]@{ Sum = (Get-TotalTokens $Outcome); Minutes = [int64][math]::Ceiling([double]$Outcome.DurationMs / 60000) }
}

# La sessione finita: la riga nel registro dei consumi e i consumi sommati alla card (se si legge e sta nella mappa).
function Write-FinishedClosing([int]$Id, $CardAdo, $AreaEntry, $S, $Outcome, [string]$End, [bool]$ForLimit = $false) {
    $logOutcome = if ($ForLimit) { 'limite' } elseif ($Outcome.Error) { 'errore' } elseif ($Outcome.Outcome) { [string]$Outcome.Outcome } else { '' }
    Write-SessionLog -DataFolder $DataFolder -Line (New-LogLine $Id $AreaEntry $S $Outcome $End $logOutcome)
    if ($null -ne $CardAdo -and $null -ne $AreaEntry) {
        $c = Get-SessionConsumption $Outcome
        try {
            $fields = Get-AdoConsumptionFields
            [void](Set-AdoCard -Id $Id -Fields @{
                $fields.Total = [int64]$CardAdo.TotalConsumption + $c.Sum
                $fields.Minutes = [int64]$CardAdo.AgentMinutes + $c.Minutes
            })
            $CardAdo.TotalConsumption = [int64]$CardAdo.TotalConsumption + $c.Sum
            $CardAdo.AgentMinutes = [int64]$CardAdo.AgentMinutes + $c.Minutes
        }
        catch { Write-Log 'ERRORE' "card ${Id}: consumi non scritti sulla card: $($_.Exception.Message)" }
    }
    else { Write-Log 'WARN' "card ${Id}: consumi non scritti sulla card (non leggibile o non nella mappa); restano nel registro" }
}

# Le lezioni che il ruolo dice di aver seguito (righe LEZIONE: <id> del testo finale): una riga ciascuna nel registro
# dell'apprendimento, da cui si vede quali lezioni lavorano.
# La riga porta l'esito della sessione (bloccato, bivio, finito...): e da li che si sa se la lezione e stata applicata in una
# sessione che poi si e fermata.
function Write-AppliedLessons([int]$Id, $AreaEntry, [string]$Role, $Outcome) {
    foreach ($lesson in @(Get-Field $Outcome 'Lessons')) {
        Write-Learning $Id ([string](Get-Field $AreaEntry 'repo')) 'lezioneApplicata' $Role '' ([string]$lesson) ([string](Get-Field $Outcome 'Outcome'))
    }
}

# Chiude la sessione di una card. CardAdo e Voce possono mancare (card cancellata o non leggibile, area uscita dalla mappa):
# la sessione si chiude e si registra lo stesso, altrimenti resterebbe valorizzata e terrebbe occupato un posto per sempre.
# Senza l'una o l'altra la card non si tocca: niente consumi, niente on-hold, solo il log.
function Close-Session($Cfg, [int]$Id, $CardAdo, $AreaEntry, $Sc, [string]$Titolare) {
    $s = $Sc['session']
    $role = [string]$s['role']
    $outcome = Get-SessionOutcome -Id $s['id'] -DataFolder $DataFolder
    $now = Get-Now
    $suCard = $null -ne $CardAdo -and $null -ne $AreaEntry
    $phase = Get-SessionPhase $Cfg $s $outcome $script:LivenessTest (Get-Now)
    if ($phase.Phase -eq 'inCorso') { return }

    if ($phase.Phase -eq 'senzaRisultato') {
        $alive = $phase.Alive
        $silence = $phase.Silence
        $cause = $phase.Cause
        $reason = if ($alive) { "La sessione di $role e rimasta in silenzio per piu di $silence minuti ed e stata chiusa. Si puo riprendere togliendo il tag $($Cfg.States.tagOnHold)." }
        else { "La sessione di $role e terminata senza dare un risultato (il processo non c'e piu): non riprovo da solo. Gli ultimi errori sono nel log dello smistatore." }
        if ($WhatIf) { Write-Test "card ${Id}: la sessione $($s['id']) ($role) $(if ($alive) { "e in silenzio da piu di $silence minuti" } else { 'e terminata senza risultato' }): la chiuderei$(if ($suCard) { $(if ([int](Get-Field $Sc 'automaticResumes') -lt 1) { ' e la riprenderei da sola, senza on-hold (se non ci sono scritture D39)' } else { ' e metterei la card in on-hold' }) })"; return }
        # la card va gia in on-hold: se il ruolo era in sola lettura e ha cambiato il worktree, il motivo lo dice
        $writes = Get-ReadOnlyWrites $s
        if ($writes) { $reason += " $writes" }
        Write-ClosingWithoutResult $Id $AreaEntry $s $outcome $phase
        # ultimaSessione tiene l'id (serve a riprenderla) ma non ha una fine. Se il processo e morto senza scrivere un solo
        # evento la sessione non e mai nata: senza id, chi riprende la card ne lancia una nuova invece di un --resume a vuoto.
        $born = $alive -or ($null -ne $outcome -and [int](Get-Field $outcome 'Events') -gt 0)
        $Sc['lastSession'][$role] = @{ id = $(if ($born) { $s['id'] } else { $null }); role = $role; start = $s['start']; end = $null; outcome = $null; text = $null; error = ($cause -eq 'errore'); task = (Get-Field $s 'task'); reason = (Get-Field $s 'reason') }
        $Sc['lastRole'] = $role
        $Sc['session'] = $null
        # D51: la prima volta per card (e senza scritture D39) silenzio o processo morto non e un on-hold: la sessione si
        # riprende da sola, con un commento senza menzione. Dal secondo fermo si ferma come sempre.
        if ($suCard -and -not $writes -and [int](Get-Field $Sc 'automaticResumes') -lt 1) {
            $Sc['onHoldFor'] = 'sessione'
            $Sc['removedHoldByDispatcher'] = $true
            $Sc['automaticResumes'] = [int](Get-Field $Sc 'automaticResumes') + 1
            $Sc['holdCause'] = $null
            $what = if ($cause -eq 'silenzio') { "e rimasta in silenzio per piu di $silence minuti ed e stata chiusa" } else { "e terminata senza dare un risultato (il processo non c'e piu)" }
            Write-Log 'INFO' "card ${Id}: sessione $($s['id']) ($role) ${what}: la riprendo da sola, una volta, senza on-hold"
            try { [void](Add-AdoComment -Id $CardAdo.Id -Text "[smistatore] La sessione di $role $what. La riprendo da sola, una volta: se si ferma di nuovo la card va in on-hold.") }
            catch { Write-Log 'WARN' "card ${Id}: commento della ripresa automatica non scritto: $($_.Exception.Message)" }
        }
        elseif ($suCard) { Set-OnHold $Cfg $CardAdo $Sc $Titolare $reason 'sessione' -Cause $(if ($writes) { 'scritture' } elseif ($cause -eq 'silenzio') { 'silenzio' } else { 'morta' }) }
        else { Write-Log 'WARN' "card ${Id}: sessione chiusa ($cause), ma la card non e leggibile o non e nella mappa: nessun on-hold" }
        return
    }

    $consumption = Get-SessionConsumption $outcome
    $sum = $consumption.Sum
    $minutes = $consumption.Minutes
    # D51: il limite di token non e una sessione fallita ma una pausa. Un limite senza reset (Limite null) resta un errore normale.
    $limit = Get-Field $outcome 'Limit'
    $forLimit = $null -ne $limit -and $null -ne (Get-Field $limit 'Reset')
    $margin = [double](Get-Field $Cfg.Limits 'quotaMarginMinutes')
    if ($WhatIf) {
        if ($forLimit) { Write-Test "card ${Id}: la sessione $($s['id']) ($role) si e fermata sul limite di token (finestra $($limit.Window), reset $(([datetime]$limit.Reset).ToString('o'))): scriverei la pausa in quota.json, il registro, sommerei $sum e $minutes min alla card, niente on-hold" }
        else { Write-Test "card ${Id}: la sessione $($s['id']) ($role) e finita (esito $($outcome.Outcome), errore $($outcome.Error)): scriverei il registro, sommerei $sum e $minutes min alla card" }
        return
    }
    $end = $now.ToString('o')
    try { Save-SessionQuota $outcome $now $(if ($forLimit) { $limit } else { $null }) $margin }
    catch { Write-Log 'ERRORE' "card ${Id}: quota.json non scritto: $($_.Exception.Message)" }
    Write-FinishedClosing $Id $CardAdo $AreaEntry $s $outcome $end -ForLimit $forLimit
    # un blocco o un bivio e il segno che al ruolo mancava qualcosa: e da qui che il mentore, poi, sa dove guardare
    if (-not $outcome.Error -and $outcome.Outcome -in 'bloccato', 'bivio') { Write-Learning $Id ([string](Get-Field $AreaEntry 'repo')) 'blocco' $role "$($outcome.Outcome): $($outcome.Text)" }
    Write-AppliedLessons $Id $AreaEntry $role $outcome

    # una sessione fallita non lascia un esito: chi riprende la card ricomincia da li
    $Sc['lastSession'][$role] = @{
        id = $s['id']; role = $role; start = $s['start']; end = $end; turns = $outcome.Turns; task = (Get-Field $s 'task'); reason = (Get-Field $s 'reason')
        outcome = $(if ($outcome.Error -or $forLimit) { $null } else { $outcome.Outcome }); text = $outcome.Text; error = [bool]($outcome.Error -and -not $forLimit)
    }
    $Sc['lastRole'] = $role
    $Sc['session'] = $null
    # il log dice anche se la sessione e fallita: con l'esito soltanto sembrava riuscita mentre la card andava in on-hold
    $finishedAs = if ($outcome.Error) { 'FALLITA' } else { 'finita' }
    $logDenied = if (@($outcome.Denied).Count -gt 0) { ", comandi negati: $(@($outcome.Denied).Count)" } else { '' }
    $pauseUntil = ([datetime]$(if ($forLimit) { $limit.Reset } else { $now })).ToUniversalTime().AddMinutes($margin)
    if ($forLimit) { Write-Log 'INFO' "card ${Id}: sessione $($s['id']) ($role) ferma sul limite di token (finestra $($limit.Window)), nessun lancio fino al $($pauseUntil.ToString('o')), poi riprende; $sum token, $minutes min" }
    else { Write-Log 'INFO' "card ${Id}: sessione $($s['id']) ($role) $finishedAs, esito '$($outcome.Outcome)'$logDenied, $sum token, $minutes min" }
    $writes = Get-ReadOnlyWrites $s
    if ($writes) { Write-Log 'WARN' "card ${Id}: $writes" }
    # Un ruolo in sola lettura che ha cambiato il worktree si ferma anche se poi ha trovato il limite (D39): niente pausa
    # con ripresa, va nel ramo dell'errore qui sotto, che mette l'on-hold con l'elenco delle scritture.
    if ($forLimit -and $writes) { $forLimit = $false; $Sc['lastSession'][$role]['error'] = $true }
    if ($forLimit) {
        # Niente on-hold ne Telegram: la pausa e in quota.json e Get-Decisione riprende la sessione dopo. Il segno resta
        # senza il tag: e la strada della ripresa dopo un on-hold per 'sessione', ma senza persona di mezzo.
        $Sc['onHoldFor'] = 'quota'
        if ($suCard) {
            $local = $pauseUntil.ToLocalTime()
            $when = if ($local.Date -eq (Get-Date).Date) { $local.ToString('HH:mm') } else { $local.ToString('HH:mm') + ' del ' + $local.ToString('dd/MM') }
            try { [void](Add-AdoComment -Id $CardAdo.Id -Text "[smistatore] La sessione di $role si e fermata sul limite di token e riprende da sola dopo le $when.") }
            catch { Write-Log 'WARN' "card ${Id}: commento sul limite di token non scritto: $($_.Exception.Message)" }
        }
    }
    elseif ($outcome.Error -and $suCard) {
        Set-OnHold $Cfg $CardAdo $Sc $Titolare "La sessione di $role e fallita (errore, oppure comandi negati dai permessi): non riprovo da solo. Il registro delle sessioni ha i dettagli.$(if ($writes) { " $writes" })" 'sessione' -Cause 'fallita'
    }
    elseif ($writes -and $suCard) {
        # Il giudizio di chi ha toccato cio che doveva solo leggere non si applica: la card si ferma, e tolto l'on-hold
        # il ruolo riparte sul worktree che la persona ha lasciato.
        $said = if ($outcome.Outcome) { "L'esito '$($outcome.Outcome)' della sessione non lo applico. " } else { '' }
        Set-OnHold $Cfg $CardAdo $Sc $Titolare "$writes ${said}Guarda il worktree, rimettilo com'era o tieni cio che serve, poi togli il tag $($Cfg.States.tagOnHold): $role riparte." 'sessione' -Cause 'scritture'
    }
    elseif ($suCard) {
        # L'esito sta sempre sulla card, nello stesso formato: il commento dell'agente non sempre lo dice in chiaro (card 23)
        $textOutcome = if ($outcome.Outcome) { "**$($outcome.Outcome)**" } else { 'senza riga ESITO' }
        $text = "[smistatore] Sessione $($s['id']) finita: ruolo $role, esito $textOutcome."
        $withDenied = @($outcome.Denied).Count -gt 0
        if ($withDenied) {
            # la card prosegue con l'esito della sessione; la persona sa che qualcosa ha provato a uscire dai permessi
            $tools = (@($outcome.Denied) | Sort-Object -Unique) -join ', '
            $text += " Le sono stati negati $(@($outcome.Denied).Count) comandi ($tools): la card prosegue, il dettaglio e nella sessione. Se servivano, vanno rivisti i permessi del ruolo."
        }
        try {
            if ($withDenied) { [void](Add-AdoComment -Id $CardAdo.Id -Text $text -Mention $Titolare) }
            else { [void](Add-AdoComment -Id $CardAdo.Id -Text $text) }
        }
        catch { Write-Log 'WARN' "card ${Id}: commento di fine sessione non scritto: $($_.Exception.Message)" }
    }
}
# La cartella in cui lavora un mentore (vuota, sua: non e ne il worktree della card ne la copia del repo) sta sotto
# <dati>/mentori. Si toglie solo li dentro: lo stato e un file che qualcuno puo aver toccato, e un percorso letto da li non
# deve poter cancellare altro. Best effort: una cartella che resta e solo spazio, non ferma la chiusura.
function Remove-MentorFolder([string]$Folder) {
    if (-not $Folder -or $WhatIf) { return }
    try {
        $inside = [IO.Path]::GetFullPath((Join-Path $DataFolder 'mentori')).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        $thisOne = [IO.Path]::GetFullPath($Folder)
        if ($thisOne.StartsWith($inside, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $thisOne)) { Remove-Item -LiteralPath $thisOne -Recurse -Force -ErrorAction Stop }
    }
    catch { Write-Log 'WARN' "la cartella del mentore '$Folder' non si e potuta togliere: $($_.Exception.Message)" }
}

# Un mentore e un di piu: finito (bene, male o morto) si registra e sparisce, ma la card non si ferma e non cambia
# stato. Restituisce vero se la sessione e chiusa. Il mentore non chiude con una riga ESITO utile al flusso: conta solo
# che sia finito, per il registro e per i consumi.
function Close-Mentor($Cfg, [int]$Id, $CardAdo, $AreaEntry, $M) {
    $outcome = Get-SessionOutcome -Id $M['id'] -DataFolder $DataFolder
    $phase = Get-SessionPhase $Cfg $M $outcome $script:LivenessTest (Get-Now)
    if ($phase.Phase -eq 'inCorso') { return $false }
    if ($WhatIf) { Write-Test "card ${Id}: il mentore $($M['id']) e finito o fermo: lo chiuderei e scriverei il registro"; return $false }
    if ($phase.Phase -eq 'senzaRisultato') { Write-ClosingWithoutResult $Id $AreaEntry $M $outcome $phase; Remove-MentorFolder (Get-Field $M 'folder'); return $true }
    Write-FinishedClosing $Id $CardAdo $AreaEntry $M $outcome (Get-Now).ToString('o')
    # D51: la quota e una sola, anche la sessione di un mentore ne porta la lettura. Niente pausa: un mentore che trova il
    # limite e un mentore fallito, la card non si tocca.
    try { Save-SessionQuota $outcome (Get-Now) $null ([double](Get-Field $Cfg.Limits 'quotaMarginMinutes')) }
    catch { Write-Log 'ERRORE' "card ${Id}: quota.json non scritto: $($_.Exception.Message)" }
    $consumption = Get-SessionConsumption $outcome
    $finishedAs = if ($outcome.Error) { 'FALLITO' } else { 'finito' }
    Write-Log $(if ($outcome.Error) { 'WARN' } else { 'INFO' }) "card ${Id}: mentore $($M['id']) $finishedAs, $($consumption.Sum) token, $($consumption.Minutes) min"
    Remove-MentorFolder (Get-Field $M 'folder')
    $true
}

# I mentori in corso di una card: quelli chiusi escono da mentori, gli altri restano. Uno alla volta: se la chiusura del
# secondo lancia, il primo e gia fuori dall'elenco (il giro salva lo stato anche dopo l'errore) e il giro dopo non lo
# registra una seconda volta, con i consumi sommati due volte alla card.
function Close-Mentors($Cfg, [int]$Id, $CardAdo, $AreaEntry, $Sc) {
    $remaining = [System.Collections.Generic.List[object]]::new()
    foreach ($m in @($Sc['mentors'])) { if ($null -ne $m) { $remaining.Add($m) } }
    foreach ($m in @($remaining)) {
        if (-not (Close-Mentor $Cfg $Id $CardAdo $AreaEntry $m)) { continue }
        [void]$remaining.Remove($m)
        if (-not $WhatIf) { $Sc['mentors'] = @($remaining) }
    }
}

# ---- le azioni (passo 3) -----------------------------------------------------------------------------------------

function Invoke-Action($Cfg, $K, $Az) {
    $card = $K.Card; $sc = $K.Sc; $areaEntry = $K.AreaEntry
    switch ($Az.Type) {
        'LanciaSessione' {
            $role = [string]$Az.Role
            # dev scrive il codice e reviewer rivede il ramo: tutti e due lavorano solo nel worktree della card. Se non c'e
            # (tolto a mano, o rimosso dopo la PR) l'azione fallisce e la card va in on-hold: mai nella copia principale.
            # responsabile non ha strumenti di scrittura dei file e puo leggere la copia principale.
            # D52: la card di chiusura ha un worktree in sola lettura (detached su origin/<ramo della funzionalita>): lo crea, o lo riporta al
            # ramo aggiornato, ogni lancio che Decisioni segna con WorktreeChiusura (il collaudatore, anche alla ripresa). Poi vale come
            # ogni worktree di card: il ruolo ci lavora e l'impronta (D39) controlla che non lo cambi.
            if (Get-Field $Az 'WorktreeClosing') {
                if (-not $sc['branch']) { throw 'La card di chiusura non ha un ramo salvato: non posso preparare il worktree in sola lettura' }
                $sc['folder'] = [string](Update-ClosingWorktree -AreaEntry $areaEntry -Card $card -Branch ([string]$sc['branch'])).Folder
            }
            $hasWorktree = $sc['folder'] -and (Test-Path -LiteralPath $sc['folder'])
            if ($hasWorktree) { $folder = [string]$sc['folder'] }
            elseif ($role -in 'dev', 'reviewer', 'collaudatore') {
                throw "La card non ha un worktree utilizzabile (cartella salvata: '$($sc['folder'])'): $role non parte nella copia principale di $($areaEntry.repo)"
            }
            else { $folder = [string]$areaEntry.folder }
            $latest = if ($sc['lastSession'].Contains($role)) { $sc['lastSession'][$role] } else { $null }
            $idTask = if ($Az.Task) { [int]$Az.Task } else { 0 }
            # un task parte con contesto pulito: la sessione di un altro task non si riprende, qualunque sia la cache
            $otherTask = $idTask -gt 0 -and $latest -and [int](Get-Field $latest 'task') -ne $idTask
            $resume = $null
            if ($latest -and $latest['id'] -and -not $otherTask -and ($Az.Resume -or (Test-Resumable -LastSession $latest -Limits $Cfg.Limits))) { $resume = [string]$latest['id'] }
            elseif ($Az.Resume) { Write-Log 'WARN' "card $($card.Id): non c'e una sessione di $role da riprendere, ne parte una nuova" }

            # L'allegato (rilievi, bivio, log della build) non va nel messaggio: Start-SessioneRuolo lo scrive in un file e passa il percorso.
            $lines = @("Card $($card.Id) nel repo $($areaEntry.repo).", "Motivo: $($Az.Reason).")
            # Una ripresa dopo l'on-hold continua una conversazione che si era fermata su una conclusione: senza dirle che
            # qualcosa e cambiato la ripete (card 23). Il brief va riletto dal file, che puo essere stato corretto nel frattempo.
            if ($Az.Reason -eq 'ripresa') {
                # dopo il fatto della passata del responsabile (D42) l'on-hold non c'e mai stato: a cambiare la causa e stato lui
                $who = if ($Az.Contains('AfterAutomaticResume') -and $Az['AfterAutomaticResume']) { "La tua sessione era stata chiusa dallo smistatore (in silenzio da troppo, oppure il processo era terminato senza risultato): nessuno ha tolto un on-hold. Riprendi da dove eri arrivato." }
                elseif ($Az.Contains('DopoQuota') -and $Az['DopoQuota']) { "La tua sessione si era fermata per il limite di token: nessuno ha tolto un on-hold e non e cambiato niente, la quota e tornata. Continua da dove eri arrivato." }
                elseif ($Az.Contains('AfterPass') -and $Az['AfterPass']) { "Il responsabile ha esaminato l'attesa per cui la card si stava fermando e ha sistemato la causa: leggi il suo commento sulla card, dice cosa ha cambiato." }
                    else { "Chi ha la card ha tolto l'on-hold: qualcosa e cambiato da quando ti sei fermato." }
                $lines += "$who Prima di concludere rileggi con Read il brief del tuo ruolo, $(Join-Path $Root ([string]$Cfg.Roles.$role.brief)), perche le regole possono essere state corrette, e i commenti sulla card dopo il tuo ultimo, che possono contenere una risposta o una decisione. Poi riprendi il lavoro con le regole di adesso."
            }
            # Validazione rossa: il log lo scarica lo smistatore, perche dev non ha il PAT. Se non si legge, dev parte lo
            # stesso con il link e il motivo, e decide lui se fermarsi.
            $attachment = $Az.Attachment
            if ($role -eq 'dev' -and $Az.Reason -eq 'rossa' -and $K.Pr -and (Get-Field $K.Pr 'BuildId')) {
                $errors = try { Get-AdoBuildErrors -Project $areaEntry.adoProject -BuildId ([int]$K.Pr.BuildId) }
                catch { "Il log della build non e stato letto: $($_.Exception.Message)" }
                $attachment = "Build fallita: $($Az.Attachment)`n`n$errors"
            }
            # D52, gruppo 5: la card che allinea il ramo della funzionalita a develop ha come base quel ramo (la PR va li) ma il lavoro e unire
            # origin/develop: il brief lo dice per il tag, e il messaggio lo ricorda a ogni lancio di dev (il primo e conflitti)
            if ($role -eq 'dev' -and @($card.Tag) -contains [string]$Cfg.States.tagAlignDevelop) {
                $lines += "La card ha il tag $($Cfg.States.tagAlignDevelop): il tuo lavoro e unire origin/develop nel ramo della card (non origin/$((Get-CardDestination $sc))), come dice il brief."
            }
            # La sessione di un task lo sa dal messaggio e da ATTREZZI_TASK (la imposta Start-SessioneRuolo).
            if ($idTask -gt 0) {
                $tt = @($K.Task | Where-Object { [int](Get-Field $_ 'Id') -eq $idTask }) | Select-Object -First 1
                $title = if ($tt) { ": $(Get-Field $tt 'Title')" } else { '' }
                $lines += "Task $idTask$title."
            }
            # Base: il ramo verso cui va la PR della card (ATTREZZI_BASE: dev e reviewer fanno il diff e il merge li, D52)
            $p = @{ Card = [int]$card.Id; Role = $role; Message = ($lines -join "`n"); Folder = $folder
                Config = $Cfg; Root = $Root; DataFolder = $DataFolder; Repo = [string]$areaEntry.repo; Base = (Get-CardDestination $sc) }
            # il collaudatore riceve le credenziali di prova del repo, se ci sono (spec, sezione 20)
            if ($role -eq 'collaudatore') { $p['AcceptanceFile'] = Join-Path $HOME ".claude/collaudo/$($areaEntry.repo).json" }
            if ($attachment) { $p['Attachment'] = [string]$attachment }
            if ($idTask -gt 0) { $p['Task'] = $idTask }
            if ($resume) { $p['Resume'] = $resume }
            # Un ruolo in sola lettura non deve cambiare il worktree della card: se ne prende l'impronta prima di lanciarlo
            # e Close-Sessione la confronta a sessione finita. Nella copia principale no: quella la cambia anche Titolare.
            $fingerprint = if ($hasWorktree -and (Test-ReadOnlyRole -ConfigRole $Cfg.Roles.$role)) { Get-WorktreeFingerprint -Folder $folder } else { $null }
            $r = Start-RoleSession @p
            # la memoria dei ruoli e un di piu: se ha ripiegato (git, Azure DevOps) la sessione e partita lo stesso, e qui si dice perche
            foreach ($m in @(Get-Field $r 'MemoryNotices')) { Write-Log 'WARN' "card $($card.Id): memoria dei ruoli, $role parte senza il suo meglio: $m" }

            $rc = $Cfg.Roles.$role
            $start = (Get-Now).ToString('o')
            # il motivo resta con la sessione: una ripresa continua il lavoro di prima, con il suo motivo
            $reason = if ($Az.Reason -eq 'ripresa' -and $latest -and (Get-Field $latest 'reason')) { [string](Get-Field $latest 'reason') } else { [string]$Az.Reason }
            $sc['session'] = @{ id = $r.Id; pid = $r.Pid; startup = $r.Startup; role = $role; start = $start; isResumed = [bool]$r.IsResumed; folder = $folder; model = $rc.model; effort = $rc.effort; task = $(if ($idTask -gt 0) { $idTask } else { $null }); reason = $reason; fingerprint = $fingerprint }
            $sc['lastSession'][$role] = @{ id = $r.Id; role = $role; start = $start; end = $null; outcome = $null; text = $null; error = $false; task = $(if ($idTask -gt 0) { $idTask } else { $null }); reason = $reason }
            $sc['lastRole'] = $role
            $sc['onHoldFor'] = $null
            $sc['removedHoldByDispatcher'] = $null
            $K.Launched = $true
            if ($role -eq 'dev' -and $Az.Reason -eq 'rossa') {
                $sc['handledFailed'] = Get-Field $K.Pr 'BuildId'
                $sc['consecutiveFailures'] = [int]$sc['consecutiveFailures'] + 1
            }
            # un giro di revisione e un ritorno da reviewer a dev: si conta quando dev riparte con i rilievi
            if ($role -eq 'dev' -and $Az.Reason -eq 'rilievi') { $sc['reviewCycles'] = [int]$sc['reviewCycles'] + 1 }
            # un giro di collaudo e un collaudo respinto: si conta quando responsabile ne legge il resoconto
            if ($role -eq 'responsabile' -and $Az.Reason -eq 'collaudoRespinto') { $sc['acceptanceCycles'] = [int](Get-Field $sc 'acceptanceCycles') + 1 }
            # D52, gruppo 5: il responsabile guarda la CI rossa della card di chiusura una volta per build
            if ($role -eq 'responsabile' -and $Az.Reason -eq 'ciRossa') { $sc['handledCiFailure'] = [string]$Az.Build; $sc['consecutiveCiFailures'] = [int](Get-Field $sc 'consecutiveCiFailures') + 1 }
            Write-Log 'INFO' "card $($card.Id): lanciata la sessione $($r.Id) ($role$(if ($r.IsResumed) { ', ripresa' }))"
            # Il commento e un di piu: a sessione gia partita un suo errore non mette la card in on-hold, va solo nel log.
            try {
                $verb = if ($r.IsResumed) { 'ripresa' } else { 'avviata' }
                [void](Add-AdoComment -Id $card.Id -Text "[smistatore] Sessione $($r.Id) $verb`: ruolo $role, cartella $folder.")
            }
            catch { Write-Log 'ERRORE' "card $($card.Id): commento di avvio della sessione $($r.Id) non scritto: $($_.Exception.Message)" }
            # Il task su cui parte dev va in Active, cosi dalla board si vede quale e in lavorazione. Come il commento e un
            # di piu: un suo errore va nel log e non ferma la card.
            if ($role -eq 'dev' -and $idTask -gt 0) {
                $active = $Cfg.States.taskActive
                $tt = @($K.Task | Where-Object { [int](Get-Field $_ 'Id') -eq $idTask }) | Select-Object -First 1
                if ($tt -and "$(Get-Field $tt 'State')" -ine $active) {
                    try { [void](Set-AdoTaskState -Id $idTask -State $active) }
                    catch { Write-Log 'ERRORE' "card $($card.Id): il task $idTask non e passato in $active`: $($_.Exception.Message)" }
                }
            }
        }
        { $_ -in 'SpostaCard', 'RiportaIndietro' } {
            $name = Get-StateName $Cfg $Az.State
            $prima = Get-StateKey $Cfg.States $card.State
            $revision = Set-AdoCard -Id $card.Id -State $name
            Add-OurReview -Id $card.Id -Revision ([int]$revision) -Path $script:StatePath
            if ($Az.State -eq 'inReview') { $sc['consecutiveFailures'] = 0 }
            # in Ready to merge il collaudo e superato (o saltato): i respinti di prima non contano piu
            if ($Az.State -eq 'readyToMerge') { $sc['acceptanceCycles'] = 0 }
            # due card che vorrebbero entrare nello stesso giro in uno stato a posto singolo: la seconda deve vedere la prima
            $card.State = $name
            if ($Az.State -eq 'inDevelopment') { Add-ToTable $K.Context.InDevelopmentByRepo (Get-DevelopmentSlotKey $areaEntry $K.Context.Limits) $card.Id }
            if ($Az.State -in (Get-StatesInTest)) { Add-CardToTestContext $K.Context $areaEntry $card.Id }
            # D59: l'ambiente di collaudo e pronto (la card esce da Deploying to test per il collaudo): gli URL e dove stanno gli utenti di prova
            if ($prima -eq 'deployingToTest' -and $Az.State -in 'automatedTest', 'humanTest' -and $sc['acceptanceProject']) {
                try { [void](Add-AdoComment -Id $card.Id -Text "[smistatore] Ambiente di collaudo pronto:`n$(ConvertTo-AcceptanceUrlList $sc['acceptanceUrl'])`nUtenti di prova: le chiavi COLLAUDO_* del file ~/.claude/collaudo/$($areaEntry.repo).json (i valori non si scrivono qui).") }
                catch { Write-Log 'WARN' "card $($card.Id): commento con gli indirizzi dell'ambiente di collaudo non scritto: $($_.Exception.Message)" }
            }
            if ($Az.Type -eq 'RiportaIndietro') {
                # D52: il commit di testa della PR con cui la card di chiusura e tornata indietro: un secondo ritorno per la stessa testa e un on-hold
                if (Get-Field $Az 'Commit') { $sc['commitReturn'] = [string]$Az.Commit }
                [void](Add-AdoComment -Id $card.Id -Text "[smistatore] $($Az.Reason)")
            }
        }
        # D52: il ramo della funzionalita su origin (lo crea da origin/develop se non c'e; se un altro smistatore e arrivato prima, e il suo). La
        # Feature l'ha letta il giro, nella cache del contesto: li si scrive anche il ramo, cosi la card dopo della stessa Feature,
        # nello stesso giro, non lo ricrea. Il ramo resta anche in K, per il CreaWorktree che segue.
        'CreaRamoFunzionalita' {
            $featureGroupEntry = $K.Context.FeatureGroup["$($Az.FeatureId)"]
            if ($null -eq $featureGroupEntry -or -not $featureGroupEntry.ContainsKey('Feature')) { throw "La Feature $($Az.FeatureId) non e fra quelle lette dal giro: non posso creare il ramo della funzionalita" }
            $branch = Publish-FeatureGroupBranch -Main ([string]$areaEntry.folder) -Feature $featureGroupEntry.Feature -TagBug ([string]$Cfg.States.tagBug)
            $featureGroupEntry.Branch = $branch
            $K['FeatureGroupBranch'] = $branch
            Write-Log 'INFO' "card $($card.Id): ramo della funzionalita $branch (Feature $($Az.FeatureId))"
        }
        # D52: lo stato della Feature (la chiave di stati.json), anche nella cache del giro: la card dopo non lo riscrive.
        'AggiornaFeature' {
            # Lo stato della Feature e un riepilogo per chi guarda il backlog: se non si scrive la card non si ferma. Un errore va nel log, e
            # il giro dopo ritenta perche la Feature risulta ancora New.
            $name = Get-StateName $Cfg $Az.State
            try {
                [void](Set-AdoFeatureState -FeatureId ([int]$Az.FeatureId) -State $name)
                # la card di chiusura ricorda la Feature da chiudere quando lei sara Closed (Close-FeatureConcluse); solo a scrittura riuscita,
                # cosi il giro dopo la riprova
                if (Get-Field $Az 'ToClose') { $sc['featureToClose'] = [int]$Az.FeatureId }
                $featureGroupEntry = $K.Context.FeatureGroup["$($Az.FeatureId)"]
                if ($null -ne $featureGroupEntry -and $featureGroupEntry.ContainsKey('Feature')) { $featureGroupEntry.Feature.State = $name }
                Write-Log 'INFO' "card $($card.Id): la Feature $($Az.FeatureId) e ora $name"
            }
            catch { Write-Log 'ERRORE' "card $($card.Id): la Feature $($Az.FeatureId) non e passata in ${name}: $($_.Exception.Message)" }
        }
        # D52, gruppo 5: la correzione che il responsabile ha scritto sulla card di chiusura diventa una Bug figlia della Feature (nell'area della
        # Feature, assegnata all'utente dello smistatore). Tecnica: nasce in New con il tag agenti. Di prodotto: resta in Draft e un commento che
        # menziona Titolare, come un on-hold, dice che la scelta e sua. La chiave (l'id del commento) si ricorda solo a Bug creata: se non si crea
        # la card va in on-hold (l'errore generico di Invoke-Azione) e, tolto il tag, si riprova.
        'CreaCorrezione' {
            $featureGroupEntry = $K.Context.FeatureGroup["$($Az.FeatureId)"]
            if ($null -eq $featureGroupEntry -or -not $featureGroupEntry.ContainsKey('Feature')) { throw "La Feature $($Az.FeatureId) non e fra quelle lette dal giro: non posso creare la Bug della correzione" }
            $correction = [pscustomobject]@{ Id = [int]$Az.Key; Type = [string]$Az.Kind; Title = [string]$Az.Title; Description = [string]$Az.Description }
            # appena la Bug esiste (prima di tag e stato) la card di chiusura lo dice in un commento: l'idempotenza vale da ogni PC, e dopo
            # un errore a meta il nuovo tentativo non ne crea una seconda (stato locale: solo una scorciatoia)
            $mark = { param($b) Add-AdoComment -Id $card.Id -Text "[smistatore] $(ConvertTo-CreatedBugCommentText -Type 'correzione' -Key ([string]$Az.Key) -Bug ([int]$b.Id))" }
            $bug = New-FeatureGroupCorrectionCard -Config $Cfg -Feature $featureGroupEntry.Feature -Closing ([int]$card.Id) -Correction $correction -AssignedTo ([string](Get-Field $K.Io 'Email')) -AfterBirth $mark
            $sc['doneCorrections'] = @(@($sc['doneCorrections']) | Where-Object { $null -ne $_ }) + [string]$Az.Key
            Write-Log 'INFO' "card $($card.Id): correzione $($Az.Kind) '$($Az.Title)' (commento $($Az.Key)): creata la Bug $($bug.Id), figlia della Feature $($Az.FeatureId)"
            if ($Az.Kind -eq 'prodotto') {
                # un di piu: la Bug c'e e la chiave e salvata, un errore del commento va solo nel log
                try { [void](Add-AdoComment -Id $bug.Id -Text "[smistatore] Correzione di prodotto dalla card di chiusura #$($card.Id) (Feature $($Az.FeatureId)): richiede una scelta tua. La Bug resta in Draft: quando hai deciso, completa descrizione e criteri e portala in New." -Mention $K.Titolare) }
                catch { Write-Log 'ERRORE' "card $($card.Id): commento sulla Bug $($bug.Id) non scritto: $($_.Exception.Message)" }
            }
        }
        # D52, gruppo 5: la PR della funzionalita verso develop e in conflitto: la Bug allinea-develop la crea lo smistatore, senza responsabile. Il
        # commit di testa della PR si ricorda (allineaFatti): una sola Bug per testa, anche se la validazione tarda ad aggiornarsi.
        'CreaAllineaDevelop' {
            $featureGroupEntry = $K.Context.FeatureGroup["$($Az.FeatureId)"]
            if ($null -eq $featureGroupEntry -or -not $featureGroupEntry.ContainsKey('Feature')) { throw "La Feature $($Az.FeatureId) non e fra quelle lette dal giro: non posso creare la Bug allinea-develop" }
            $mark = { param($b) Add-AdoComment -Id $card.Id -Text "[smistatore] $(ConvertTo-CreatedBugCommentText -Type 'allinea' -Key ([string]$Az.Commit) -Bug ([int]$b.Id))" }
            $bug = New-CardAlignDevelop -Config $Cfg -Feature $featureGroupEntry.Feature -Branch ([string]$Az.Branch) -AssignedTo ([string](Get-Field $K.Io 'Email')) -AfterBirth $mark
            if ($Az.Commit) { $sc['doneAlignments'] = @(@($sc['doneAlignments']) | Where-Object { $null -ne $_ }) + [string]$Az.Commit }
            Write-Log 'INFO' "card $($card.Id): la PR $($Az.Branch) verso develop ha conflitti: creata la card allinea-develop, Bug $($bug.Id), figlia della Feature $($Az.FeatureId)"
        }
        'CreaWorktree' {
            if ($Az.Contains('Base')) {
                # D52: card della funzionalita. Con Base vuota il ramo l'ha appena creato CreaRamoFunzionalita. La destinazione della PR
                # si salva qui: da questo momento e il solo posto in cui la si sa.
                $base = if ($Az.Base) { [string]$Az.Base } else { [string]$K['FeatureGroupBranch'] }
                if (-not $base) { throw 'Il ramo della funzionalita non c e: non posso creare il worktree della card' }
                $wt = New-WorktreeCard -AreaEntry $areaEntry -Card $card -Base $base
                $sc['destination'] = $base
            }
            else { $wt = New-WorktreeCard -AreaEntry $areaEntry -Card $card }
            $sc['branch'] = $wt.Branch
            $sc['folder'] = $wt.Folder
        }
        # D52: la card di chiusura non ha un worktree: il suo ramo e quello della funzionalita, la destinazione develop, la cartella vuota.
        # Niente creazione ne rimozione di worktree, mai.
        'ImpostaRamoChiusura' {
            $branch = [string]$Az.Branch
            if (Get-Field $Az 'FromLinkedPr') {
                # Ready to release senza stato locale: il ramo della funzionalita e gia cancellato dal merge, la PR collegata alla card lo ricorda
                $pr = Get-LinkedAdoPr -CardId $card.Id
                if ($null -eq $pr -or $pr.State -ne 'completed') { throw "La card di chiusura $($card.Id) e in Ready to release ma non ha una PR collegata completata: non so quale ramo guardare" }
                $branch = [string]$pr.Branch
                $sc['prId'] = [int]$pr.Id
                if (Get-Field $pr 'CommitMerge') { $sc['commitMerge'] = [string]$pr.CommitMerge }
            }
            $sc['branch'] = $branch
            $sc['destination'] = 'develop'
            $sc['folder'] = $null
            Write-Log 'INFO' "card $($card.Id): card di chiusura, ramo $branch (il worktree in sola lettura lo crea il lancio di un ruolo)"
        }
        'AdottaCard' {
            # card presa in carico da un altro PC: il lavoro e sul ramo pubblicato (spec, sezione 19)
            $stateKey = Get-StateKey $Cfg.States $card.State
            # D52: una card della funzionalita porta la base (il ramo della funzionalita, vuota se non c'e su origin): il suo ramo
            # parte da li e la PR deve andarci, non su develop. In feature branch il worktree non c'e piu e non si ricrea.
            $conBase = $Az.Contains('Base')
            $wt = if ($stateKey -eq 'inFeatureBranch') { $null } else { New-WorktreeFromRemote -AreaEntry $areaEntry -Card $card }
            if ($null -eq $wt) {
                # nessun ramo pubblicato della card
                if ($stateKey -in 'readyToDeployTest', 'readyToRelease', 'inFeatureBranch') {
                    # dopo il merge Azure DevOps cancella il ramo: la card ricorda la sua PR
                    $pr = Get-LinkedAdoPr -CardId $card.Id
                    if ($null -eq $pr -or $pr.State -ne 'completed') { throw "Su origin non c'e nessun ramo della card $($card.Id) e nessuna PR collegata completata: non so cosa rilasciare" }
                    $sc['prId'] = [int]$pr.Id
                    # D61: in Ready to deploy (test) serve il commit di merge per riconoscere il deploy di develop che la contiene
                    if ($stateKey -eq 'readyToDeployTest' -and (Get-Field $pr 'CommitMerge')) { $sc['commitMerge'] = [string]$pr.CommitMerge }
                    # In feature branch la destinazione resta: il giro dopo la riconosce come card della funzionalita
                    if ($stateKey -eq 'inFeatureBranch' -and $conBase -and $Az.Base) { $sc['destination'] = [string]$Az.Base }
                    Write-Log 'INFO' "card $($card.Id): presa in carico gia $(if ($stateKey -eq 'inFeatureBranch') { 'unita nel ramo della funzionalita' } else { 'rilasciata' }) (PR $($pr.Id) completata), niente da fare"
                    return
                }
                if ($stateKey -ne 'inDevelopment') { throw "Su origin non c'e nessun ramo della card $($card.Id): in $($card.State) non c'e lavoro da riprendere. Riportare la card in Ready to develop" }
                # In development senza ramo pubblicato: non c'e lavoro da perdere, si riparte da develop (o dal ramo della funzionalita)
                if ($conBase -and -not $Az.Base) { throw "Il ramo della funzionalita non e su origin: non posso riprendere la card $($card.Id) da li" }
                $wt = if ($conBase) { New-WorktreeCard -AreaEntry $areaEntry -Card $card -Base ([string]$Az.Base) } else { New-WorktreeCard -AreaEntry $areaEntry -Card $card }
                $note = "nessun ramo pubblicato: worktree nuovo da origin/$(if ($conBase) { $Az.Base } else { 'develop' }), ramo ``$($wt.Branch)``."
            }
            else {
                # il ramo della card c'e su origin ma non quello della funzionalita: la PR andrebbe su develop, non si riprende cosi
                if ($conBase -and -not $Az.Base) { throw "Il ramo della funzionalita non e su origin: non posso riprendere la card $($card.Id), la sua PR andrebbe su develop" }
                $note = "worktree ricreato dal ramo ``$($wt.Branch)`` pubblicato su origin."
            }
            if ($conBase) { $sc['destination'] = [string]$Az.Base }
            $sc['branch'] = $wt.Branch
            $sc['folder'] = $wt.Folder
            Write-Log 'INFO' "card $($card.Id): presa in carico, $note"
            # il commento e un di piu: il worktree c'e e lo stato e salvato, un suo errore va solo nel log
            try { [void](Add-AdoComment -Id $card.Id -Text "[smistatore] Card presa in carico da $($K.Io.Name): $note") }
            catch { Write-Log 'ERRORE' "card $($card.Id): commento della presa in carico non scritto: $($_.Exception.Message)" }
        }
        'RimuoviWorktree' {
            $destination = Get-CardDestination $sc
            $r = Remove-WorktreeCard -AreaEntry $areaEntry -Id ([int]$card.Id) -Branch ([string]$sc['branch']) -Folder ([string]$sc['folder']) -Destination $destination
            $sc['folder'] = $null
            # D52: la card di chiusura tiene il ramo salvato (serve a leggere la PR dopo il merge): il suo worktree e solo in sola lettura
            if (-not (Get-Field $Az 'Closing')) { $sc['branch'] = $null }
            Write-Log 'INFO' "card $($card.Id): worktree rimosso$(if (-not $r.DeletedBranch) { ", il ramo locale resta (non e in origin/$destination)" })"
        }
        'AccodaDeployTest' {
            if (-not $sc['branch']) { throw 'La card non ha un ramo salvato: non posso accodare il deploy in Test' }
            if (-not (Get-Field $areaEntry 'pipelineDeploy')) { throw "La voce della mappa per $($areaEntry.area) non ha 'pipelineDeploy': non posso accodare il deploy in Test" }
            # i parametri scelti dal responsabile e verificati da Decisioni sullo YAML del ramo (D43) a true, gli altri deploy* a false
            $parameters = @(@($Az.Parameters) | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | ForEach-Object { [string]$_ })
            if ($parameters.Count -eq 0) { throw 'Nessun parametro di deploy scelto dal responsabile: non posso accodare il deploy in Test' }
            $disabled = @(@(Get-Field $Az 'Disabled') | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | ForEach-Object { [string]$_ })
            $run = Start-AdoDeployTest -Project $areaEntry.adoProject -PipelineId ([int]$areaEntry.pipelineDeploy) -Branch ([string]$sc['branch']) -Parameters $parameters -Disabled $disabled
            $sc['runId'] = [int]$run
            $sc['runAfterRevision'] = [int]$Az.Revision
            # chi guarda la card trova il run da seguire (e un'eventuale approvazione che lo aspetta) e con quali parametri e partito
            [void](Add-AdoComment -Id $card.Id -Text "[smistatore] Deploy in Test accodato con $($parameters -join ', '): [run $run]($(Get-AdoUrlBuild -Project $areaEntry.adoProject -Id ([int]$run)))")
        }
        # D59: l'ambiente Docker della card al posto del deploy in Test. Lo slot e il primo libero fra quelli delle altre card (una card che ha gia il suo
        # lo tiene: l'ambiente si ricrea sulle stesse porte). Il compose parte dal worktree della card; per la card di chiusura dal worktree in sola
        # lettura aggiornato al ramo della funzionalita (come per il collaudatore). Il processo che lo crea e staccato: l'esito si legge ai giri dopo.
        'CreaAmbienteCollaudo' {
            if ($Az.Closing) {
                if (-not $sc['branch']) { throw 'La card di chiusura non ha un ramo salvato: non posso preparare il worktree dell ambiente di collaudo' }
                $sc['folder'] = [string](Update-ClosingWorktree -AreaEntry $areaEntry -Card $card -Branch ([string]$sc['branch'])).Folder
            }
            $folder = [string]$sc['folder']
            if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { throw "La card non ha un worktree utilizzabile (cartella salvata: '$folder'): non posso creare l'ambiente di collaudo" }
            $slot = if ($sc['acceptanceSlot']) { [int]$sc['acceptanceSlot'] } else {
                $used = @($K.State.Keys | Where-Object { $_ -ne "$($card.Id)" } | ForEach-Object { Get-Field $K.State[$_] 'acceptanceSlot' } | Where-Object { $null -ne $_ })
                Get-FreeAcceptanceSlot -Used $used -Maximum ([int]$Cfg.Limits.acceptanceEnvironments)
            }
            if (-not $slot) { throw 'Nessuno slot libero per l ambiente di collaudo' }
            $credentials = Join-Path $HOME ".claude/collaudo/$($areaEntry.repo).json"
            $request = New-AcceptanceRequest -Config $Cfg.Acceptance -AreaEntry $areaEntry -Card ([int]$card.Id) -Slot $slot -Folder $folder -AcceptanceFile $credentials -DataFolder $DataFolder
            $started = Start-AcceptanceEnvironment -Request $request
            $sc['acceptanceSlot'] = [int]$slot
            $sc['acceptanceProject'] = [string]$started.Project
            $sc['acceptancePid'] = [int]$started.Pid
            $sc['acceptanceStartup'] = [string]$started.Startup
            $sc['acceptanceUrl'] = $started.Url
            $sc['runAfterRevision'] = [int]$Az.Revision
            Write-Log 'INFO' "card $($card.Id): ambiente di collaudo $($started.Project) in creazione (slot $slot), log $($started.Log)"
            [void](Add-AdoComment -Id $card.Id -Text '[smistatore] Ambiente di collaudo in creazione...')
        }
        'ButtaAmbienteCollaudo' {
            $project = if ($sc['acceptanceProject']) { [string]$sc['acceptanceProject'] } else { "card-$($card.Id)" }
            if (Remove-CardEnvironment $Cfg ([int]$card.Id) $sc) {
                Write-Log 'INFO' "card $($card.Id): ambiente di collaudo $project buttato"
                try { [void](Add-AdoComment -Id $card.Id -Text "[smistatore] Ambiente di collaudo buttato ($project).") }
                catch { Write-Log 'WARN' "card $($card.Id): commento dell'ambiente buttato non scritto: $($_.Exception.Message)" }
            }
            # un docker che non risponde non ferma la card: i campi restano e al giro dopo si riprova
            else { Write-Log 'WARN' "card $($card.Id): ambiente di collaudo $project non buttato (docker non risponde o ha dato un errore, vedi il log del progetto): riprovo al giro dopo" }
        }
        'CompletaPr' {
            # la PR su cui ha deciso Decisioni (attiva sul ramo); il prId salvato puo essere di una PR abbandonata
            $idPr = Get-Field $K.Pr 'Id'
            if (-not $idPr) { $idPr = $sc['prId'] }
            if (-not $idPr) { throw 'Non so quale PR completare: la card non ha un prId salvato e nessuna PR attiva sul ramo' }
            # D52: sul commit di testa che Decisioni ha verificato (e, per la card di chiusura, confrontato con il deploy): se e cambiato dopo,
            # Azure DevOps rifiuta il completamento invece di unire un commit mai provato
            if (Get-Field $Az 'Commit') { Complete-AdoPr -Project $areaEntry.adoProject -Repo $areaEntry.repo -Id ([int]$idPr) -Commit ([string]$Az.Commit) }
            else { Complete-AdoPr -Project $areaEntry.adoProject -Repo $areaEntry.repo -Id ([int]$idPr) }
            # Il completamento e asincrono: la card si sposta al giro in cui la PR risulta completata. Si ricorda la richiesta
            # per questo ingresso nello stato: se al giro dopo la PR e ancora aperta, la card si ferma con il motivo.
            $sc['completePr'] = "$idPr@$($Az.Revision)"
            Write-Log 'INFO' "card $($card.Id): chiesto il completamento della PR $idPr"
        }
        'ApriPr' {
            if (-not $sc['branch']) { throw 'La card non ha un ramo salvato: non posso aprire la PR' }
            # Sotto il link, il testo che dev ha salvato sulla card con descrizione-pr prima che la PR esistesse (se ci sta nel tetto)
            $prDescription = "[Card $($card.Id)]($(Get-AdoUrlCard -Id $card.Id)): $($card.Title)"
            $saved = Get-SavedPrDescription @(Get-AdoComments -Id $card.Id)
            if ($saved) {
                $unit = "$prDescription`n`n$saved"
                if ($unit.Length -le (Get-AdoPrTextLimit)) { $prDescription = $unit }
                else { Write-Log 'WARN' "card $($card.Id): la descrizione salvata sulla card non sta nel tetto della PR, la PR si apre senza" }
            }
            $id = New-AdoPr -Project $areaEntry.adoProject -Repo $areaEntry.repo -Branch ([string]$sc['branch']) -Title (Get-PrTitle ([string]$sc['branch']) $card.Title) `
                -Description $prDescription -CardId $card.Id -Destination (Get-CardDestination $sc)
            $sc['prId'] = [int]$id
        }
        'MettiInAttesa' {
            # La passata del responsabile in corso (attesaInEsame) e l'elenco delle passate fatte non si toccano: una passata
            # finita senza ESITO va in on-hold ma resta aperta, e la ripresa del responsabile la chiude (D42).
            Set-OnHold $Cfg $card $sc $K.Titolare ([string]$Az.Reason) $Az.Target
        }
        # D42: l'attesa che il responsabile sta guardando. Resta fino alla chiusura della passata: servono il motivo e il per
        # di prima, il ruolo che aveva lavorato per ultimo (la sessione del responsabile gli passa davanti) e la chiave del
        # tipo, che entra nell'elenco delle passate fatte.
        'AvviaPassataAttesa' {
            $sc['holdUnderConsideration'] = @{ reason = [string]$Az.Reason; target = $Az.Target; role = $Az.Role; key = [string]$Az.Key }
            $sc['donePasses'] = @(@(Get-Field $sc 'donePasses') | Where-Object { $null -ne $_ }) + [string]$Az.Key
        }
        'ChiudiPassataAttesa' {
            $sc['holdUnderConsideration'] = $null
            $sc['lastRole'] = if ($Az.Role) { [string]$Az.Role } else { $null }
        }
        # una persona ha tolto l'on-hold: ogni tipo di attesa ha di nuovo la sua passata, e la sessione chiusa per silenzio o
        # morta ha di nuovo la sua ripresa automatica (D51)
        'AzzeraPassateAttesa' { $sc['donePasses'] = @(); $sc['automaticResumes'] = 0 }
        # D51: l'on-hold che si toglie da solo perche la causa non c'e piu. Il giro dopo trova il tag tolto e riparte dalla
        # strada di sempre, con attesaToltaDaSmistatore che dice che non e stata una persona (le passate fatte restano).
        'TogliAttesa' {
            $tagOnHold = [string]$Cfg.States.tagOnHold
            [void](Set-AdoCard -Id $card.Id -RemoveTag @($tagOnHold))
            [void](Add-AdoComment -Id $card.Id -Text "[smistatore] tolgo l'on-hold: $($Az.Cause)")
            $sc['onHoldFor'] = $Az.Target
            $sc['removedHoldByDispatcher'] = $true
            $sc['holdCause'] = $null
            $card.Tag = @(@($card.Tag) | Where-Object { $_ -ne $tagOnHold })
            Write-Log 'INFO' "card $($card.Id): tolgo l'on-hold: $($Az.Cause) (ora onHoldFor $($Az.Target))"
        }
        'Avvisa' {
            $who = if ($Az.Who -eq 'richiedente' -and $card.CreatedBy -and $card.CreatedBy.Id) { $card.CreatedBy.Id } else { $K.Titolare }
            [void](Add-AdoComment -Id $card.Id -Text "[smistatore] $($Az.Text)" -Mention $who)
            $sc['notices'] = @($sc['notices']) + [string]$Az.Key
        }
        'RilanciaScadute' {
            # D47: validazioni scadute perche develop e cambiato. Meccanica pura: nessun limite e nessun conto dei rilanci
            # di D38 (quello e per le rosse); al giro dopo la validazione risulta in corso e si aspetta.
            if (-not $sc['branch']) { throw 'La card non ha un ramo salvato: non posso rilanciare le validazioni scadute della PR' }
            $n = Start-AdoReevaluation -Project $areaEntry.adoProject -Repo $areaEntry.repo -Branch ([string]$sc['branch']) -Expired -Destination (Get-CardDestination $sc)
            Write-Log 'INFO' "card $($card.Id): rilanciate $n validazioni scadute della PR"
        }
        'RilanciaValidazione' {
            # D38: dev giudica instabile la validazione rossa. Lo smistatore ha il PAT pieno e la rilancia; dev no.
            if (-not $sc['branch']) { throw 'La card non ha un ramo salvato: non posso rilanciare la validazione della PR' }
            $n = Start-AdoReevaluation -Project $areaEntry.adoProject -Repo $areaEntry.repo -Branch ([string]$sc['branch']) -Destination (Get-CardDestination $sc)
            # Anche con zero (qualcuno l'ha gia rilanciata a mano) si segna il rilancio: da qui si segue la PR.
            $sc['retries'] = [int](Get-Field $sc 'retries') + 1
            $sc['retryOf'] = [string]$Az.Session
            $pr = Get-Field $K.Pr 'Id'
            $link = if ($pr) { " della [PR $pr]($(Get-AdoUrlPr -Project $areaEntry.adoProject -Repo $areaEntry.repo -Id ([int]$pr)))" } else { '' }
            $text = if ($n -gt 0) { "[smistatore] dev giudica instabile il test che ha fatto fallire la validazione$link`: validazione rilanciata ($n). Se torna rossa riparte dev." }
                else { "[smistatore] dev chiede di rilanciare la validazione$link, ma non c'era niente di rosso da rilanciare: si segue la PR." }
            try { [void](Add-AdoComment -Id $card.Id -Text $text) }
            catch { Write-Log 'WARN' "card $($card.Id): commento del rilancio non scritto: $($_.Exception.Message)" }
            Write-Log 'INFO' "card $($card.Id): validazione rilanciata ($n valutazioni)"
        }
        # Il mentore non e la sessione della card: non tocca sessione, ultimoRuolo, ultimaSessione, inAttesaPer e non conta come
        # lancio (K.Lanciata). E un di piu: se non parte la card non va in on-hold, e la chiave non si segna cosi il giro dopo
        # riprova. Parte in una cartella sua e vuota (<dati>/mentori/<guid>), non nel worktree della card (per l'innesco bug il
        # giro dopo lo toglie, e su Windows la cartella di lavoro di un processo vivo non si cancella: la card andrebbe in
        # on-hold) ne nella copia principale del repo (e di chi ci lavora): il repo lo legge da la, con git -C in sola lettura.
        'LanciaMentore' {
            $folder = Join-Path (Join-Path $DataFolder 'mentori') ([guid]::NewGuid().ToString('N'))
            try {
                New-Item -ItemType Directory -Path $folder -Force | Out-Null
                $lines = @("Card $($card.Id) nel repo $($areaEntry.repo).", "Ruoli da istruire: $(@($Az.Roles) -join ', ').", "Chi ha corretto: $($Az.Corrector).",
                    "Innesco: $($Az.Trigger).", "memoria.ps1: $(Join-Path $Root 'src/memoria.ps1')",
                    "Copia principale del repo (da leggere solo con git -C): $($areaEntry.folder)")
                $p = @{ Card = [int]$card.Id; Role = 'mentore'; Message = ($lines -join "`n"); Folder = $folder; Config = $Cfg; Root = $Root; DataFolder = $DataFolder }
                if ($Az.Text) { $p['Attachment'] = [string]$Az.Text }
                $r = Start-RoleSession @p
            }
            catch {
                Remove-MentorFolder $folder
                Write-Log 'ERRORE' "card $($card.Id): il mentore ($($Az.Trigger), chiave $($Az.Key)) non e partito, riprovo al giro dopo: $($_.Exception.Message)"; return
            }
            $rc = $Cfg.Roles.mentore
            $sc['mentors'] = @(@($sc['mentors']) | Where-Object { $null -ne $_ }) + @(, @{ id = $r.Id; pid = $r.Pid; startup = $r.Startup; role = 'mentore'; start = (Get-Now).ToString('o'); isResumed = $false; folder = $folder; model = $rc.model; effort = $rc.effort; reason = [string]$Az.Trigger })
            $sc['doneMentors'] = @(@($sc['doneMentors']) | Where-Object { $null -ne $_ }) + [string]$Az.Key
            foreach ($instructedRole in @($Az.Roles)) {
                Write-Learning ([int]$card.Id) ([string]$areaEntry.repo) 'correzione' ([string]$instructedRole) "$($Az.Trigger): corretto da $($Az.Corrector)"
            }
            Write-Log 'INFO' "card $($card.Id): lanciato il mentore $($r.Id) ($($Az.Trigger), per $(@($Az.Roles) -join ', '))"
        }
        # i campi sono quelli che Get-Decisione ha gia azzerato per decidere (Get-CampiContatori): un elenco solo
        'AzzeraContatori' { $fields = Get-CounterFields; foreach ($k in $fields.Keys) { $sc[$k] = $fields[$k] }; $sc['removedHoldByDispatcher'] = $null }
        # D52, gruppo 5: la CI della card di chiusura e tornata verde
        'AzzeraCiRosse' { $sc['consecutiveCiFailures'] = 0 }
        # il run di deploy fallito si dimentica: l'azione dopo (AccodaDeployTest) ne salva uno nuovo
        'AzzeraDeploy' { $sc['runId'] = $null; $sc['runAfterRevision'] = $null }
        default { throw "Azione sconosciuta: $($Az.Type)" }
    }
}

# D59: butta l'ambiente di una card: ferma il processo che lo sta creando (pid e avvio dello stato), poi down -v e i volumi. Solo a riuscita
# azzera i campi dello stato (lo slot resta suo finche docker non conferma). Vero se e stato buttato.
function Remove-CardEnvironment($Cfg, [int]$Id, $Sc) {
    $project = if ($Sc['acceptanceProject']) { [string]$Sc['acceptanceProject'] } else { "card-$Id" }
    if (-not (Remove-AcceptanceEnvironment -Config $Cfg.Acceptance -Project $project -DataFolder $DataFolder -ProcessId ([int]$Sc['acceptancePid']) -Startup $Sc['acceptanceStartup'])) { return $false }
    Clear-AcceptanceEnvironmentState $Sc
    $true
}

# D59: i campi dello stato che dicono che la card ha un ambiente di collaudo; runDopoRev si dimentica con loro (valeva per quell'ambiente)
function Clear-AcceptanceEnvironmentState($Sc) {
    foreach ($k in 'acceptanceSlot', 'acceptanceProject', 'acceptancePid', 'acceptanceStartup', 'acceptanceUrl', 'runAfterRevision') { $Sc[$k] = $null }
}

# D59: a fine giro si buttano i progetti di collaudo (card-<id>) la cui card non e in uno stato di Test, o non c'e piu fra le attive. I progetti sono
# quelli che docker conosce (contenitori e volumi) e quelli che lo stato locale ricorda con uno slot (una build fallita e la card chiusa: niente
# contenitori, ma lo slot resta occupato finche non si libera qui). Gli ambienti sono sulla macchina di chi esegue, ma lo stato della card e quello di
# Azure DevOps. Senza voci collaudo nella mappa e senza ambienti nello stato non si chiede niente a docker. Un docker che non risponde e un avviso
# nel log: il giro non fallisce.
function Remove-OrphanEnvironments($Cfg, $ActiveSessions, $State) {
    $withState = @($State.Keys | Where-Object { $null -ne $State[$_] -and ($State[$_]['acceptanceSlot'] -or $State[$_]['acceptanceProject']) })
    $withEntries = @($Cfg.Map.areas | Where-Object { Test-AcceptanceEnvironment $_ }).Count -gt 0
    if (-not $withEntries -and $withState.Count -eq 0) { return }
    $projects = [System.Collections.Generic.SortedSet[string]]::new()
    if ($withEntries) {
        try { foreach ($p in @(Get-AcceptanceProjects -Config $Cfg.Acceptance -DataFolder $DataFolder)) { [void]$projects.Add([string]$p) } }
        catch { Write-Log 'WARN' "ambienti di collaudo orfani: non so quali ce ne sono in docker, non risponde ($($_.Exception.Message))" }
    }
    foreach ($k in $withState) { [void]$projects.Add("card-$k") }
    $header = @($ActiveSessions | Where-Object { (Get-StateKey $Cfg.States $_.State) -in (Get-StatesInTest) } | ForEach-Object { [int]$_.Id })
    foreach ($project in $projects) {
        $id = [int]($project -replace '^card-', '')
        if ($id -in $header) { continue }
        Write-Log 'INFO' "ambiente di collaudo orfano $project (la card $id non e in Test): lo butto"
        $thrown = if ($State.Contains("$id")) { Remove-CardEnvironment $Cfg $id $State["$id"] }
            else { Remove-AcceptanceEnvironment -Config $Cfg.Acceptance -Project $project -DataFolder $DataFolder }
        if (-not $thrown) { Write-Log 'WARN' "ambiente di collaudo orfano $project non buttato: riprovo al giro dopo" }
    }
}

# Il worktree di una card ceduta a un collega (o tornata dopo una cessione): si toglie solo se pulito e pubblicato, e con
# lui il ramo locale se un ramo remoto lo contiene. Lancia un errore se non si puo.
function Remove-HandedOverWorktree($Cfg, $CardAdo, $StateEntry) {
    if (-not $StateEntry['folder']) { return }
    $v = Find-MapEntry -Map $Cfg.Map -Area $CardAdo.Area
    if (-not $v) { throw "l'area '$($CardAdo.Area)' non e nella mappa" }
    [void](Remove-WorktreeCard -AreaEntry $v -Id ([int]$CardAdo.Id) -Branch ([string]$StateEntry['branch']) -Folder ([string]$StateEntry['folder']) -DeletePublishedBranch -Destination (Get-CardDestination $StateEntry))
}

# D52: le card Closed non sono fra le attive, quindi il giro non le vede: la Feature di una card di chiusura unita in develop (Resolved) la
# ricorda featureDaChiudere nello stato della card, e qui, a ogni giro, si legge (una GET ciascuna) solo la card di chiusura di quelle
# Feature che non e piu fra le attive. Closed: anche la Feature passa Closed e esce dall'elenco. Removed: non c'e piu niente da chiudere.
# Un errore non ferma il giro: si riprova al prossimo.
function Close-ConcludedFeatures($Cfg, $State, $PerId) {
    $changed = $false
    foreach ($key in @($State.Keys)) {
        if ($Card -and $key -ne "$Card") { continue }
        $areaEntry = $State[$key]
        $featureId = if ($null -ne $areaEntry) { Get-Field $areaEntry 'featureToClose' } else { $null }
        if (-not $featureId -or $PerId.ContainsKey($key)) { continue }
        try {
            $c = Get-AdoCard -Id ([int]$key)
            $k = if ($c) { Get-StateKey $Cfg.States ([string]$c.State) } else { $null }
            if ($k -notin 'closed', 'removed') {
                # ne attiva ne Closed (per esempio rimessa in Draft): la Feature resta Resolved e lo si dice una volta, non a ogni giro
                if ($c -and (Get-Field $areaEntry 'featureToCloseNotified') -ne [string]$c.State) {
                    if (-not $WhatIf) { $areaEntry['featureToCloseNotified'] = [string]$c.State; $changed = $true }
                    Write-Log 'WARN' "card ${key}: e $($c.State), non Closed ne attiva: la Feature $featureId resta com'e finche la card non e Closed"
                }
                continue
            }
            if ($WhatIf) { Write-Test "card ${key}: e $($c.State): $(if ($k -eq 'closed') { "chiuderei la Feature $featureId" } else { "smetterei di aspettare la chiusura della Feature $featureId" })"; continue }
            if ($k -eq 'closed') {
                # una Feature gia Removed (o gia Closed) non si riscrive
                $f = Get-AdoFeature -Id ([int]$featureId)
                if ($f.State -ieq [string]$Cfg.States.featureRemoved -or $f.State -ieq [string]$Cfg.States.featureClosed) {
                    Write-Log 'INFO' "card ${key}: Closed, la Feature $featureId e gia $($f.State): non la tocco"
                }
                else {
                    [void](Set-AdoFeatureState -FeatureId ([int]$featureId) -State ([string]$Cfg.States.featureClosed))
                    Write-Log 'INFO' "card ${key}: Closed, la Feature $featureId e ora $($Cfg.States.featureClosed)"
                }
            }
            else { Write-Log 'INFO' "card ${key}: Removed, la Feature $featureId non si chiude piu da qui" }
            $areaEntry['featureToClose'] = $null
            $areaEntry['featureToCloseNotified'] = $null
            $changed = $true
        }
        catch { Write-Log 'WARN' "card ${key}: la Feature $featureId non si e potuta chiudere, riprovo al giro dopo: $($_.Exception.Message)" }
    }
    if ($changed) { Save-State -State $State -Path $script:StatePath }
}

function Format-Action($Az) {
    $fields = foreach ($k in $Az.Keys) { if ($k -ne 'Tipo' -and $null -ne $Az[$k] -and "$($Az[$k])" -ne '') { "$k=$($Az[$k])" } }
    "$($Az.Type) $(@($fields) -join ' ')".Trim()
}

# ---- il giro -----------------------------------------------------------------------------------------------------

function Invoke-CompleteCycle {
    $cfg = Get-Config -Root $Root -DataFolder $DataFolder
    if (-not $WhatIf) {
        $cycleName = Get-CycleName -DataFolder $DataFolder
        if (-not (Enter-Cycle -Name $cycleName)) { Write-Log 'INFO' 'Un altro giro e gia in corso: esco.'; return }
    }
    try {
        # L'utente dello smistatore: le card che fa avanzare sono solo le sue (spec, sezione 19). Il nome $titolare resta per
        # storia: e chi ha installato lo smistatore.
        $io = Get-AdoCurrentUser
        $titolare = [string]$io.Id
        Test-PatDeadline
        $state = Get-State -Path $script:StatePath
        $activeSessions = @(Get-ActiveAdoCards)
        $perId = @{}
        foreach ($c in $activeSessions) { $perId["$($c.Id)"] = $c }
        $diMe = { param($c) Test-CardIsMine $c $titolare }

        # Passo 2: le sessioni che risultano nello stato
        foreach ($key in @($state.Keys)) {
            if ($Card -and $key -ne "$Card") { continue }
            $stateEntry = $state[$key]
            if ($null -eq $stateEntry) { continue }
            $hasSession = $null -ne $stateEntry['session']
            $hasMentors = @(@($stateEntry['mentors']) | Where-Object { $null -ne $_ }).Count -gt 0
            if (-not $hasSession -and -not $hasMentors) { continue }
            try {
                # Una card che non si legge (cancellata) o che non e piu nella mappa non impedisce di chiudere la sua sessione.
                $areaEntry = $null
                $cardAdo = if ($perId.ContainsKey($key)) { $perId[$key] }
                else {
                    try { Get-AdoCard -Id ([int]$key) }
                    catch { Write-Log 'WARN' "card ${key}: non si legge ($($_.Exception.Message)): la sessione si chiude senza toccare la card"; $null }
                }
                $sc = Get-CardState -State $state -Id ([int]$key)
                if ($cardAdo -and -not (& $diMe $cardAdo)) {
                    # La card ora e di un altro: niente on-hold, commenti o consumi su una card altrui. Una sessione ancora
                    # viva si ferma, perche il nuovo assegnatario lavora sullo stesso ramo (spec, sezione 19).
                    $s = $sc['session']
                    if ($hasSession -and -not $WhatIf -and (Test-AliveSession -ProcessId ([int]$s['pid']) -Startup (Get-Field $s 'startup'))) {
                        Write-Log 'WARN' "card ${key}: non e piu assegnata a $($io.Name): fermo la sessione $($s['id'])"
                        Stop-Session -ProcessId ([int]$s['pid']) -Startup (Get-Field $s 'startup')
                    }
                    $cardAdo = $null
                }
                if ($cardAdo) {
                    $areaEntry = Find-MapEntry -Map $cfg.Map -Area $cardAdo.Area
                    if (-not $areaEntry) { Write-Log 'WARN' "card ${key}: l'area '$($cardAdo.Area)' non e nella mappa: la sessione si chiude senza toccare la card" }
                }
                if ($hasSession) { Close-Session $cfg ([int]$key) $cardAdo $areaEntry $sc $titolare }
                if ($hasMentors) { Close-Mentors $cfg ([int]$key) $cardAdo $areaEntry $sc }
            }
            catch { Write-Log 'ERRORE' "card ${key}: chiusura della sessione non riuscita: $($_.Exception.Message)" }
            if (-not $WhatIf) { Save-State -State $state -Path $script:StatePath }
        }

        # Passo 2b: le card che erano mie e ora sono assegnate a un altro. Il worktree si toglie solo se pulito e
        # pubblicato, poi si dimentica la card: se torna mia, si riprende dal ramo remoto. Sulla card non si scrive
        # niente, non e piu mia. Una card senza assegnatario e ferma, non ceduta: il suo stato resta.
        foreach ($key in @($state.Keys)) {
            if ($Card -and $key -ne "$Card") { continue }
            $stateEntry = $state[$key]
            if ($null -eq $stateEntry -or -not $perId.ContainsKey($key)) { continue }
            $other = $perId[$key]
            if ($null -eq (Get-Field $other 'AssignedTo') -or (& $diMe $other)) { continue }
            if ($null -ne $stateEntry['session']) { continue }   # una sessione ancora aperta si chiude prima, al passo 2
            if ($stateEntry['handedOver']) { continue }              # pulizia gia tentata e fallita: si riprova se la card torna
            $who = $other.AssignedTo.Name
            if ($WhatIf) { Write-Test "card ${key}: ora e assegnata a ${who}: toglierei il worktree e lo stato locale"; continue }
            try {
                # D59: l'ambiente di collaudo e sulla mia macchina e la card non e piu mia: si butta prima del worktree. Se non si butta il worktree resta e la
                # voce si segna ceduta (lo slot resta suo: le sue porte sono ancora occupate)
                if (($stateEntry['acceptanceSlot'] -or $stateEntry['acceptanceProject']) -and -not (Remove-CardEnvironment $cfg ([int]$key) $stateEntry)) {
                    throw "l'ambiente di collaudo non si butta (docker non risponde o ha dato un errore)"
                }
                Remove-HandedOverWorktree $cfg $other $stateEntry
                # un mentore ancora aperto non si ferma (e in sola lettura), ma togliendo la voce i suoi consumi non
                # arriveranno piu sulla card: il log e l'unica traccia che ne resta
                foreach ($mentor in @($stateEntry['mentors'] | Where-Object { $null -ne $_ })) {
                    Write-Log 'WARN' "card ${key}: ora e assegnata a ${who}: il mentore $($mentor['id']) e ancora aperto e lo lascio andare, i suoi consumi non arriveranno sulla card"
                }
                $state.Remove($key)
                Write-Log 'INFO' "card ${key}: ora e assegnata a ${who}: tolti worktree e stato locale"
            }
            catch {
                # una volta sola: la voce resta, segnata, e al ritorno della card si decide li
                $stateEntry['handedOver'] = $true
                Write-Log 'WARN' "card ${key}: ora e assegnata a ${who}, ma il worktree resta: $($_.Exception.Message)"
            }
            Save-State -State $state -Path $script:StatePath
        }

        # Passo 2c (D52): le Feature la cui card di chiusura e Closed si chiudono.
        Close-ConcludedFeatures $cfg $state $perId

        # Le tabelle dei limiti per repo e per componente, su tutte le card attive (anche degli altri: le risorse sono comuni).
        # D60: le Feature aperte, per la pausa e per l'ordine. Se non si leggono il giro si ferma come per le card: senza, una
        # Feature in pausa ripartirebbe.
        $feature = @(Get-OpenAdoFeatures)
        $ctx = New-CycleContext $cfg $activeSessions $titolare $script:QuotaPath $script:ThresholdPath $feature

        # D60: il sistema in pausa (impostazioni.json, dal pulsante della vista): le sessioni finite si sono chiuse al passo 2, ma non parte
        # niente e nessuna card si sposta. Lo dice il log a ogni giro.
        if ((Get-Settings -DataFolder $DataFolder).Pause) {
            Write-Log 'INFO' 'sistema in pausa (vista o impostazioni.json): nessuna card avanza'
            return
        }
        # Passo 3: le card
        # @() fuori dall'if: l'assegnazione di un if srotola l'array, e con zero card $daFare sarebbe $null.
        # D60: nell'ordine delle Feature nel backlog, cosi un posto libero va alla card della Feature piu in alto
        $toDo = @(if ($Card) { $activeSessions | Where-Object { $_.Id -eq $Card } } else { Get-CardOrder $activeSessions $ctx.Feature })
        if ($Card -and $toDo.Count -eq 0) {
            $one = Get-AdoCard -Id $Card
            if ($one) { $toDo = @($one) }
        }
        foreach ($cardAdo in $toDo) {
            # solo le mie: una card di un altro la fa avanzare il suo smistatore, una senza assegnatario nessuno
            if (-not (& $diMe $cardAdo)) {
                if ($Card) { Write-Log 'INFO' "card $($cardAdo.Id): non e assegnata a $($io.Name), non la tocco" }
                elseif ($null -eq (Get-Field $cardAdo 'AssignedTo') -and $state.Contains("$($cardAdo.Id)")) {
                    Write-Log 'WARN' "card $($cardAdo.Id): non ha un assegnatario, quindi e ferma: va assegnata dalla board"
                }
                continue
            }
            # tornata mia dopo una cessione la cui pulizia era fallita: il worktree vecchio non vale piu
            $old = if ($state.Contains("$($cardAdo.Id)")) { $state["$($cardAdo.Id)"] } else { $null }
            if ($old -and $old['handedOver']) {
                if ($WhatIf) { Write-Test "card $($cardAdo.Id): tornata assegnata a me dopo una cessione: toglierei il worktree vecchio"; continue }
                try {
                    Remove-HandedOverWorktree $cfg $cardAdo $old
                    $state.Remove("$($cardAdo.Id)")
                    Write-Log 'INFO' "card $($cardAdo.Id): tornata assegnata a me: tolto il worktree vecchio, al prossimo giro la riprendo dal ramo remoto"
                }
                catch {
                    try { Set-OnHold $cfg $cardAdo $old $titolare "La card e tornata assegnata a me, ma il worktree lasciato quando era passata a un altro non si puo togliere: $($_.Exception.Message)" $null }
                    catch { Write-Log 'ERRORE' (Format-LogLine 'OnHoldFallito' @($cardAdo.Id, $_.Exception.Message)) }
                }
                Save-State -State $state -Path $script:StatePath
                continue
            }
            $areaEntry = Find-MapEntry -Map $cfg.Map -Area $cardAdo.Area
            if (-not $areaEntry) {
                Write-Log 'INFO' "card $($cardAdo.Id): l'area '$($cardAdo.Area)' non e in config/mappa.json, non la tocco"
                continue
            }
            try {
                $sc = Get-CardState -State $state -Id $cardAdo.Id
                Update-ContextSessions $ctx $state
                $snap = Get-CardSnapshot $cfg $cardAdo $areaEntry $sc $state $script:StatePath $ctx
                # la PR trovata si ricorda anche se non l'ha aperta questo smistatore (card presa in carico): serve a
                # riconoscere una card rilasciata, e alle card che la seguono
                if ($snap.Pr -and (Get-Field $snap.Pr 'Id') -and -not $WhatIf) { $sc['prId'] = [int]$snap.Pr.Id }
                $decision = Get-Decision -Snapshot $snap -Context $ctx
                $actions = @($decision.Actions)
                # una card che non parte per i predecessori, per il limite in Test o per quello di sessioni lascia una riga: dice perche
                # (il motivo quota no: vale per tutte le card e a ogni giro sarebbe rumore, lo dice una volta Close-Sessione)
                if ($decision.Reason -and $decision.Reason.Type -in 'predecessori', 'limiteTest', 'limiteAmbienti', 'limiteSessioni', 'funzionalitaIllegibile', 'funzionalitaPerduta', 'inFeatureSenzaPrUnita', 'senzaSorelle', 'conflittiFunzionalita', 'ciRossaFunzionalita', 'chiusuraInBozza') {
                    Write-Log 'INFO' "card $($cardAdo.Id): $(Format-QueueReason $decision.Reason)"
                }
            }
            catch { Write-Log 'ERRORE' (Format-LogLine 'LetturaNonRiuscita' @($cardAdo.Id, $_.Exception.Message)); continue }

            if ($WhatIf) {
                foreach ($a in $actions) { Write-Test "card $($cardAdo.Id) ($($cardAdo.State)): $(Format-Action $a)" }
                continue
            }

            $k = @{ Card = $cardAdo; Sc = $sc; State = $state; AreaEntry = $areaEntry; Pr = $snap.Pr; Task = $snap.Task; Context = $ctx; Titolare = $titolare; Io = $io; Launched = $false }
            foreach ($a in $actions) {
                try { Invoke-Action $cfg $k $a }
                catch {
                    $msg = $_.Exception.Message
                    Write-Log 'ERRORE' (Format-LogLine 'AzioneFallita' @($cardAdo.Id, $a.Type, $msg))
                    # D42: il responsabile della passata non e partito. La passata non conta: al giro dopo riparte.
                    if ($a.Type -eq 'LanciaSessione' -and $a.Reason -eq 'attesa') { Undo-HoldPass $sc }
                    try { Set-OnHold $cfg $cardAdo $sc $titolare "L'azione $($a.Type) e fallita: $msg" $null }
                    catch { Write-Log 'ERRORE' (Format-LogLine 'OnHoldFallito' @($cardAdo.Id, $_.Exception.Message)) }
                    break
                }
            }

            # ultimoCommento avanza solo se i commenti nuovi sono stati consumati: una sessione lanciata sulla card,
            # oppure tutti di agenti. Se un limite ha bloccato le azioni, il commento di una persona resta nuovo.
            $new = @($snap.Comments)
            if ($new.Count -gt 0) {
                $agentsAll = @($new | Where-Object { Test-PersonComment $_ }).Count -eq 0
                if ($k.Launched -or $agentsAll) {
                    $sc['lastComment'] = [int](($new | ForEach-Object { [int]$_.Id } | Measure-Object -Maximum).Maximum)
                }
            }
            Save-State -State $state -Path $script:StatePath
        }
        if (-not $WhatIf) {
            if (-not $Card) { Remove-OrphanEnvironments $cfg $activeSessions $state }
            Save-State -State $state -Path $script:StatePath
        }
    }
    finally {
        if (-not $WhatIf) { Exit-Cycle -Name $cycleName }
    }
}

# Il PAT dello smistatore in scadenza: se pat-info.json dice che scade entro 7 giorni, una riga di log una volta sola per quella
# scadenza (il file pat-scadenza-avvisata ne tiene la data: dopo il rinnovo la data cambia e la riga riparte). L'avviso a
# Titolare lo manda il supervisore (D51), che legge pat-info.json da solo: questa riga e solo traccia nel log. Un errore qui non
# ferma il giro.
function Test-PatDeadline {
    try {
        if (-not (Test-Path -LiteralPath $PatInfoPath)) { return }
        $info = Get-Content -LiteralPath $PatInfoPath -Raw | ConvertFrom-StoredJson
        $validTo = [string](Get-Field (Get-Field $info 'dispatcher') 'validTo')
        $expiry = ConvertTo-DataUtc $validTo
        if ($null -eq $expiry -or $expiry -gt [datetime]::UtcNow.AddDays(7)) { return }
        if ($WhatIf) { return }
        $sign = Join-Path $DataFolder 'pat-scadenza-avvisata'
        if ((Test-Path -LiteralPath $sign) -and ((Get-Content -LiteralPath $sign -Raw).Trim() -eq $validTo)) { return }
        $data = $expiry.ToLocalTime().ToString('dd/MM/yyyy')
        Write-Log 'AVVISO' (Format-LogLine 'PatInScadenza' @($data))
        if (-not (Test-Path -LiteralPath $DataFolder)) { New-Item -ItemType Directory -Path $DataFolder -Force | Out-Null }
        [IO.File]::WriteAllText($sign, $validTo, [Text.UTF8Encoding]::new($false))
    }
    catch { Write-Log 'ERRORE' "controllo della scadenza del PAT: $($_.Exception.Message)" }
}

try { Invoke-CompleteCycle }
catch {
    # un 401 e un PAT scaduto o revocato: il messaggio dice gia cosa fare
    if ($_.Exception.Message -match 'PAT scaduto o revocato') {
        # il supervisore (D51) riconosce questa riga e avvisa: qui basta che nel log ci sia, con il testo che dice cosa fare
        Write-Log 'ERRORE' (Format-LogLine 'GiroFermato' @($_.Exception.Message))
    }
    else { Write-Log 'ERRORE' (Format-LogLine 'GiroInterrotto' @($_.Exception.Message)) }
    # D53: il giro di prova a vuoto e la verifica di una versione appena aggiornata: un giro che si interrompe non deve uscire con 0.
    # Fuori da -WhatIf il codice resta quello di sempre (l'attivita pianificata non segna in errore un giro che ha scritto il suo log).
    if ($WhatIf) { exit 1 }
}
