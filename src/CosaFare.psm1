# Cosa deve fare una persona davanti a un on-hold (D57): il gesto, perche serve, perche non l'hanno fatto gli agenti e cosa
# succede togliendo l'on-hold. Funzioni pure: le usano lo smistatore (il commento di on-hold), il supervisore (la voce su
# Telegram) e la vista (la riga della card e le card che la aspettano). Il gesto lo scrive il ruolo che ha visto la causa,
# di solito il responsabile, con le righe "Per Titolare:", "Perche:" e "Perche non gli agenti:" in testa al suo testo;
# quando mancano vale il testo predefinito, per inAttesaPer e causa.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# Le tre righe del ruolo, cercate a inizio riga con o senza elenco, citazione o grassetto, e con o senza accento.
$script:Labels = [ordered]@{
    # il brief del responsabile dice "Per il titolare:"; si accetta anche la forma senza articolo
    ManualAction           = 'Per (?:il )?titolare'
    WhyNotAgents = 'Perch(?:e|é|è) non gli agenti'
    Why          = 'Perch(?:e|é|è)'
}

# Le righe del ruolo in un testo: @{ Gesto; Perche; PercheNonAgenti; Fonte = 'agente' } oppure $null senza la riga "Per Titolare:".
# Vale la prima occorrenza di ogni riga; il markdown intorno all'etichetta e al testo si toglie.
function Get-PersonDirections([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $foundVersions = @{}
    foreach ($line in ($Text -split '\r?\n')) {
        foreach ($k in $script:Labels.Keys) {
            if ($foundVersions.ContainsKey($k)) { continue }
            $m = [regex]::Match($line, "^\s*(?:[-*+>]\s*|\d+[.)]\s*)*[*_]*(?:$($script:Labels[$k]))[*_]*\s*:[*_]*\s*(.+?)\s*$", 'IgnoreCase')
            if ($m.Success) { $foundVersions[$k] = ($m.Groups[1].Value -replace '\*\*|__', '').Trim(); break }
        }
    }
    if (-not $foundVersions['ManualAction']) { return $null }
    [ordered]@{ ManualAction = $foundVersions['ManualAction']; Why = $foundVersions['Why']; WhyNotAgents = $foundVersions['WhyNotAgents']; Source = 'agente' }
}

# Il testo predefinito quando il ruolo non ha scritto le sue righe. Motivo: quello dell'on-hold; Per: inAttesaPer; Causa:
# causaAttesa di Close-Sessione (silenzio, morta, fallita, scritture) o vuota.
function Get-DefaultDirections([string]$Reason, $Target, [string]$Cause) {
    $g, $p, $n = switch ($true) {
        ($Cause -eq 'scritture') {
            "guarda il worktree della card: rimettilo com'era o tieni cio che serve"
            'un ruolo in sola lettura ha cambiato il worktree (D39)'
            'lo smistatore non decide quali modifiche tenere: una scrittura non prevista la valuta una persona'
            break
        }
        ($Cause -eq 'fallita') {
            'leggi nel registro delle sessioni perche la sessione e fallita (un errore o comandi negati dai permessi) e togli la causa'
            'la sessione e fallita: un nuovo tentativo uguale fallirebbe di nuovo'
            'lo smistatore non riprova una sessione fallita e il supervisore non riavvia le sessioni delle card (D51)'
            break
        }
        ($Cause -in 'silenzio', 'morta') {
            "leggi l'ultimo commento e il registro delle sessioni della card e capisci perche la sessione si ferma"
            'la sessione si e fermata per la seconda volta'
            'lo smistatore riprende da solo una sessione ferma una volta sola (D51): la seconda volta serve qualcuno che capisca perche'
            break
        }
        ($Target -eq 'limite' -and $Reason -match 'rilanciare la validazione') {
            'apri il log della build della PR e guarda il test che fallisce: se e instabile rilancia la validazione, se e un errore vero scrivi sulla card cosa correggere'
            'dev ha chiesto per la seconda volta di rilanciare la validazione (D38)'
            'dev non puo rilanciare una build, lo smistatore la rilancia una volta sola (D38) e il supervisore non rilancia le validazioni delle PR delle card (D51)'
            break
        }
        ($Target -eq 'limite') {
            'leggi gli ultimi commenti della card e togli la causa, oppure scrivi sulla card come proseguire'
            $Reason
            'gli agenti hanno gia riprovato fino al limite di config/limiti.json e il responsabile non ha trovato una correzione (D42)'
            break
        }
        ($Target -eq 'deploy') {
            'apri il run del deploy in Test (il link e nei commenti della card) e togli la causa'
            'il deploy in Test e fallito'
            'il responsabile non puo rilanciare un deploy e il supervisore non tocca i deploy (D51)'
            break
        }
        default {
            'leggi gli ultimi commenti della card e togli la causa'
            $Reason
            'nessun agente ha il permesso o il dato per farlo, e il supervisore da solo riavvia solo la vista e i run falliti per infrastruttura (D51)'
        }
    }
    [ordered]@{ ManualAction = $g; Why = $p; WhyNotAgents = $n; Source = 'predefinita' }
}

# Le righe del ruolo, completate con il testo predefinito dove mancano; senza le righe del ruolo, il predefinito.
function Get-HoldDirections([string]$Text, [string]$Reason, $Target, [string]$Cause) {
    $base = Get-DefaultDirections $Reason $Target $Cause
    # le righe di una sessione non valgono per un on-hold di Close-Sessione: lo ha deciso lo smistatore, non il ruolo
    $agent = if ($Cause) { $null } else { Get-PersonDirections $Text }
    if ($null -eq $agent) { return $base }
    foreach ($k in 'Why', 'WhyNotAgents') { if (-not $agent[$k]) { $agent[$k] = $base[$k] } }
    $agent
}

# Cosa succede togliendo l'on-hold, per inAttesaPer. Con 'sessione' non si nomina il ruolo: dopo una passata D42 riparte
# chi lavorava prima del responsabile, e lo stato al momento dell'on-hold non sempre lo dice.
function Get-RemoveHoldEffect($Target) {
    switch ($Target) {
        'sessione' { "riparte l'agente che si era fermato, e trova il tuo intervento" }
        'limite' { 'i contatori ripartono da zero e lo smistatore riprende la card dallo stato in cui e' }
        'deploy' { 'lo smistatore dimentica il run fallito e riaccoda il deploy in Test' }
        default { 'lo smistatore riprende la card dallo stato in cui e, al prossimo giro' }
    }
}

$script:DraftNotice = 'Non riportarla in Draft o in New: lo smistatore la tratterebbe come una card nuova e perderebbe la PR e il ramo.'

# La sezione "Cosa fare" in righe: i due passi in ordine, perche, perche non gli agenti, l'avviso. La usano vista e supervisore.
function Get-WhatToDoLines($Directions, $Target) {
    if ($null -eq $Directions) { return @() }
    @(
        "1. $(Get-Field $Directions 'ManualAction')"
        "2. Togli l'on-hold: $(Get-RemoveHoldEffect $Target)."
        $(if (Get-Field $Directions 'Why') { "Perche: $(Get-Field $Directions 'Why')" })
        $(if (Get-Field $Directions 'WhyNotAgents') { "Perche non l'hanno fatto gli agenti: $(Get-Field $Directions 'WhyNotAgents')" })
        $script:DraftNotice
    ) | Where-Object { $_ }
}

# La stessa sezione in Markdown, per il commento di on-hold sulla card: un paragrafo per riga (gli a capo singoli si perdono).
function Format-WhatToDo($Directions, $Target) {
    $lines = @(Get-WhatToDoLines $Directions $Target)
    if ($lines.Count -eq 0) { return '' }
    "**Cosa fare**`n`n" + ($lines -join "`n`n")
}

# La sessione finita per ultima sulla card, fra quelle di ultimaSessione: @{ Ruolo; Sessione } o $null. La sessione senza fine
# conta dal suo inizio.
function Get-LastCardSession($Sc) {
    $us = Get-Field $Sc 'lastSession'
    if ($null -eq $us) { return $null }
    $roles = if ($us -is [System.Collections.IDictionary]) { @($us.Keys) } else { @($us.PSObject.Properties | ForEach-Object { $_.Name }) }
    $latest = $null; $lastWhen = $null; $last = $null
    foreach ($role in $roles) {
        $s = Get-Field $us $role
        $when = ConvertTo-DataUtc (Get-Field $s 'end')
        if ($null -eq $when) { $when = ConvertTo-DataUtc (Get-Field $s 'start') }
        if ($null -ne $when -and ($null -eq $lastWhen -or $when -gt $lastWhen)) { $latest = $s; $lastWhen = $when; $last = $role }
    }
    if ($null -eq $latest) { return $null }
    @{ Role = $last; Session = $latest }
}

# Il gesto per una predecessora in on-hold, visto dalla card che la aspetta (la vista lo mette sotto "Aspetta la card #86"):
# "e in on-hold: <gesto>, poi togli l'on-hold". Senza indicazioni (on-hold di prima di D57) rimanda al commento.
function Format-PredecessorManualActionOnHold($Directions) {
    $g = [string](Get-Field $Directions 'ManualAction')
    if ($g) { "e in on-hold: $($g.TrimEnd('.')), poi togli l'on-hold" } else { "e in on-hold: leggi il commento dello smistatore sulla card" }
}

Export-ModuleMember -Function Get-PersonDirections, Get-DefaultDirections, Get-HoldDirections, Get-RemoveHoldEffect, Get-WhatToDoLines, Format-WhatToDo, Get-LastCardSession, Format-PredecessorManualActionOnHold
