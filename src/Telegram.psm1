Set-StrictMode -Version Latest

# Avvisi in uscita su Telegram. Nessun modello. Il file del bot si legge dentro la funzione che fa la chiamata e il suo
# contenuto non si stampa, non va in un argomento di riga di comando, non finisce in un log o in un'eccezione: l'API
# vuole il valore nell'indirizzo, e i messaggi d'errore di Invoke-RestMethod possono citare l'indirizzo.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Stato.psm1') -Global

$script:ApiBase = 'https://api.telegram.org'
$script:TimeoutSec = 15
$script:MaxPreview = 300

function Get-TelegramDefaultTokenPath {
    Join-Path $HOME '.claude/telegram-token.txt'
}

function Get-TelegramDefaultChatPath([string]$DataFolder) {
    if (-not $DataFolder) { $DataFolder = Get-DataFolder }
    Join-Path $DataFolder 'telegram-chat.txt'
}

function Read-FileNotEmpty([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $t = ([IO.File]::ReadAllText($Path)).Trim()
    if ($t -eq '') { return $null }
    $t
}

# Configurato = esistono e non sono vuoti il file del bot e quello dell'id della chat.
function Test-TelegramConfigured {
    [CmdletBinding()]
    param([string]$DataFolder, [Alias('TokenPath')][string]$FileBot = (Get-TelegramDefaultTokenPath))
    $null -ne (Read-FileNotEmpty $FileBot) -and $null -ne (Read-FileNotEmpty (Get-TelegramDefaultChatPath $DataFolder))
}

# Dall'anteprima escono il codice e i tag: i messaggi lasciano la rete aziendale e non devono portare codice ne dati di
# clienti. Si toglie prima il codice (recintato, poi in linea), poi i tag, poi si decodificano le entita.
function ConvertTo-TelegramPreview {
    [CmdletBinding()]
    param([AllowNull()][string]$Text, [int]$Max = $script:MaxPreview)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $t = $Text
    $t = [regex]::Replace($t, '(?s)(`{3}|~{3}).*?(\1|\z)', ' ')
    $t = [regex]::Replace($t, '(?is)<pre\b.*?(</pre\s*>|\z)', ' ')
    $t = [regex]::Replace($t, '(?is)<code\b.*?(</code\s*>|\z)', ' ')
    $t = [regex]::Replace($t, '`[^`]*`', ' ')
    # i tag di blocco separano le parole, quelli in linea (b, i, a, span) no
    $t = [regex]::Replace($t, '(?i)</?(?:p|div|br|li|ul|ol|tr|td|th|table|h[1-6]|blockquote|hr)\b[^>]*>', ' ')
    $t = [regex]::Replace($t, '<[^>]*>', '')
    $t = [System.Net.WebUtility]::HtmlDecode($t)
    $t = [regex]::Replace($t, '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 1).TrimEnd() + [char]0x2026 }
    $t
}

# Testo semplice, senza parse_mode.
function Format-TelegramMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Title, [string]$Text, [Parameter(Mandatory)][string]$Url)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add(([regex]::Replace($Title, '\s+', ' ')).Trim())
    $preview = ConvertTo-TelegramPreview -Text $Text
    if ($preview) { $lines.Add(''); $lines.Add($preview) }
    $lines.Add(''); $lines.Add($Url)
    $lines -join "`n"
}

function Hide-Value([string]$Text, [string]$Value) {
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    if ($Value) {
        foreach ($v in @($Value, [uri]::EscapeDataString($Value), [uri]::EscapeUriString($Value), [Net.WebUtility]::UrlEncode($Value))) {
            if ($v) { $Text = $Text.Replace($v, '***') }
        }
    }
    # in ogni caso, qualunque cosa che abbia la forma di un valore del bot dentro un indirizzo
    [regex]::Replace($Text, 'bot\d+(?::|%3A)[^\s/"''<>]+', 'bot***', 'IgnoreCase')
}

# La sola funzione che parla con la rete: i test la sostituiscono. Un errore esce riscritto senza il valore segreto.
function Invoke-TelegramApi {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Token, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)]$Body)
    $call = @{
        Method = 'Post'; Uri = "$script:ApiBase/bot$Token/$Method"; TimeoutSec = $script:TimeoutSec
        ContentType = 'application/json; charset=utf-8'
        Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Compress -Depth 5))
    }
    $message = $null
    # -Verbose e -Debug esplicitamente spenti: il flusso verbose di Invoke-RestMethod stampa "POST <indirizzo>", e
    # l'indirizzo porta il valore del bot (vale anche con $VerbosePreference globale o -Verbose sullo smistatore).
    try { return Invoke-RestMethod @call -Verbose:$false -Debug:$false }
    catch {
        $msg = [string]$_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $d = [string]$_.ErrorDetails.Message
            if ($d.Length -gt 300) { $d = $d.Substring(0, 300) + '...' }
            $msg = "$msg - $d"
        }
        $message = Hide-Value $msg $Token
    }
    # Fuori dal catch: l'eccezione nuova non porta con se l'errore originale (e il suo indirizzo).
    throw "Invio a Telegram fallito (metodo $Method): $message"
}

# $true se il messaggio e partito, $false se Telegram non e configurato (non e un errore).
function Send-TelegramNotice {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title, [string]$Text, [Parameter(Mandatory)][string]$Url,
        [string]$DataFolder, [Alias('TokenPath')][string]$FileBot = (Get-TelegramDefaultTokenPath)
    )
    $bot = Read-FileNotEmpty $FileBot
    $chat = Read-FileNotEmpty (Get-TelegramDefaultChatPath $DataFolder)
    if ($null -eq $bot -or $null -eq $chat) { return $false }
    $failure = $null
    try {
        [void](Invoke-TelegramApi -Token $bot -Method 'sendMessage' -Body @{
            chat_id = $chat; text = (Format-TelegramMessage -Title $Title -Text $Text -Url $Url)
        })
    }
    catch { $failure = Hide-Value ([string]$_.Exception.Message) $bot }
    if ($failure) { throw $failure }
    $true
}


# ---- i topic del gruppo (D51) --------------------------------------------------------------------------------------
# La chat e un gruppo con i topic: un topic per tipo di notifica, creato dal bot (createForumTopic). Gli id stanno in
# telegram-topic.json nella cartella dati (non segreto): nome logico -> message_thread_id, piu l'ultimo tentativo di creazione
# fallito (si riprova solo dopo un'ora) e se la voce "dai al bot il permesso" e gia stata detta.

$script:TopicNames = [ordered]@{ urgenti = 'Urgenti'; riepilogo = 'Riepilogo'; rilasci = 'Rilasci'; diagnosi = 'Diagnosi'; aggiornamenti = 'Aggiornamenti' }
$script:HoursBetweenTopicAttempts = 1
$script:TopicNotExists = 'message thread not found|TOPIC_DELETED|TOPIC_ID_INVALID'

function Get-TelegramTopicPath([string]$DataFolder) {
    if (-not $DataFolder) { $DataFolder = Get-DataFolder }
    Join-Path $DataFolder 'telegram-topic.json'
}

# Un file illeggibile o rovinato vale come vuoto: al peggio si ricrea un topic, non si ferma il messaggio.
function Read-TopicState([string]$DataFolder) {
    $s = $null
    try { $s = Get-State -Path (Get-TelegramTopicPath $DataFolder) -Attempts 3 -HoldMs 50 } catch { $s = $null }
    if ($s -isnot [System.Collections.IDictionary]) { $s = @{} }
    if ($s['topic'] -isnot [System.Collections.IDictionary]) { $s['topic'] = @{} }
    if (-not $s.Contains('failed')) { $s['failed'] = $null }
    if (-not $s.Contains('notifiedPermission')) { $s['notifiedPermission'] = $false }
    $s
}

function Save-TopicState($State, [string]$DataFolder) {
    Save-State -State $State -Path (Get-TelegramTopicPath $DataFolder)
}

function Write-LogTelegram([scriptblock]$Log, [string]$Message) {
    if ($Log) { try { & $Log $Message } catch { } }
}

# L'id del topic di quel nome logico (urgenti, riepilogo, rilasci, diagnosi): quello salvato, altrimenti lo crea. $null se non c'e e
# non si riesce a crearlo (bot senza il permesso "Gestisci topic", chat che non e un forum, errore dell'API): chi manda scrive nel
# topic generale. Dopo un fallimento non si richiama l'API per un'ora. -Dimentica toglie prima l'id salvato (il topic e stato
# cancellato a mano) e ne crea uno nuovo.
function Get-TelegramTopicId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('urgenti', 'riepilogo', 'rilasci', 'diagnosi', 'aggiornamenti')][string]$Name,
        [string]$DataFolder, [Alias('TokenPath')][string]$FileBot = (Get-TelegramDefaultTokenPath),
        [scriptblock]$Log, [datetime]$Now = [datetime]::UtcNow, [switch]$Forget
    )
    $bot = Read-FileNotEmpty $FileBot
    $chat = Read-FileNotEmpty (Get-TelegramDefaultChatPath $DataFolder)
    if ($null -eq $bot -or $null -eq $chat) { return $null }
    $state = Read-TopicState $DataFolder
    if ($state['topic'].Contains($Name)) {
        if (-not $Forget) { return [int64]$state['topic'][$Name] }
        $state['topic'].Remove($Name)
    }
    $failed = $state['failed']
    if ($failed) {
        $q = ConvertTo-DataUtc (Get-Field $failed 'when')
        if ($q -and ($Now.ToUniversalTime() - $q).TotalHours -lt $script:HoursBetweenTopicAttempts) {
            # l'id dimenticato va comunque tolto dal file
            if ($Forget) { try { Save-TopicState $state $DataFolder } catch { } }
            return $null
        }
    }
    $id = $null; $failure = $null
    try {
        $r = Invoke-TelegramApi -Token $bot -Method 'createForumTopic' -Body @{ chat_id = $chat; name = $script:TopicNames[$Name] }
        $id = Get-Field (Get-Field $r 'result') 'message_thread_id'
        if (-not $id) { $failure = 'la risposta di createForumTopic non ha message_thread_id' }
    }
    catch { $failure = Hide-Value ([string]$_.Exception.Message) $bot }
    if ($failure) {
        $state['failed'] = @{ when = $Now.ToUniversalTime().ToString('o'); error = $failure }
        try { Save-TopicState $state $DataFolder } catch { Write-LogTelegram $Log "telegram-topic.json non si salva: $($_.Exception.Message)" }
        Write-LogTelegram $Log "Telegram: topic '$($script:TopicNames[$Name])' non creato, il messaggio va nel topic generale: $failure"
        return $null
    }
    $state['topic'][$Name] = [int64]$id
    $state['failed'] = $null
    $state['notifiedPermission'] = $false
    try { Save-TopicState $state $DataFolder } catch { Write-LogTelegram $Log "telegram-topic.json non si salva (il topic '$($script:TopicNames[$Name])' si ricreera): $($_.Exception.Message)" }
    Write-LogTelegram $Log "Telegram: creato il topic '$($script:TopicNames[$Name])'"
    [int64]$id
}

# $null se i topic vanno bene; altrimenti l'errore dell'ultima creazione fallita e se la voce del permesso e gia stata detta.
function Get-TelegramTopicProblem {
    [CmdletBinding()]
    param([string]$DataFolder)
    $s = Read-TopicState $DataFolder
    if (-not $s['failed']) { return $null }
    [pscustomobject]@{ Error = [string](Get-Field $s['failed'] 'error'); Notified = [bool]$s['notifiedPermission'] }
}

function Set-TelegramNotifiedPermission([string]$DataFolder) {
    $s = Read-TopicState $DataFolder
    if (-not $s['failed']) { return }
    $s['notifiedPermission'] = $true
    Save-TopicState $s $DataFolder
}

# ---- il testo (HTML, solo per i messaggi del supervisore) ----------------------------------------------------------
# Il testo variabile (titoli delle card, righe di log, diagnosi) passa da ConvertTo-AnteprimaTelegram (niente codice ne tag) e poi
# dall'escape HTML: i soli tag che escono sono quelli scritti qui, <b> e <a href>.

function ConvertTo-EscapedHtml([AllowNull()][string]$T) {
    if ($null -eq $T) { return '' }
    $T.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;')
}

function ConvertTo-HtmlTelegram {
    [CmdletBinding()]
    param([AllowNull()][string]$Text, [int]$Max = $script:MaxPreview)
    ConvertTo-EscapedHtml (ConvertTo-TelegramPreview -Text $Text -Max $Max)
}

# Il testo e gia escapato; l'indirizzo si escapa come valore di attributo.
function Get-LinkHtml([string]$Url, [string]$HtmlText) {
    if ([string]::IsNullOrWhiteSpace($Url)) { return $HtmlText }
    $u = (ConvertTo-EscapedHtml $Url.Trim()).Replace('"', '&quot;')
    "<a href=""$u"">$HtmlText</a>"
}

$script:ShortDays = 'dom', 'lun', 'mar', 'mer', 'gio', 'ven', 'sab'
# "Supervisore · lun 23/11 14:00", in ora locale.
function Format-TelegramHeader([datetime]$Now) {
    $l = $Now.ToLocalTime()
    'Supervisore ' + [char]0x00B7 + ' ' + $script:ShortDays[[int]$l.DayOfWeek] + ' ' + $l.ToString('dd\/MM HH\:mm', [cultureinfo]::InvariantCulture)
}

# Titolo, poi i blocchi separati da una riga vuota, sotto il limite di Telegram (contato sul testo con i tag): quelli che non entrano
# non si mandano e l'ultima riga dice quanti mancano.
$script:MessageLimit = 4096
function Join-TelegramBlocks([string]$Head, [string[]]$Blocks, [int]$Max, [string]$Singular, [string]$Plural) {
    $blocks = @($Blocks | Where-Object { $null -ne $_ })
    $text = $Head
    $included = 0
    foreach ($b in $blocks) {
        $missing = $blocks.Count - $included - 1
        # lo spazio per l'ultima riga si tiene da parte finche ce ne sono altri
        $reserve = if ($missing -gt 0) { 60 } else { 0 }
        if (($text + "`n`n" + $b).Length + $reserve -gt $Max) { break }
        $text += "`n`n" + $b
        $included++
    }
    if ($included -lt $blocks.Count) {
        $n = $blocks.Count - $included
        $text += "`n`n... e altre $n " + $(if ($n -eq 1) { $Singular } else { $Plural }) + ' (guarda la vista)'
    }
    $text
}

# Urgente: "🔴 cosa" in grassetto, poi l'azione con il link.
function Format-TelegramUrgent {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)][datetime]$Now, [string]$DefaultLink)
    $what = (ConvertTo-HtmlTelegram -Text ([string](Get-Field $AreaEntry 'Text')) -Max 400).TrimEnd('.')
    $line = [string][char]::ConvertFromUtf32(0x1F534) + " <b>$what</b>"
    if ([bool](Get-Field $AreaEntry 'Remembered')) {
        $hold = [string](Get-Field $AreaEntry 'Hold')
        $line += ' (ancora aperto' + $(if ($hold) { ", $hold" } else { '' }) + ')'
    }
    $action = ConvertTo-HtmlTelegram -Text ([string](Get-Field $AreaEntry 'Action')) -Max 300
    $link = [string](Get-Field $AreaEntry 'Link'); if (-not $link) { $link = $DefaultLink }
    (Format-TelegramHeader $Now) + "`n`n" + $line + $(if ($action) { "`n" + (Get-LinkHtml $link $action) } else { '' })
}

# Il riepilogo (D51): una voce per punto, "N. cosa" e a capo "→ azione" con il link sull'azione. $Voci: oggetti con Testo, Azione,
# Link (e Attesa, il "da quanto" di una voce ricordata; Diagnosi, se c'e una diagnosi: sta nel suo topic).
function Format-TelegramSummary {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()]$Entries, [Parameter(Mandatory)][datetime]$Now, [int]$Max = $script:MessageLimit)
    $entries = @($Entries | Where-Object { $null -ne $_ })
    $title = "<b>$($entries.Count) " + $(if ($entries.Count -eq 1) { 'cosa' } else { 'cose' }) + ' per te</b>'
    $i = 0
    $blocks = foreach ($v in $entries) {
        $i++
        $r = "$i. " + (ConvertTo-HtmlTelegram -Text ([string](Get-Field $v 'Text')) -Max 260).TrimEnd('.')
        $hold = [string](Get-Field $v 'Hold')
        if ($hold) { $r += " ($(ConvertTo-EscapedHtml $hold))" }
        $action = ConvertTo-HtmlTelegram -Text ([string](Get-Field $v 'Action')) -Max 220
        if ($action) { $r += "`n" + [char]0x2192 + ' ' + (Get-LinkHtml ([string](Get-Field $v 'Link')) $action) }
        foreach ($rg in @(Get-Field $v 'Lines')) { $rr = ConvertTo-HtmlTelegram -Text ([string]$rg) -Max 240; if ($rr) { $r += "`n   - $rr" } }
        # la diagnosi del modello ha un messaggio suo, nel topic Diagnosi
        if (-not [string]::IsNullOrWhiteSpace([string](Get-Field $v 'Diagnosis'))) { $r += "`ndiagnosi nel topic Diagnosi" }
        $r
    }
    Join-TelegramBlocks ((Format-TelegramHeader $Now) + "`n`n" + $title) @($blocks) $Max 'voce' 'voci'
}

# La diagnosi di un problema: un messaggio nel topic Diagnosi.
function Format-TelegramDiagnosis {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Problem, [Parameter(Mandatory)][string]$Diagnosis, [Parameter(Mandatory)][datetime]$Now)
    $p = (ConvertTo-HtmlTelegram -Text $Problem -Max 400).TrimEnd('.')
    (Format-TelegramHeader $Now) + "`n`n" + [char]::ConvertFromUtf32(0x1F50E) + " <b>$p</b>`n" + (ConvertTo-HtmlTelegram -Text $Diagnosis -Max 600)
}

# D53, gli aggiornamenti della suite: un messaggio nel topic Aggiornamenti. $Tipo e aggiornato (Da, A, le PR entrate, ciascuna con Numero,
# Titolo e Url), fallito (A e il commit scartato, Errore), attesa (le sessioni tengono ferma la copia da Ore ore).
function Format-TelegramUpdate {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('aggiornato', 'fallito', 'attesa', 'copiaRotta')][string]$Type, [Parameter(Mandatory)][datetime]$Now,
        [string]$Da, [string]$A, [object[]]$Pr = @(), [string]$Failure, [int]$Hours)
    $head = Format-TelegramHeader $Now
    switch ($Type) {
        'aggiornato' {
            $lines = @("$head`n`n" + [char]::ConvertFromUtf32(0x1F504) + " <b>Suite aggiornata</b>: $(ConvertTo-HtmlTelegram -Text $Da -Max 80) " + [char]0x2192 + " $(ConvertTo-HtmlTelegram -Text $A -Max 80)")
            foreach ($p in @($Pr | Where-Object { $_ })) {
                $t = ConvertTo-HtmlTelegram -Text ([string]$p.Title) -Max 120
                $lines += (Get-LinkHtml ([string](Get-Field $p 'Url')) "PR $($p.Numero)") + ": $t"
            }
            $lines -join "`n"
        }
        'fallito' {
            "$head`n`n" + [char]::ConvertFromUtf32(0x26A0) + " <b>Aggiornamento della suite fallito, tornato alla versione di prima</b>`ncommit scartato: $(ConvertTo-HtmlTelegram -Text $A -Max 80)`n$(ConvertTo-HtmlTelegram -Text $Failure -Max 600)"
        }
        'copiaRotta' {
            "$head`n`n" + [char]::ConvertFromUtf32(0x1F6A8) + " <b>Aggiornamento della suite: la copia e rimasta a meta</b>`nil ritorno alla versione di prima non e riuscito, la copia e lasciata a $(ConvertTo-HtmlTelegram -Text $A -Max 80). Va sistemata a mano.`n$(ConvertTo-HtmlTelegram -Text $Failure -Max 600)"
        }
        'attesa' {
            "$head`n`n" + [char]::ConvertFromUtf32(0x23F3) + " <b>Aggiornamento della suite in attesa</b>`nc'e una versione nuova ($(ConvertTo-HtmlTelegram -Text $A -Max 80)) ma da oltre $Hours ore ci sono sessioni di agenti in corso: non forzo, aggiorno appena finiscono."
        }
    }
}

# L'area come la si legge: gli ultimi due pezzi del percorso, "AI · Stime".
function Format-ShortArea([string]$Area) {
    $p = @($Area -split '[\\/]' | Where-Object { $_ })
    if ($p.Count -gt 2) { $p = $p[-2..-1] }
    $p -join (' ' + [char]0x00B7 + ' ')
}

# I rilasci in attesa (D51), nel topic Rilasci. $Gruppi, gia in ordine (oltre soglia in cima): Area, Card (Id, Titolo, Url), Giorni,
# OltreCard, OltreGiorni, MaxCard, MaxGiorni, Progetto, LinkRilascio (la pipeline orchestrator del progetto, o vuoto).
function Format-TelegramReleases {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()]$Groups, [Parameter(Mandatory)][datetime]$Now, [int]$Max = $script:MessageLimit)
    $groups = @($Groups | Where-Object { $null -ne $_ })
    # le card vere (una funzionalita e una voce con piu card); i gruppi senza NumeroCard sono fatti di card isolate
    $count = { param($g) $n = Get-Field $g 'CardNumber'; if ($null -ne $n) { [int]$n } else { @($g.Card).Count } }
    $total = 0; foreach ($g in $groups) { $total += (& $count $g) }
    $title = "<b>Da rilasciare in produzione: $total card</b>"
    $blocks = foreach ($g in $groups) {
        $n = & $count $g
        $da = if ([int]$g.Days -eq 0) { 'da meno di un giorno' } elseif ([int]$g.Days -eq 1) { 'da 1 giorno' } else { "da $($g.Days) giorni" }
        $oltre = [bool]$g.OltreCard -or [bool]$g.BeyondDays
        $line = $(if ($oltre) { [string][char]0x26A0 + [char]0xFE0F + ' ' } else { '' }) + "<b>$(ConvertTo-EscapedHtml (Format-ShortArea ([string]$g.Area)))</b>: $n card, la pi" + [char]0x00F9 + " vecchia aspetta $da"
        if ($oltre) {
            $thresholds = @(); if ($g.OltreCard) { $thresholds += "$($g.MaxCard) card" }; if ($g.BeyondDays) { $thresholds += "$($g.MaxDays) giorni" }
            $line += " (soglia: $($thresholds -join ' e '))"
        }
        $lines = @($line)
        foreach ($c in @($g.Card)) {
            $lines += '   ' + (Get-LinkHtml ([string]$c.Url) "#$($c.Id)") + ' ' + (ConvertTo-HtmlTelegram -Text ([string]$c.Title) -Max 60)
        }
        $lines += if ($g.ReleaseLink) { '   ' + [char]0x2192 + ' ' + (Get-LinkHtml ([string]$g.ReleaseLink) 'lancia il rilascio') }
                  else { '   rilascio: nessuna pipeline orchestrator nel progetto ' + (ConvertTo-EscapedHtml ([string]$g.Project)) }
        $lines -join "`n"
    }
    Join-TelegramBlocks ((Format-TelegramHeader $Now) + "`n`n" + $title) @($blocks) $Max 'area' 'aree'
}

# ---- l'invio -------------------------------------------------------------------------------------------------------

# Manda un messaggio gia formattato in HTML nel topic indicato. $true se e partito, $false se Telegram non e configurato. Senza
# topic o se non c'e e non si riesce a crearlo, il messaggio va nel topic generale (e -Log lo dice). Se il topic salvato non esiste
# piu (cancellato a mano) lo si dimentica e lo si ricrea una volta. Stessi riguardi di Invoke-TelegramApi per il valore del bot.
function Send-TelegramMessage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Text, [ValidateSet('', 'urgenti', 'riepilogo', 'rilasci', 'diagnosi', 'aggiornamenti')][string]$Topic = '',
        [string]$DataFolder, [Alias('TokenPath')][string]$FileBot = (Get-TelegramDefaultTokenPath),
        [scriptblock]$Log, [datetime]$Now = [datetime]::UtcNow
    )
    $bot = Read-FileNotEmpty $FileBot
    $chat = Read-FileNotEmpty (Get-TelegramDefaultChatPath $DataFolder)
    if ($null -eq $bot -or $null -eq $chat) { return $false }
    $id = $null
    if ($Topic) { $id = Get-TelegramTopicId -Name $Topic -DataFolder $DataFolder -FileBot $FileBot -Log $Log -Now $Now }
    $send = {
        param($IdTopic)
        $body = @{ chat_id = $chat; text = $Text; parse_mode = 'HTML'; link_preview_options = @{ is_disabled = $true } }
        if ($IdTopic) { $body['message_thread_id'] = [int64]$IdTopic }
        [void](Invoke-TelegramApi -Token $bot -Method 'sendMessage' -Body $body)
    }
    $failure = $null; $missing = $false
    try { & $send $id }
    catch {
        $failure = Hide-Value ([string]$_.Exception.Message) $bot
        if ($id -and $failure -match $script:TopicNotExists) { $missing = $true; $failure = $null }
    }
    if ($missing) {
        Write-LogTelegram $Log "Telegram: il topic '$($script:TopicNames[$Topic])' non esiste piu, lo ricreo"
        $id = Get-TelegramTopicId -Name $Topic -DataFolder $DataFolder -FileBot $FileBot -Log $Log -Now $Now -Forget
        try { & $send $id }
        catch { $failure = Hide-Value ([string]$_.Exception.Message) $bot }
    }
    if ($failure) { throw $failure }
    $true
}

Export-ModuleMember -Function Test-TelegramConfigured, ConvertTo-TelegramPreview, Format-TelegramMessage,
    Invoke-TelegramApi, Send-TelegramNotice, Get-TelegramDefaultTokenPath, Get-TelegramTopicPath, Get-TelegramTopicId,
    Get-TelegramTopicProblem, Set-TelegramNotifiedPermission, ConvertTo-HtmlTelegram, Format-TelegramHeader, Format-TelegramUrgent,
    Format-TelegramSummary, Format-TelegramDiagnosis, Format-TelegramUpdate, Format-TelegramReleases, Send-TelegramMessage
