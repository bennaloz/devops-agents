Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# La memoria dei ruoli (D46): le funzioni pure sul formato delle lezioni. Nessun git, nessun Azure DevOps, nessun file:
# lavorano su testi. Chi legge e scrive i file e memoria.ps1; qui sta cio che il formato e le regole decidono.
#
# Un file e una sequenza di blocchi separati da una riga vuota:
#   ### <ruolo>-<NNN>
#   - Situazione: ...
#   - Cosa fare: ...
#   - Perché: ...
#   - Card: <id>

# I quattro campi: la chiave del JSON che arriva su stdin e l'etichetta nel file. Il nome di un campo sta solo qui.
$script:Fields = @(
    @{ Key = 'situation'; Label = 'Situazione'; Property = 'Situation' }
    @{ Key = 'whatToDo'; Label = 'Cosa fare'; Property = 'WhatToDo' }
    @{ Key = 'why'; Label = 'Perché'; Property = 'Why' }
    @{ Key = 'card'; Label = 'Card'; Property = 'Card' }
)
$script:InTrialLabel = '(in prova)'
# L'etichetta serve anche a chi riconosce le righe LEZIONE: del ruolo (Sessioni.psm1), che copia il titolo come lo vede.
function Get-InTrialLabel { $script:InTrialLabel }
$script:ConflictsTitle = '## Conflitti con le regole scritte'

function ConvertTo-LessonText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Situation, [Parameter(Mandatory)][string]$WhatToDo,
        [Parameter(Mandatory)][string]$Why, [Parameter(Mandatory)][string]$Card
    )
    $values = @{ Situation = $Situation; WhatToDo = $WhatToDo; Why = $Why; Card = $Card }
    $lines = @("### $Id") + @($script:Fields | ForEach-Object { "- $($_.Label): $($values[$_.Property])" })
    $lines -join "`n"
}

# Un testo in lezioni. Un blocco comincia con "### <ruolo>-<NNN>"; un titolo che non ha quella forma non e una lezione
# e il suo testo non si attribuisce alla lezione prima. Testo e il blocco com'e, senza spazi a fine riga: serve a
# riconoscere una lezione identica su develop.
function Read-Lessons {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $blocks = [System.Collections.Generic.List[object]]::new()
    $current = $null
    foreach ($line in ($Text -split "`r?`n")) {
        $r = $line.TrimEnd()
        if ($r -match '^###\s') {
            $current = [System.Collections.Generic.List[string]]::new()
            $blocks.Add($current)
        }
        if ($null -ne $current) { $current.Add($r) }
    }
    foreach ($b in $blocks) {
        if ($b[0] -notmatch '^###\s+(.+)-(\d+)\s*$') { continue }
        $role = $Matches[1]; $number = [int]$Matches[2]
        $lines = @($b)
        while ($lines.Count -gt 1 -and $lines[-1] -eq '') { $lines = @($lines[0..($lines.Count - 2)]) }
        $lesson = [ordered]@{ Id = "$role-$($Matches[2])"; Role = $role; Numero = $number }
        foreach ($c in $script:Fields) {
            $foundVersion = $lines | Where-Object { $_ -match ('^- ' + [regex]::Escape($c.Label) + ':\s*(.*)$') } | Select-Object -First 1
            $lesson[$c.Property] = if ($foundVersion) { ($foundVersion -replace ('^- ' + [regex]::Escape($c.Label) + ':\s*'), '') } else { '' }
        }
        $lesson.Text = $lines -join "`n"
        [pscustomobject]$lesson
    }
}

# Gli errori dei quattro campi, uno per campo; nessuno se la lezione e a posto. Una riga per campo perche il formato ne
# ha una: un a capo dentro un campo spezzerebbe il blocco.
function Test-LessonFields {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Fields)
    foreach ($c in $script:Fields) {
        $v = Get-Field $Fields $c.Key
        if ($null -eq $v -or [string]::IsNullOrWhiteSpace([string]$v)) { "manca il campo '$($c.Key)' o e vuoto" }
        elseif (([string]$v) -match '[\r\n]') { "il campo '$($c.Key)' va scritto su una riga sola" }
    }
}

# Il massimo fra le lezioni del ruolo nei testi dati (tutti i file del ruolo, anche su develop) piu uno.
function Get-NextLessonId {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Role, [AllowNull()][AllowEmptyCollection()][string[]]$Texts)
    $maximum = 0
    foreach ($t in @($Texts)) {
        foreach ($l in @(Read-Lessons $t)) {
            if ($l.Role -eq $Role -and $l.Numero -gt $maximum) { $maximum = $l.Numero }
        }
    }
    '{0}-{1:000}' -f $Role, ($maximum + 1)
}

# Vero se il file ha gia il numero di lezioni del tetto: una in piu e oltre.
function Test-MemoryFull {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][int]$Cap)
    @(Read-Lessons $Text).Count -ge $Cap
}

function Join-Blocks($Blocks) {
    $b = @($Blocks)
    if ($b.Count -eq 0) { return '' }
    ($b -join "`n`n") + "`n"
}

function Add-LessonToText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Lesson)
    Join-Blocks (@(Read-Lessons $Text | ForEach-Object { $_.Text }) + @($Lesson))
}

# Null se l'id non c'e: decide chi chiama quale errore dare.
function Set-LessonInText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Lesson)
    $l = @(Read-Lessons $Text)
    if (-not ($l | Where-Object Id -eq $Id)) { return $null }
    Join-Blocks @($l | ForEach-Object { if ($_.Id -eq $Id) { $Lesson } else { $_.Text } })
}

function Remove-LessonFromText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Id)
    $l = @(Read-Lessons $Text)
    if (-not ($l | Where-Object Id -eq $Id)) { return $null }
    Join-Blocks @($l | Where-Object Id -ne $Id | ForEach-Object { $_.Text })
}

# Le lezioni di un file con l'etichetta in prova. Si parte dalla versione del ramo in prova se c'e ($null = il ramo o il
# file non c'e), altrimenti da develop: una lezione tolta sul ramo non si mostra piu. In prova e una lezione il cui
# blocco (id + testo) non c'e identico su develop; il confronto distingue le maiuscole (-cnotin: -notin non le distingue). Prende testi, non legge git: la compone anche chi avvia le sessioni.
function Get-LessonsWithLabel {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Develop, [AllowNull()][AllowEmptyString()]$InTrial)
    $stable = @(Read-Lessons $Develop | ForEach-Object { $_.Text })
    $base = if ($null -eq $InTrial) { $Develop } else { $InTrial }
    foreach ($l in @(Read-Lessons $base)) {
        Add-Member -InputObject $l -NotePropertyName InTrial -NotePropertyValue ($l.Text -cnotin $stable) -PassThru
    }
}

# Le lezioni come testo da leggere: il titolo di una lezione in prova porta l'etichetta.
function ConvertTo-LessonsText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()]$Lessons)
    Join-Blocks @(@($Lessons) | ForEach-Object {
            if ($_.InTrial) { ($_.Text -replace '^([^\n]*)', "`$1 $script:InTrialLabel") } else { $_.Text }
        })
}

# Il brief di un ruolo con in fondo le sue lezioni: prima quelle di comune, poi quelle del repo, le in prova marcate.
# File e l'elenco {Nome, Develop, InProva} di Get-MemoriaDelRuolo (testi, $null dove il file o il ramo non c'e). Senza
# nessuna lezione restituisce il brief com'e: la sezione Memoria non compare nemmeno vuota. Cosa sia la sezione e come
# si usa lo dice il brief del ruolo, qui ci sono solo i titoli.
function New-BriefWithMemory {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Brief, [AllowNull()][AllowEmptyCollection()]$File)
    $common = @(@($File) | Where-Object { $null -ne $_ -and $_.Name -eq 'comune' })
    $repo = @(@($File) | Where-Object { $null -ne $_ -and $_.Name -ne 'comune' })
    $sections = foreach ($f in @($common) + @($repo)) {
        $lessons = @(Get-LessonsWithLabel -Develop $f.Develop -InTrial $f.InTrial)
        if ($lessons.Count -eq 0) { continue }
        $title = if ($f.Name -eq 'comune') { '## Lezioni comuni a tutti i repo' } else { "## Lezioni del repo $($f.Name)" }
        "$title`n`n$((ConvertTo-LessonsText $lessons).TrimEnd())"
    }
    if (@($sections).Count -eq 0) { return $Brief }
    "$($Brief.TrimEnd())`n`n# Memoria`n`n$(@($sections) -join "`n`n")`n"
}

# ---- il riassunto dell'apprendimento (D46, "Misura") ----------------------------------------------------------------
# Dalle righe del registro (Get-RigheApprendimento) a quello che mostrano la vista e la descrizione della PR della memoria:
# e il solo posto del calcolo, i due lo leggono da qui.
#
# Per ruolo e per settimana ISO (da lunedi, in UTC come le date del registro): blocchi, on-hold, correzioni e lezioni
# applicate. La finestra e di $script:SettimaneRiassunto settimane intere prima di quella di $Adesso, piu quella di $Adesso:
# una sola costante: vista e PR non passano -Settimane, e il testo da mostrare e nel riassunto (Finestra). Una riga di tipo
# sconosciuto, senza ruolo, con la data illeggibile o con la card non numerica o vuota si ignora: il registro lo scrivono altri
# (anche a mano) e una riga rotta non deve far sparire la tabella.
#
# Una lezione L ha "evitato un blocco" quando una riga lezioneApplicata (ruolo R, card C) rispetta tutte e tre:
#  - C non e la card d'origine di L (il campo Card della lezione): sulla card d'origine il blocco e stato visto, su un'altra
#    la lezione l'ha anticipato. Le origini arrivano in $LezioniConosciute (id -> card, ConvertTo-LezioniConosciute): una
#    lezione di cui non si conosce l'origine non conta;
#  - la sessione in cui e stata applicata non e finita 'bloccato' o 'bivio': lo dice il campo esito della riga, scritto da chi
#    chiude la sessione, perche l'ordine dei millisecondi fra la riga di blocco e questa non e un criterio;
#  - dopo di lei R non ha su C una riga blocco, onHold o correzione (la correzione del reviewer e proprio il fallimento che
#    la lezione doveva evitare).
# Non prova che sia stata la lezione: dice che dove e stata seguita il ruolo non si e fermato. Il conto e "finora": una card
# ancora aperta puo cambiarlo. Una lezione applicata piu volte sulla stessa card conta una volta.
$script:LearningTypes = @('blocco', 'onHold', 'correzione', 'lezioneApplicata')
$script:StopTypes = @('blocco', 'onHold', 'correzione')
$script:BlockedOutcomes = @('bloccato', 'bivio')
$script:DigestWeeks = 4

function Get-DigestWindowText([int]$Weeks) { "ultime $Weeks settimane intere piu quella in corso" }

function Get-IsoMonday([datetime]$Data) { $d = $Data.Date; $d.AddDays(-(([int]$d.DayOfWeek + 6) % 7)) }

# Id -> card d'origine di ogni lezione data (stabili e in prova, di tutti i ruoli). Un'origine che non e un numero non entra:
# la lezione resta sconosciuta e non conta come evitata.
function ConvertTo-KnownLessons {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()]$Lessons)
    $known = @{}
    foreach ($l in @($Lessons)) {
        if ($null -eq $l) { continue }
        $card = 0
        if ([int]::TryParse(([string](Get-Field $l 'Card')).Trim(), [ref]$card)) { $known[[string](Get-Field $l 'Id')] = $card }
    }
    $known
}

# Il valore calcolato per $Chiave, ricalcolato solo se la chiave cambia: chi ridisegna a ogni giro non rifa il conto sullo stesso
# registro. $Cache e un hashtable di chi chiama (uno per processo di vista, niente stato nel modulo che un altro processo o un
# altro test si ritrovi); $Calcola riceve $Argomenti. Se lancia, niente si memorizza.
function Get-DigestFromCache([hashtable]$Cache, [string]$Key, [scriptblock]$Compute, [object[]]$Arguments = @()) {
    if ($Cache.ContainsKey('Key') -and $Cache.Key -ceq $Key) { return $Cache.Value }
    $value = & $Compute @Arguments
    $Cache.Key = $Key; $Cache.Value = $value
    $value
}

function Get-LearningDigest {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()]$Lines,
        [datetime]$Now = [datetime]::UtcNow,
        [int]$Weeks = $script:DigestWeeks,
        [AllowNull()][System.Collections.IDictionary]$KnownLessons = $null
    )
    $valid = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($Lines)) {
        if ($null -eq $r) { continue }
        $type = [string](Get-Field $r 'type'); $role = [string](Get-Field $r 'role')
        $data = ConvertTo-DataUtc (Get-Field $r 'data')
        $card = 0
        if ($type -notin $script:LearningTypes -or [string]::IsNullOrWhiteSpace($role) -or $null -eq $data) { continue }
        if (-not [int]::TryParse(([string](Get-Field $r 'card')).Trim(), [ref]$card)) { continue }
        $valid.Add([pscustomobject]@{ Type = $type; Role = $role; Data = $data; Card = $card; Lesson = [string](Get-Field $r 'lesson'); Outcome = [string](Get-Field $r 'outcome') })
    }
    # L'ultimo stop di ogni ruolo|card, costruito una volta: la ricerca per ogni lezione applicata e un accesso al dizionario.
    $lastStop = @{}
    foreach ($v in $valid) {
        if ($v.Type -notin $script:StopTypes) { continue }
        $k = "$($v.Role)|$($v.Card)"
        if (-not $lastStop.ContainsKey($k) -or $v.Data -gt $lastStop[$k]) { $lastStop[$k] = $v.Data }
    }
    $first = (Get-IsoMonday $Now.ToUniversalTime()).AddDays(-7 * [math]::Max($Weeks, 0))
    $cells = @{}
    $avoided = @{}
    foreach ($v in $valid) {
        if ($v.Data -lt $first) { continue }
        $monday = Get-IsoMonday $v.Data
        $k = '{0:yyyy-MM-dd}|{1}' -f $monday, $v.Role
        if (-not $cells.ContainsKey($k)) {
            $cells[$k] = [pscustomobject]@{
                Monday = $monday.ToString('yyyy-MM-dd')
                Week = ('{0}-W{1:00}' -f [Globalization.ISOWeek]::GetYear($monday), [Globalization.ISOWeek]::GetWeekOfYear($monday))
                Role = $v.Role; Blocks = 0; OnHold = 0; Corrections = 0; AppliedLessons = 0
            }
        }
        $cell = $cells[$k]
        switch ($v.Type) {
            'blocco' { $cell.Blocks++ }
            'onHold' { $cell.OnHold++ }
            'correzione' { $cell.Corrections++ }
            'lezioneApplicata' { $cell.AppliedLessons++ }
        }
        if ($v.Type -ne 'lezioneApplicata' -or -not $v.Lesson) { continue }
        if ($null -eq $KnownLessons -or -not $KnownLessons.Contains($v.Lesson)) { continue }
        if ($v.Card -eq [int]$KnownLessons[$v.Lesson]) { continue }
        if ($v.Outcome -in $script:BlockedOutcomes) { continue }
        $stop = $lastStop["$($v.Role)|$($v.Card)"]
        if ($null -ne $stop -and $stop -gt $v.Data) { continue }
        $ek = "$($v.Role)|$($v.Lesson)"
        if (-not $avoided.ContainsKey($ek)) { $avoided[$ek] = [pscustomobject]@{ Role = $v.Role; Lesson = $v.Lesson; Card = [System.Collections.Generic.SortedSet[int]]::new() } }
        [void]$avoided[$ek].Card.Add($v.Card)
    }
    [pscustomobject]@{
        Weeks = $Weeks; Window = (Get-DigestWindowText $Weeks)
        Lines = @($cells.Values | Sort-Object @{ e = 'Monday'; Descending = $true }, Role)
        Avoided = @($avoided.Values | ForEach-Object { [pscustomobject]@{ Role = $_.Role; Lesson = $_.Lesson; Card = @($_.Card) } } | Sort-Object Role, Lesson)
    }
}

# Il riassunto in righe di testo per la descrizione della PR: i totali per ruolo sulle settimane del riassunto e le lezioni
# che hanno evitato un blocco. Prima la testata e i totali, poi gli evitati: chi taglia lo fa dalla coda.
function Get-PrDigestLines($Digest) {
    if ($null -eq $Digest -or (@($Digest.Lines).Count -eq 0 -and @($Digest.Avoided).Count -eq 0)) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Apprendimento ($($Digest.Window))")
    foreach ($g in @($Digest.Lines | Group-Object Role | Sort-Object Name)) {
        $sum = { param($p) [int](($g.Group | Measure-Object $p -Sum).Sum) }
        $lines.Add("- $($g.Name): $(& $sum 'Blocks') blocchi, $(& $sum 'OnHold') on-hold, $(& $sum 'Corrections') correzioni, $(& $sum 'AppliedLessons') lezioni applicate")
    }
    if (@($Digest.Avoided).Count -gt 0) {
        $lines.Add('Lezioni che hanno evitato un blocco finora (applicate su una card diversa da quella d''origine, e il ruolo non si e fermato):')
        foreach ($e in @($Digest.Avoided)) { $lines.Add("- $($e.Lesson) ($($e.Role)): card $(@($e.Card) -join ', ')") }
    }
    $lines
}

# Aggiunge in coda al testo le righe del riassunto finche stanno nel limite: la testata da sola non dice niente, quindi si
# parte da testata piu una riga, e se nemmeno quelle ci stanno non si aggiunge nulla.
function Add-DigestToDescription([string]$Text, [string[]]$Lines, [int]$Limit) {
    $out = $Text
    for ($n = 2; $n -le @($Lines).Count; $n++) {
        $candidate = "$Text`n`n" + (@($Lines)[0..($n - 1)] -join "`n")
        if ($candidate.Length -gt $Limit) { break }
        $out = $candidate
    }
    $out
}

# La descrizione della PR della memoria: le lezioni in prova (id e situazione) e le note di conflitto con le regole
# scritte, una riga ciascuna, e in coda il riassunto dell'apprendimento (Get-RiassuntoApprendimento) se c'e.
# Azure DevOps rifiuta una descrizione oltre il suo limite, e una PR che non si aggiorna e una lezione che nessuno vede:
# $Limite e il massimo del testo, lo dice Ado.psm1 (Get-AdoLimiteTestoPr) perche e lui ad aggiungere la firma. Se non ci
# sta, si omettono le lezioni piu vecchie (numero piu basso) e la descrizione lo dice. Le note di conflitto restano
# sempre, perche sono la parte che un umano deve leggere; le identiche non si ripetono. Il riassunto ha la priorita piu
# bassa: entra solo con lo spazio che resta, riga per riga dall'alto.
function New-MemoryPrDescription {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()]$LessonsInTrial, [AllowNull()][AllowEmptyCollection()][string[]]$Conflicts, $Digest = $null, [Parameter(Mandatory)][int]$Limit)
    $notes = @($Conflicts | Where-Object { $_ } | ForEach-Object { (($_ -split '\s*\r?\n\s*') -join ' ').Trim() } | Select-Object -Unique)
    $all = @($LessonsInTrial)
    $build = {
        param($shown, [int]$omitted)
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add('Lezioni dei ruoli in prova (D46): alla fusione diventano stabili.')
        $lines.Add('')
        $lines.Add('## Lezioni in prova')
        if ($all.Count -eq 0) { $lines.Add('Nessuna lezione in prova.') }
        foreach ($x in $shown) { $lines.Add("- $($x.Id): $($x.Situation)") }
        if ($omitted -gt 0) { $lines.Add("- (altre $omitted lezioni in prova, le piu vecchie, non elencate: la descrizione ha un limite di $Limit caratteri)") }
        if ($notes.Count -gt 0) {
            $lines.Add('')
            $lines.Add($script:ConflictsTitle)
            foreach ($n in $notes) { $lines.Add("- $n") }
        }
        $lines -join "`n"
    }
    $shown = [System.Collections.Generic.List[object]]::new($all)
    $text = & $build $shown 0
    $digest = Get-PrDigestLines $Digest
    if ($text.Length -le $Limit) { return (Add-DigestToDescription $text $digest $Limit) }
    # dalla piu vecchia: a parita di numero (ruoli diversi) resta l'ordine in cui sono arrivate
    $order = @($all | ForEach-Object -Begin { $i = 0 } -Process { [pscustomobject]@{ L = $_; I = $i++ } } | Sort-Object { [int]$_.L.Numero }, I)
    $omitted = 0
    foreach ($o in $order) {
        [void]$shown.Remove($o.L)
        $omitted++
        $text = & $build $shown $omitted
        if ($text.Length -le $Limit) { break }
    }
    Add-DigestToDescription $text $digest $Limit
}

# Le note di conflitto gia nella descrizione di una PR: le righe "- ..." sotto il titolo della sezione.
function Get-ConflictNote {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Description)
    if ([string]::IsNullOrWhiteSpace($Description)) { return @() }
    $inside = $false
    foreach ($line in ($Description -split "`r?`n")) {
        if ($line.Trim() -eq $script:ConflictsTitle) { $inside = $true; continue }
        if (-not $inside) { continue }
        if ($line -match '^- (.+)$') { $Matches[1].Trim() } else { break }
    }
}

Export-ModuleMember -Function Get-InTrialLabel, ConvertTo-LessonText, Read-Lessons, Test-LessonFields, Get-NextLessonId, Test-MemoryFull,
    Add-LessonToText, Set-LessonInText, Remove-LessonFromText, Get-LessonsWithLabel, ConvertTo-LessonsText, New-BriefWithMemory,
    New-MemoryPrDescription, Get-ConflictNote, Get-LearningDigest, ConvertTo-KnownLessons, Get-DigestFromCache
