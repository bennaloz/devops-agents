# Get-ModelloUfficio: tutto cio che la pagina dell'ufficio mostra come vero (id di card, code, conteggi, stati). E l'unica parte che
# puo mentire a chi guarda, quindi e quella provata; il movimento di contorno (la pausa, le chiacchiere) non porta dati e non si prova qui.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/VistaUfficio.psm1') -Force
    $script:Roles = 'responsabile', 'dev', 'collaudatore', 'reviewer', 'mentore'
    $script:Flow = 'responsabile', 'dev', 'reviewer', 'collaudatore'
    $script:Now = [datetime]::Parse('2026-11-24T10:00:00Z', $null, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $script:Ten = $script:Now.AddMinutes(-10).ToString('o')

    function New-History([string]$Last, [string]$End = $null) {
        $s = @{ lastRole = $Last; lastSession = @{} }
        if ($End) { $s.lastSession[$Last] = @{ id = 'sid'; end = $End } }
        $s
    }
    # una riga della coda (card che aspetta un ruolo) e una sessione in corso, come le dà Get-ModelloVista
    function Line([int]$Id, $Role, [string]$Key = 'inDevelopment') {
        [pscustomobject]@{ Id = $Id; Role = $Role; Title = "Card $Id"; Key = $Key; UrlCard = "https://ado/$Id" }
    }
    function Alive([int]$Id, [string]$Role, [string]$Key = 'inDevelopment') {
        [pscustomobject]@{ Id = $Id; Role = $Role; Title = "Card $Id"; Task = 7; TaskTitle = 'Il task'; Minutes = 12; Token = 34500; TokenText = '34.5k token'; UrlCard = "https://ado/$Id"; Key = $Key }
    }
    function Entry([int]$Id, [string]$Verb = 'Sblocca') {
        [pscustomobject]@{ Id = $Id; Title = "Card $Id"; UrlCard = "https://ado/$Id"; Verb = $Verb; Text = 'serve una risposta' }
    }
    function Model {
        param([object[]]$InProgress = @(), [object[]]$Queue = @(), [object[]]$Agents = @(), $Operator = $null, $State = @{}, $Quota = $null, $Dispatcher = $null, [string]$AdoError = '')
        if ($null -eq $Operator) { $Operator = [pscustomobject]@{ Stop = @(); NotStop = @() } }
        if ($null -eq $Quota) { $Quota = @{ Block = $null; Usage = $null; Threshold = $null } }
        if ($null -eq $Dispatcher) { $Dispatcher = @{ InCycle = $false; Last = '2026-11-24 10:00:00'; Next = 'tra 3 minuti' } }
        Get-OfficeModel -Roles $script:Roles -Flow $script:Flow -InProgress $InProgress -Queue $Queue -Agents $Agents -Operator $Operator `
            -State $State -Now $script:Now -Quota $Quota -Dispatcher $Dispatcher -AdoError $AdoError -Seconds 5
    }
    function Person($M, [string]$Role) { @($M.characters | Where-Object role -eq $Role)[0] }
}

Describe 'Get-FlowRoles' {
    It 'e l ordine del flusso: chi prende la card per primo e chi per ultimo, senza mentore e supervisore' {
        (Get-FlowRoles) -join ',' | Should -Be 'responsabile,dev,reviewer,collaudatore'
    }
}

Describe 'Get-OfficeModel' {
    It 'e serializzabile in JSON e porta l ora del dato in UTC' {
        $m = Model
        $m.generated | Should -Be '2026-11-24T10:00:00.0000000Z'
        { $m | ConvertTo-Json -Depth 8 -Compress } | Should -Not -Throw
    }

    It 'un personaggio per ruolo, nell ordine del flusso e poi gli altri ruoli' {
        (Model).characters.role -join ',' | Should -Be 'responsabile,dev,reviewer,collaudatore,mentore'
    }

    It 'chi ha una sessione ha la sessione con id, task, durata, token e link; gli altri hanno sessione nulla' {
        $m = Model -InProgress @(Alive 5 'dev')
        $s = (Person $m 'dev').session
        $s.id | Should -Be 5
        $s.task | Should -Be 7
        $s.taskTitle | Should -Be 'Il task'
        $s.minutes | Should -Be 12
        $s.usedTokens | Should -Be 34500
        $s.urlCard | Should -Be 'https://ado/5'
        $s.others | Should -Be 0
        (Person $m 'reviewer').session | Should -BeNullOrEmpty
    }

    It 'con due sessioni dello stesso ruolo siede sulla card piu piccola e conta le altre' {
        $s = (Person (Model -InProgress @((Alive 9 'dev'), (Alive 5 'dev'))) 'dev').session
        $s.id | Should -Be 5
        $s.others | Should -Be 1
    }

    It 'le sessioni oltre la prima di un ruolo sono in otherSessions, con ruolo, id, titolo, link, task, minuti e token: una persona per sessione' {
        $m = Model -InProgress @((Alive 9 'dev'), (Alive 5 'dev'), (Alive 12 'dev'), (Alive 7 'collaudatore' 'automatedTest'), (Alive 3 'collaudatore' 'automatedTest'))
        (Person $m 'dev').session.id | Should -Be 5
        @($m.otherSessions).Count | Should -Be 3
        ($m.otherSessions | ForEach-Object { "$($_.role):$($_.id)" }) -join ',' | Should -Be 'dev:9,dev:12,collaudatore:7'
        $s = $m.otherSessions[0]
        $s.title | Should -Be 'Card 9'
        $s.urlCard | Should -Be 'https://ado/9'
        $s.task | Should -Be 7
        $s.minutes | Should -Be 12
        $s.usedTokens | Should -Be 34500
    }

    It 'senza sessioni in piu otherSessions e vuoto' {
        @((Model -InProgress @(Alive 5 'dev')).otherSessions).Count | Should -Be 0
    }

    It 'la pila sulla scrivania e la coda vera del ruolo: tante card quante ne ha Agenti, con id e titolo' {
        $agents = @([pscustomobject]@{ Role = 'reviewer'; Queue = @((Line 11 'reviewer' 'inReview'), (Line 12 'reviewer' 'inReview'), (Line 13 'reviewer' 'inReview')) })
        $m = Model -Agents $agents
        $r = Person $m 'reviewer'
        $r.totalQueue | Should -Be 3
        @($r.queue).Count | Should -Be 3
        $r.queue[0].id | Should -Be 11
        $r.queue[0].title | Should -Be 'Card 11'
        (Person $m 'dev').totalQueue | Should -Be 0
    }

    It 'una consegna in avanti nel flusso (dev -> reviewer) ha verso avanti' {
        $m = Model -Queue @(Line 20 'reviewer' 'inReview') -State @{ '20' = (New-History 'dev' $script:Ten) }
        @($m.deliveries).Count | Should -Be 1
        $m.deliveries[0].id | Should -Be 20
        $m.deliveries[0].from | Should -Be 'dev'
        $m.deliveries[0].to | Should -Be 'reviewer'
        $m.deliveries[0].direction | Should -Be 'avanti'
        $m.deliveries[0].urlCard | Should -Be 'https://ado/20'
    }

    It 'un rimando indietro (reviewer -> dev) ha verso indietro' {
        $m = Model -Queue @(Line 21 'dev') -State @{ '21' = (New-History 'reviewer' $script:Ten) }
        $m.deliveries[0].direction | Should -Be 'indietro'
    }

    It 'un passaggio con un ruolo fuori dal flusso (il mentore) ha verso laterale: la direzione non si inventa' {
        $m = Model -Queue @(Line 22 'mentore') -State @{ '22' = (New-History 'dev' $script:Ten) }
        $m.deliveries[0].direction | Should -Be 'laterale'
    }

    It 'senza passaggi la lista delle consegne e vuota' {
        @((Model).deliveries).Count | Should -Be 0
    }

    It 'la voce di Da fare tu porta id, titolo, verbo, testo e link; il conteggio e quello vero' {
        $op = [pscustomobject]@{ Stop = @(Entry 30); NotStop = @((Entry 31 'Prova in Test'), (Entry 32 'Rilascia')) }
        $m = Model -Operator $op
        @($m.forYouToDo).Count | Should -Be 3
        $m.forYouToDo[0].id | Should -Be 30
        $m.forYouToDo[0].verb | Should -Be 'Sblocca'
        $m.forYouToDo[0].stops | Should -BeTrue
        $m.forYouToDo[1].stops | Should -BeFalse
        $m.forYouToDo[0].urlCard | Should -Be 'https://ado/30'
    }

    It 'fa la fila alla porta chi ha lavorato per ultimo una card che aspetta Titolare e non ha una sessione' {
        $op = [pscustomobject]@{ Stop = @(Entry 30); NotStop = @() }
        $m = Model -Operator $op -State @{ '30' = (New-History 'dev') }
        @($m.lineup).Count | Should -Be 1
        $m.lineup[0].role | Should -Be 'dev'
        $m.lineup[0].id | Should -Be 30
    }

    It 'non fa la fila chi ha una sessione in corso, un ruolo fuori elenco o una card senza storia' {
        $op = [pscustomobject]@{ Stop = @((Entry 30), (Entry 31), (Entry 32)); NotStop = @() }
        $state = @{ '30' = (New-History 'dev'); '31' = (New-History 'supervisore') }
        $m = Model -Operator $op -State $state -InProgress @(Alive 99 'dev')
        @($m.lineup).Count | Should -Be 0
    }

    It 'non fa la fila chi ha lavorato per ultimo una card che aspetta Titolare senza essere ferma (rilascio, prova in Test): non e in attesa' {
        $op = [pscustomobject]@{ Stop = @(); NotStop = @((Entry 50 'Rilascia'), (Entry 51 'Prova in Test')) }
        $m = Model -Operator $op -State @{ '50' = (New-History 'reviewer'); '51' = (New-History 'collaudatore') }
        @($m.lineup).Count | Should -Be 0
        @($m.forYouToDo).Count | Should -Be 2   # le voci per Titolare restano tutte
    }

    It 'ogni ruolo fa la fila una volta sola, sulla card piu piccola' {
        $op = [pscustomobject]@{ Stop = @((Entry 41), (Entry 40)); NotStop = @() }
        $m = Model -Operator $op -State @{ '40' = (New-History 'dev'); '41' = (New-History 'dev') }
        @($m.lineup).Count | Should -Be 1
        $m.lineup[0].id | Should -Be 40
    }

    It 'la bacheca conta le card per colonna: sessioni e coda, ognuna una volta' {
        $m = Model -InProgress @(Alive 1 'dev' 'inDevelopment') -Queue @((Line 2 'dev' 'inDevelopment'), (Line 3 'reviewer' 'inReview'), (Line 4 $null 'readyToRelease'))
        ($m.board | Where-Object key -eq 'inDevelopment').count | Should -Be 2
        ($m.board | Where-Object key -eq 'inReview').count | Should -Be 1
        ($m.board | Where-Object key -eq 'readyToRelease').count | Should -Be 1
        ($m.board | Where-Object key -eq 'readyToDevelop').count | Should -Be 0
    }

    It 'ogni colonna della bacheca ha chiave, titolo e una sigla corta' {
        foreach ($c in (Model).board) {
            $c.key | Should -Not -BeNullOrEmpty
            $c.title | Should -Not -BeNullOrEmpty
            $c.abbreviation.Length | Should -BeLessOrEqual 5
        }
    }

    It 'se Azure DevOps non risponde la bacheca non ha numeri (un conteggio parziale sarebbe falso) e l errore e scritto' {
        $m = Model -InProgress @(Alive 1 'dev') -AdoError 'timeout'
        $m.board | Should -BeNullOrEmpty
        $m.adoError | Should -Be 'timeout'
        @($m.forYouToDo).Count | Should -Be 0
    }

    It 'la quota oltre la riserva e riserva, con uso, soglia e fino a quando' {
        $b = @{ Type = 'quota'; Cause = 'riserva'; Fino = '2026-11-27T08:00:00.0000000Z'; Usage = 0.91; Threshold = 0.9 }
        $q = (Model -Quota @{ Block = $b; Usage = 0.91; Threshold = 0.9 }).quota
        $q.state | Should -Be 'riserva'
        $q.usage | Should -Be 0.91
        $q.threshold | Should -Be 0.9
        $q.fino | Should -Be '2026-11-27T08:00:00.0000000Z'
    }

    It 'la pausa per il limite dice di quale finestra (5 ore o settimana) e quanto e usata, dal quota.json letto' {
        $b = @{ Type = 'quota'; Cause = 'limite'; Fino = '2026-11-26T02:05:00.0000000Z'; Usage = 0.27 }
        $read = @{ pauseWindow = 'five_hour'; fiveHour = @{ utilization = 1.0 }; sevenDay = @{ utilization = 0.27 } }
        $q = (Model -Quota @{ Block = $b; Usage = 0.27; Threshold = 0.85; Read = $read }).quota
        $q.state | Should -Be 'limite'
        $q.window | Should -Be 'cinqueOre'
        $q.windowUsage | Should -Be 1.0
        $read.pauseWindow = 'seven_day'
        $q2 = (Model -Quota @{ Block = $b; Usage = 0.27; Threshold = 0.85; Read = $read }).quota
        $q2.window | Should -Be 'settimana'
        $q2.windowUsage | Should -Be 0.27
    }

    It 'la pausa per il limite senza finestra nota non ne inventa una' {
        $b = @{ Type = 'quota'; Cause = 'limite'; Fino = '2026-11-26T02:05:00.0000000Z'; Usage = 0.27 }
        $q = (Model -Quota @{ Block = $b; Usage = 0.27; Threshold = 0.85 }).quota
        $q.window | Should -BeNullOrEmpty
        $q.windowUsage | Should -BeNullOrEmpty
    }

    It 'la pausa per il limite di token e limite' {
        $b = @{ Type = 'quota'; Cause = 'limite'; Fino = '2026-11-24T12:00:00.0000000Z'; Usage = 0.4 }
        (Model -Quota @{ Block = $b; Usage = 0.4; Threshold = 0.9 }).quota.state | Should -Be 'limite'
    }

    It 'senza blocco la quota e libera se l uso si conosce, sconosciuta se no' {
        (Model -Quota @{ Block = $null; Usage = 0.3; Threshold = 0.9 }).quota.state | Should -Be 'libera'
        (Model -Quota @{ Block = $null; Usage = $null; Threshold = 0.9 }).quota.state | Should -Be 'sconosciuta'
    }

    It 'con la soglia alzata dalla vista la quota e libera anche sopra la soglia di config: si legge la soglia effettiva, non quella del file' {
        $q = (Model -Quota @{ Block = $null; Usage = 0.78; Threshold = 0.95; DaOverride = $true; IgnoreReserve = $false }).quota
        $q.state | Should -Be 'libera'
        $q.threshold | Should -Be 0.95
        $q.raised | Should -BeTrue
        $q.ignored | Should -BeFalse
    }

    It 'con la riserva ignorata fino al reset lo dice' {
        $q = (Model -Quota @{ Block = $null; Usage = 0.99; Threshold = 0.9; DaOverride = $false; IgnoreReserve = $true }).quota
        $q.state | Should -Be 'libera'
        $q.ignored | Should -BeTrue
    }

    It 'senza override ne ignora la quota non e alzata ne ignorata' {
        $q = (Model -Quota @{ Block = $null; Usage = 0.3; Threshold = 0.9 }).quota
        $q.raised | Should -BeFalse
        $q.ignored | Should -BeFalse
    }

    It 'lo smistatore porta se gira, l ultimo e il prossimo giro; se non si sa se gira resta nullo' {
        $m = Model -Dispatcher @{ InCycle = $true; Last = 'adesso'; Next = 'ora' }
        $m.dispatcher.inCycle | Should -BeTrue
        $m.dispatcher.lastCycle | Should -Be 'adesso'
        (Model -Dispatcher @{ InCycle = $null; Last = 'x'; Next = 'y' }).dispatcher.inCycle | Should -BeNullOrEmpty
    }
}

# Il paesaggio fuori dalla finestra e le decorazioni seguono il calendario: e un dato (lo si vede e puo essere sbagliato), quindi si prova.
Describe 'Get-OfficeSeason' {
    BeforeAll { function G([string]$Data) { Get-OfficeSeason -Data ([datetime]::ParseExact($Data, 'yyyy-MM-dd', $null)) } }

    It 'la stagione e quella meteorologica: dicembre-febbraio inverno, marzo-maggio primavera, giugno-agosto estate, settembre-novembre autunno' -ForEach @(
        @{ D = '2026-12-01'; S = 'inverno' }, @{ D = '2027-02-28'; S = 'inverno' }, @{ D = '2027-03-01'; S = 'primavera' }, @{ D = '2027-05-31'; S = 'primavera' }
        @{ D = '2027-06-01'; S = 'estate' }, @{ D = '2027-08-31'; S = 'estate' }, @{ D = '2027-09-01'; S = 'autunno' }, @{ D = '2026-11-30'; S = 'autunno' }
    ) {
        (G $D).season | Should -Be $S
    }

    It 'Natale va dal 1 dicembre al 15 gennaio compresi' -ForEach @(
        @{ D = '2026-11-30'; F = $null }, @{ D = '2026-12-01'; F = 'natale' }, @{ D = '2026-12-25'; F = 'natale' }, @{ D = '2027-01-15'; F = 'natale' }, @{ D = '2027-01-16'; F = $null }
    ) {
        (G $D).holiday | Should -Be $F
    }

    It 'la Pasqua e quella del calendario gregoriano' -ForEach @(
        @{ A = 2008; P = '2008-03-23' }, @{ A = 2024; P = '2024-03-31' }, @{ A = 2025; P = '2025-04-20' }, @{ A = 2026; P = '2026-04-05' }
        @{ A = 2027; P = '2027-03-28' }, @{ A = 2038; P = '2038-04-25' }, @{ A = 2285; P = '2285-03-22' }
    ) {
        (Get-OfficeEaster -Year $A).ToString('yyyy-MM-dd') | Should -Be $P
    }

    It 'la festa di Pasqua va dalla domenica delle Palme a Pasquetta compresi' -ForEach @(
        @{ D = '2027-03-20'; F = $null }, @{ D = '2027-03-21'; F = 'pasqua' }, @{ D = '2027-03-28'; F = 'pasqua' }, @{ D = '2027-03-29'; F = 'pasqua' }, @{ D = '2027-03-30'; F = $null }
    ) {
        (G $D).holiday | Should -Be $F
    }

    It 'conta il giorno e non l ora: l ultimo minuto del 15 gennaio e ancora Natale' {
        (Get-OfficeSeason -Data ([datetime]'2027-01-15T23:59:00')).holiday | Should -Be 'natale'
    }

    It 'il modello porta stagione e festa del giorno di Adesso, in ora locale' {
        $m = Model
        $expected = Get-OfficeSeason -Data $script:Now.ToLocalTime()
        $m.calendar.season | Should -Be $expected.season
        $m.calendar.season | Should -Be 'autunno'
        $m.calendar.holiday | Should -BeNullOrEmpty
    }
}
