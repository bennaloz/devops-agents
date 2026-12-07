#requires -Version 7
# L'ufficio: cosa fa ogni personaggio (al PC, alla macchinetta del caffe, a parlare con un altro). Funzione pura: riceve
# le stesse righe che la vista usa (sessioni in corso, coda) e lo stato locale (stato.json), non legge disco ne rete e non
# guarda l'orologio: l'ora la riceve. La pagina (VistaUfficioPagina.psm1) la disegna e non decide nulla da sola.
#
# Le regole, in breve:
#  - un ruolo con una sessione sta al PC, sulla card della sessione piu piccola; le altre sessioni dello stesso ruolo si contano;
#  - un ruolo senza sessione sta al caffe;
#  - una consegna e una card il cui ultimo ruolo che l'ha lavorata (ultimoRuolo nello stato) e diverso da quello che la lavora
#    adesso (la sessione in corso, o il ruolo in coda): la sessione di quell'ultimo ruolo e finita, e finita entro la finestra;
#  - in una consegna i due si parlano: chi non ha una sessione sta a parlare, chi ha la sessione sulla card sta al PC con
#    l'altro accanto. Una consegna non si fa se uno dei due e occupato su un'altra card (non puo lasciare il suo PC);
#  - un ruolo gia in una consegna non ne apre una seconda: la prima vince, in ordine di card.
#  - un ruolo fuori dall'elenco (il supervisore, per esempio) non ha personaggio e non entra nelle consegne.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# $Ruoli: i ruoli con un personaggio, nell'ordine in cui stanno in pagina. $InCorso: righe con Id, Ruolo, Titolo, Task, TitoloTask
# (Get-SessioniVista). $Coda: righe con Id, Ruolo, Titolo (Get-ModelloVista). $Stato: stato.json (chiave = id della card, come
# stringa). $Adesso: l'ora del disegno, in UTC. $FinestraMinuti: per quanti minuti dopo la fine della sessione di A la consegna
# resta visibile.
function Get-OfficeStations {
    [CmdletBinding()]
    param(
        [string[]]$Roles,
        [object[]]$InProgress = @(),
        [object[]]$Queue = @(),
        [hashtable]$State = @{},
        [datetime]$Now,
        [int]$WindowMinutes = 60
    )
    $okRoles = @($Roles)
    $sessionsFor = @{}                       # ruolo -> id delle card su cui siede, in ordine
    foreach ($r in $okRoles) { $sessionsFor[$r] = @() }
    $titles = @{}                            # id card -> titolo
    $worker = @{}                        # id card -> ruolo che la lavora adesso (sessione) o la prende (coda)
    foreach ($s in @($InProgress | Sort-Object { [int](Get-Field $_ 'Id') })) {
        $r = [string](Get-Field $s 'Role'); $k = "$(Get-Field $s 'Id')"
        $titles[$k] = Get-Field $s 'Title'
        if ($r -notin $okRoles) { continue }
        if (-not $sessionsFor.ContainsKey($r)) { $sessionsFor[$r] = @() }
        $sessionsFor[$r] += [int]$k
        $worker[$k] = $r
    }
    foreach ($c in @($Queue)) {
        $k = "$(Get-Field $c 'Id')"
        if (-not $titles.ContainsKey($k)) { $titles[$k] = Get-Field $c 'Title' }
        if (-not $worker.ContainsKey($k)) { $worker[$k] = [string](Get-Field $c 'Role') }
    }

    # le consegne: in ordine di card, una per card; un ruolo gia in una consegna non ne apre un'altra
    $deliveries = @()
    $busy = @{}
    foreach ($k in @($worker.Keys | Sort-Object { [int]$_ })) {
        $b = $worker[$k]
        if ($b -notin $okRoles) { continue }
        $sc = Get-Field $State $k
        $a = [string](Get-Field $sc 'lastRole')
        if ($a -eq '' -or $a -eq $b -or $a -notin $okRoles) { continue }
        $end = ConvertTo-DataUtc (Get-Field (Get-Field (Get-Field $sc 'lastSession') $a) 'end')
        if ($null -eq $end) { continue }
        if (($Now - $end).TotalMinutes -gt $WindowMinutes) { continue }
        if ($busy.ContainsKey($a) -or $busy.ContainsKey($b)) { continue }
        # ognuno dei due puo lasciare il suo PC solo se non siede su un'altra card
        if (@($sessionsFor[$a] | Where-Object { $_ -ne [int]$k }).Count -gt 0) { continue }
        if (@($sessionsFor[$b] | Where-Object { $_ -ne [int]$k }).Count -gt 0) { continue }
        $busy[$a] = $true; $busy[$b] = $true
        $deliveries += [pscustomobject]@{ Id = [int]$k; Title = $titles[$k]; From = $a; To = $b }
    }

    $characters = @(foreach ($r in $okRoles) {
        $ids = @($sessionsFor[$r])
        $seated = if ($ids.Count -gt 0) { $ids[0] } else { $null }
        $slot = [pscustomobject]@{
            Role = $r; Slot = 'caffe'; Id = $null; Title = $null; Task = $null; Others = 0; Con = $null; Balloon = $null; Direction = $null
        }
        if ($null -ne $seated) {
            $slot.Slot = 'pc'; $slot.Id = $seated; $slot.Title = $titles["$seated"]
            $slot.Others = $ids.Count - 1
            $session = @($InProgress | Where-Object { [int](Get-Field $_ 'Id') -eq $seated })[0]
            $slot.Task = Get-Field $session 'Task'
        }
        $slot
    })

    # ogni parte di una consegna: chi siede sulla card resta al PC con l'altro accanto, l'altro va a parlare
    foreach ($c in $deliveries) {
        $pair = @(@{ Who = $c.From; Con = $c.To; Direction = 'da' }, @{ Who = $c.To; Con = $c.From; Direction = 'a' })
        foreach ($x in $pair) {
            $p = @($characters | Where-Object Role -eq $x.Who)[0]
            $p.Con = $x.Con; $p.Direction = $x.Direction
            $p.Balloon = "#$($c.Id) $($c.Title)"
            if ($p.Slot -eq 'pc' -and $p.Id -eq $c.Id) { continue }
            $p.Slot = 'parla'; $p.Id = $c.Id; $p.Title = $c.Title; $p.Task = $null; $p.Others = 0
        }
    }

    [pscustomobject]@{ Characters = $characters; Passes = $deliveries }
}

# Le colonne della bacheca a muro: le fasi di una card sulla board, nell'ordine del flusso. La chiave e quella di Get-ChiaveStato
# (config/stati.json); titolo e sigla (al massimo 5 lettere, la bacheca disegna in pixel) sono solo il nome da mostrare.
$script:BoardColumns = @(
    @{ key = 'new'; title = 'Nuove'; abbreviation = 'NEW' }
    @{ key = 'needsClarification'; title = 'Da chiarire'; abbreviation = 'CHIAR' }
    @{ key = 'readyToDevelop'; title = 'Pronte da sviluppare'; abbreviation = 'PRONT' }
    @{ key = 'inDevelopment'; title = 'In sviluppo'; abbreviation = 'DEV' }
    @{ key = 'inReview'; title = 'In revisione'; abbreviation = 'REV' }
    @{ key = 'deployingToTest'; title = 'Deploy in Test'; abbreviation = 'DEPL' }
    @{ key = 'automatedTest'; title = 'Collaudo automatico'; abbreviation = 'COLL' }
    @{ key = 'humanTest'; title = 'Prova in Test'; abbreviation = 'TEST' }
    @{ key = 'readyToMerge'; title = 'Da unire'; abbreviation = 'MERGE' }
    @{ key = 'readyToDeployTest'; title = 'Da deployare in Test'; abbreviation = 'DTEST' }
    @{ key = 'readyToRelease'; title = 'Da rilasciare'; abbreviation = 'REL' }
)

# Chi consegna e chi riceve: avanti se il ricevente sta dopo nel flusso, indietro se sta prima (un rimando), laterale se uno dei due
# non e nel flusso (il mentore): la direzione non si inventa.
function Get-DeliveryDirection([string]$Da, [string]$A, [string[]]$Flow) {
    $i = [array]::IndexOf(@($Flow), $Da); $j = [array]::IndexOf(@($Flow), $A)
    if ($i -lt 0 -or $j -lt 0) { return 'laterale' }
    if ($j -gt $i) { 'avanti' } else { 'indietro' }
}

# La quota come la mostra la pagina. $Quota e il riepilogo che la vista calcola per la sua riga quota (Get-RiepilogoQuota in Decisioni:
# Blocco, Uso, Soglia EFFETTIVA, DaOverride, IgnoraRiserva), piu Letta: il quota.json letto, per sapere di quale finestra e la pausa per il limite: l'ufficio e la vista dicono la stessa cosa perche leggono lo stesso dato.
# La regola del blocco e della soglia sta in Decisioni: qui non si ricalcola, si traduce.
function Get-OfficeQuota($Quota) {
    $b = Get-Field $Quota 'Block'
    $usage = Get-Field $Quota 'Usage'; $threshold = Get-Field $Quota 'Threshold'
    # la soglia alzata dalla vista e la riserva ignorata fino al reset: la pagina li dice, non li deduce
    $raised = [bool](Get-Field $Quota 'DaOverride'); $ignored = [bool](Get-Field $Quota 'IgnoreReserve')
    if ($null -ne $b) {
        $cause = [string](Get-Field $b 'Cause')
        $state = if ($cause -eq 'riserva') { 'riserva' } else { 'limite' }
        $fino = Get-Field $b 'Fino'
        if ($null -ne (Get-Field $b 'Usage')) { $usage = Get-Field $b 'Usage' }
        if ($null -ne (Get-Field $b 'Threshold')) { $threshold = Get-Field $b 'Threshold' }
        # la pausa per il limite: di quale finestra (quota.json, finestraPausa) e quanto e usata. Senza il dato non si inventa: null.
        $window = $null; $windowUsage = $null
        # D60: la soglia delle 5 ore ferma come una pausa della finestra di 5 ore, con l'uso della finestra
        if ($cause -eq 'cinqueOre') { $window = 'cinqueOre'; $windowUsage = Get-Field $b 'Usage' }
        elseif ($state -eq 'limite') {
            $read = Get-Field $Quota 'Read'
            $f = switch ([string](Get-Field $read 'pauseWindow')) { 'five_hour' { 'cinqueOre' } 'seven_day' { 'settimana' } default { $null } }
            if ($f) {
                $window = $f
                $windowUsage = Get-Field (Get-Field $read $(if ($f -eq 'cinqueOre') { 'fiveHour' } else { 'sevenDay' })) 'utilization'
            }
        }
        return [pscustomobject][ordered]@{ state = $state; usage = $usage; threshold = $threshold; fino = $fino; raised = $raised; ignored = $ignored; window = $window; windowUsage = $windowUsage }
    }
    [pscustomobject][ordered]@{ state = $(if ($null -eq $usage) { 'sconosciuta' } else { 'libera' }); usage = $usage; threshold = $threshold; fino = $null; raised = $raised; ignored = $ignored; window = $null; windowUsage = $null }
}

# Una sessione in corso come la mostra la pagina: card (id, titolo, link), task, da quanti minuti e i token usati (se letti).
function ConvertTo-OfficeSession($S) {
    $used = [int64](Get-Field $S 'Token')
    $usedText = $(if ($used -gt 0) { Get-Field $S 'TokenText' } else { $null })
    [pscustomobject][ordered]@{
        id = [int](Get-Field $S 'Id'); title = (Get-Field $S 'Title'); urlCard = (Get-Field $S 'UrlCard')
        task = (Get-Field $S 'Task'); taskTitle = (Get-Field $S 'TaskTitle'); minutes = (Get-Field $S 'Minutes')
        tokenText = $usedText
        usedTokens = $used
    }
}

# La Pasqua dell'anno, nel calendario gregoriano (l'algoritmo anonimo di Meeus/Jones/Butcher): la data cambia ogni anno.
function Get-OfficeEaster([int]$Year) {
    $a = $Year % 19; $b = [math]::Floor($Year / 100); $c = $Year % 100
    $d = [math]::Floor($b / 4); $e = $b % 4; $f = [math]::Floor(($b + 8) / 25); $g = [math]::Floor(($b - $f + 1) / 3)
    $h = (19 * $a + $b - $d - $g + 15) % 30; $i = [math]::Floor($c / 4); $k = $c % 4
    $l = (32 + 2 * $e + 2 * $i - $h - $k) % 7; $m = [math]::Floor(($a + 11 * $h + 22 * $l) / 451)
    $month = [math]::Floor(($h + $l - 7 * $m + 114) / 31); $day = (($h + $l - 7 * $m + 114) % 31) + 1
    [datetime]::new($Year, [int]$month, [int]$day)
}

# La stagione e la festa di un giorno, per il paesaggio fuori dalla finestra e le decorazioni dell'ufficio. Conta il giorno, non l'ora.
#  stagione: quella meteorologica (inverno dicembre-febbraio, primavera marzo-maggio, estate giugno-agosto, autunno settembre-novembre);
#  festa: 'natale' dal 1 dicembre al 15 gennaio, 'pasqua' dalla domenica delle Palme a Pasquetta, altrimenti $null. L'estate non e una
#  festa: le sue decorazioni seguono la stagione.
function Get-OfficeSeason([datetime]$Data) {
    $day = $Data.Date
    $season = switch ($day.Month) { { $_ -in 12, 1, 2 } { 'inverno' } { $_ -in 3, 4, 5 } { 'primavera' } { $_ -in 6, 7, 8 } { 'estate' } default { 'autunno' } }
    $easter = Get-OfficeEaster $day.Year
    $holiday = if ($day.Month -eq 12 -or ($day.Month -eq 1 -and $day.Day -le 15)) { 'natale' }
        elseif ($day -ge $easter.AddDays(-7) -and $day -le $easter.AddDays(1)) { 'pasqua' }
        else { $null }
    [pscustomobject][ordered]@{ season = $season; holiday = $holiday }
}

# Tutto cio che la pagina dell'ufficio mostra come vero, in un oggetto che si scrive in JSON (ufficio.json e l'incorporato nella
# pagina). Funzione pura: non legge disco, rete ne orologio. Gli argomenti sono le stesse righe della vista (Get-ModelloVista):
#  $Ruoli i ruoli con un personaggio; $Flusso l'ordine del flusso (per il verso delle consegne); $InCorso, $Coda, $Agenti (Ruolo, Coda),
#  $Operatore (Fermano, NonFermano), $Stato (stato.json), $Adesso (UTC), $Quota (Blocco, Uso, Soglia), $Smistatore (InGiro, Ultimo,
#  Prossimo; InGiro $null se non si sa), $ErroreAdo (testo; con un errore la coda, le voci per Titolare e la bacheca non si conoscono).
# calendario: la stagione e la festa del giorno (Get-StagioneUfficio), per il paesaggio e le decorazioni.
# Il resto della pagina (la pausa, le chiacchiere) non e dato: non passa di qui e non ha un id di card.
function Get-OfficeModel {
    [CmdletBinding()]
    param(
        [string[]]$Roles, [string[]]$Flow,
        [object[]]$InProgress = @(), [object[]]$Queue = @(), [object[]]$Agents = @(), $Operator = $null,
        [hashtable]$State = @{}, [datetime]$Now, $Quota = $null, $Dispatcher = $null, [string]$AdoError = '',
        [int]$Seconds = 5, [int]$WindowMinutes = 60
    )
    $utcNow = $Now.ToUniversalTime()
    # i personaggi stanno nell'ordine del flusso, poi gli altri ruoli nell'ordine della configurazione
    $order = @(@($Flow | Where-Object { $_ -in $Roles }) + @($Roles | Where-Object { $_ -notin $Flow }))
    $stations = Get-OfficeStations -Roles $order -InProgress $InProgress -Queue $Queue -State $State -Now $utcNow -WindowMinutes $WindowMinutes

    # una persona per sessione: la prima (card piu piccola) e il personaggio del ruolo alla sua scrivania, le altre siedono al tavolo
    # dei portatili (altreSessioni). Stesso dato per tutte, dalla stessa funzione.
    $otherSessions = @()
    $characters = @(foreach ($r in $order) {
        $my = @($InProgress | Where-Object { [string](Get-Field $_ 'Role') -eq $r } | Sort-Object { [int](Get-Field $_ 'Id') })
        $session = $null
        if ($my.Count -gt 0) {
            $session = ConvertTo-OfficeSession $my[0]
            $session | Add-Member -NotePropertyName others -NotePropertyValue ($my.Count - 1)
            foreach ($s in @($my | Select-Object -Skip 1)) {
                $other = ConvertTo-OfficeSession $s
                $other | Add-Member -NotePropertyName role -NotePropertyValue $r
                $otherSessions += $other
            }
        }
        $agent = $Agents | Where-Object { [string](Get-Field $_ 'Role') -eq $r } | Select-Object -First 1
        $holds = @(if ($agent) { @(Get-Field $agent 'Queue') | Where-Object { $null -ne $_ } })
        [pscustomobject][ordered]@{
            role = $r; session = $session; totalQueue = $holds.Count
            queue = @($holds | ForEach-Object { [pscustomobject][ordered]@{ id = [int](Get-Field $_ 'Id'); title = (Get-Field $_ 'Title'); urlCard = (Get-Field $_ 'UrlCard') } })
        }
    })

    $deliveries = @(foreach ($c in @($stations.Passes)) {
        $line = (@($InProgress) + @($Queue) | Where-Object { $null -ne $_ -and [int](Get-Field $_ 'Id') -eq $c.Id } | Select-Object -First 1)
        [pscustomobject][ordered]@{
            id = $c.Id; title = $c.Title; urlCard = (Get-Field $line 'UrlCard'); from = $c.From; to = $c.To; direction = (Get-DeliveryDirection $c.From $c.To $Flow)
        }
    })

    $stopped = @(if ($Operator) { @(Get-Field $Operator 'Stop') | Where-Object { $null -ne $_ } | ForEach-Object { [int](Get-Field $_ 'Id') } })
    $entries = @(if ($Operator) { (@(Get-Field $Operator 'Stop') + @(Get-Field $Operator 'NotStop')) | Where-Object { $null -ne $_ } })
    $forYouToDo = @(foreach ($v in $entries) {
        [pscustomobject][ordered]@{
            id = [int](Get-Field $v 'Id'); title = (Get-Field $v 'Title'); urlCard = (Get-Field $v 'UrlCard')
            verb = (Get-Field $v 'Verb'); text = (Get-Field $v 'Text'); stops = ([int](Get-Field $v 'Id') -in $stopped)
        }
    })

    # la fila alla porta di Titolare: chi ha lavorato per ultimo una card FERMA su di lui (la vista le separa: Operatore.Fermano), se
    # non ha una sessione e non e gia in fila. Una card che aspetta Titolare senza fermare il flusso (rilascio, prova in Test) non mette
    # nessuno in fila: il lavoro di quel ruolo e finito, non e in attesa. Le voci restano tutte in daFareTu (i fogli sulla scrivania).
    $withSession = @($InProgress | ForEach-Object { [string](Get-Field $_ 'Role') })
    $lineup = @(); $inLineup = @{}
    foreach ($v in @($forYouToDo | Where-Object stops | Sort-Object id)) {
        $last = [string](Get-Field (Get-Field $State "$($v.id)") 'lastRole')
        if ($last -eq '' -or $last -notin $order -or $last -in $withSession -or $inLineup.ContainsKey($last)) { continue }
        $inLineup[$last] = $true
        $lineup += [pscustomobject][ordered]@{ role = $last; id = $v.id }
    }

    # la bacheca: le card per colonna, ognuna una volta (le sessioni e la coda sono insiemi disgiunti in Get-ModelloVista). Senza la
    # lettura di Azure DevOps un conteggio sarebbe parziale, quindi non c'e.
    $board = $null
    if (-not $AdoError) {
        $all = @(@($InProgress) + @($Queue) | Where-Object { $null -ne $_ })
        $board = @(foreach ($column in $script:BoardColumns) {
            [pscustomobject][ordered]@{
                key = $column.key; title = $column.title; abbreviation = $column.abbreviation
                count = @($all | Where-Object { [string](Get-Field $_ 'Key') -eq $column.key }).Count
            }
        })
    }

    [pscustomobject][ordered]@{
        generated = $utcNow.ToString('o'); seconds = $Seconds; example = $false; adoError = $AdoError
        characters = $characters; otherSessions = @($otherSessions); deliveries = $deliveries; forYouToDo = @($(if ($AdoError) { @() } else { $forYouToDo })); lineup = @($(if ($AdoError) { @() } else { $lineup }))
        board = $board; quota = (Get-OfficeQuota $Quota); calendar = (Get-OfficeSeason $Now.ToLocalTime())
        dispatcher = [pscustomobject][ordered]@{
            inCycle = (Get-Field $Dispatcher 'InCycle'); lastCycle = (Get-Field $Dispatcher 'Last'); nextCycle = (Get-Field $Dispatcher 'Next')
        }
    }
}

Export-ModuleMember -Function Get-OfficeStations, Get-OfficeModel, Get-OfficeSeason, Get-OfficeEaster
