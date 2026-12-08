#requires -Version 7
# I dati inventati per la pagina d'esempio dell'ufficio: scene che mostrano tutti i comportamenti senza bisogno di sessioni vere.
# Passano da Get-ModelloUfficio come i dati veri: se la forma del dato cambia, cambia anche l'esempio, e un test lo vede.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'VistaUfficio.psm1') -Global

function Get-OfficeExample {
    [CmdletBinding()]
    param([datetime]$Now = [datetime]::UtcNow)
    $now = $Now.ToUniversalTime()
    $roles = 'responsabile', 'dev', 'collaudatore', 'reviewer', 'mentore'
    $flow = Get-FlowRoles
    $titles = @{
        1031 = 'Allarmi sulle soglie di potenza'; 1033 = "Correggere l'arrotondamento dell'IVA"; 1040 = 'Importare le stime di costo'
        1041 = 'Filtro per periodo nei report'; 1042 = 'Pannello consumi per edificio'; 1044 = 'Export dei report in PDF'; 1046 = 'Login con SSO'
        1050 = 'Migrare la tabella delle letture'; 1052 = 'Notifiche push'; 1051 = 'Scegliere il formato delle esportazioni'
        1055 = 'Anagrafica fornitori'; 1057 = 'Calcolo degli incentivi'; 1060 = 'Storico delle fatture'; 1061 = 'Pagina di benvenuto'; 1062 = 'Mappa degli impianti'
        1063 = 'Ricerca globale'; 1064 = 'Log delle modifiche'; 1036 = 'Notifiche via mail'; 1047 = 'Filtro per cliente'; 1048 = 'Esportazione CSV'
        1049 = 'Tema scuro'; 1053 = 'Ordinamento delle colonne'; 1054 = 'Ricerca per codice'; 1058 = 'Controllo dei duplicati'; 1059 = 'Stampa del riepilogo'
    }
    function Line([int]$Id, $Role, [string]$Key) { [pscustomobject]@{ Id = $Id; Role = $Role; Title = $titles[$Id]; Key = $Key; UrlCard = "https://esempio.invalid/card/$Id" } }
    function Alive([int]$Id, [string]$Role, [string]$Key, $Task, [int]$Minutes, [string]$TokenText) {
        [pscustomobject]@{ Id = $Id; Role = $Role; Title = $titles[$Id]; Key = $Key; UrlCard = "https://esempio.invalid/card/$Id"; Task = $Task
            TaskTitle = $(if ($Task) { 'Scrivere i test del caricamento' } else { $null }); Minutes = $Minutes; Token = $(if ($TokenText) { 48200 } else { 0 }); TokenText = $TokenText }
    }
    function Entry([int]$Id, [string]$Verb, [string]$Text) { [pscustomobject]@{ Id = $Id; Title = $titles[$Id]; UrlCard = "https://esempio.invalid/card/$Id"; Verb = $Verb; Text = $Text } }
    function Finished([string]$Role, [int]$MinutesAgo) { @{ lastRole = $Role; lastSession = @{ $Role = @{ id = "sid-$Role"; end = $now.AddMinutes(-$MinutesAgo).ToString('o') } } } }
    function Code([hashtable]$ByRole) { @($ByRole.Keys | ForEach-Object { [pscustomobject]@{ Role = $_; Queue = @($ByRole[$_]) } }) }
    function Model([object[]]$InProgress, [object[]]$Queue, [object[]]$Agents, $Operator, $State, $Quota, $Dispatcher, [string]$Failure = '') {
        $m = Get-OfficeModel -Roles $roles -Flow $flow -InProgress $InProgress -Queue $Queue -Agents $Agents -Operator $Operator -State $State -Now $now `
            -Quota $Quota -Dispatcher $Dispatcher -AdoError $Failure -Seconds 5
        $m.example = $true
        $m
    }
    $free = @{ Block = $null; Usage = 0.42; Threshold = 0.9 }
    $stops = @{ InCycle = $false; Last = '2026-11-24 14:05:11'; Next = '2026-11-24 14:10' }
    $inCycle = @{ InCycle = $true; Last = '2026-11-24 14:05:11'; Next = '2026-11-24 14:10' }
    $none = [pscustomobject]@{ Stop = @(); NotStop = @() }

    # code e card per la bacheca, uguali in piu scene
    $reviewerQueue = @((Line 1040 'reviewer' 'inReview'), (Line 1041 'reviewer' 'inReview'), (Line 1044 'reviewer' 'inReview'), (Line 1046 'reviewer' 'inReview'))
    $devQueue = @((Line 1050 'dev' 'readyToDevelop'), (Line 1052 'dev' 'readyToDevelop'))
    $others = @((Line 1060 'collaudatore' 'automatedTest'), (Line 1061 $null 'new'), (Line 1062 $null 'new'), (Line 1063 $null 'readyToMerge'), (Line 1064 $null 'deployingToTest'))

    # 1: nessuna sessione: una consegna in avanti, un rimando indietro, la fila alla porta di Titolare
    $entries1 = [pscustomobject]@{ Stop = @(Entry 1051 'Rispondi' 'serve il formato scelto') ; NotStop = @((Entry 1055 'Prova in Test' 'tocca a te provarla'), (Entry 1057 'Rilascia' 'pronta per la produzione')) }
    $queue1 = @($reviewerQueue) + @($devQueue) + @($others) + @((Line 1033 'responsabile' 'needsClarification'), (Line 1051 $null 'needsClarification'), (Line 1055 $null 'humanTest'), (Line 1057 $null 'readyToRelease'))
    $state1 = @{ '1040' = (Finished 'dev' 4); '1033' = (Finished 'collaudatore' 3); '1051' = @{ lastRole = 'mentore' } }
    $agents1 = Code @{ reviewer = $reviewerQueue; dev = $devQueue; responsabile = @(Line 1033 'responsabile' 'needsClarification'); collaudatore = @(Line 1060 'collaudatore' 'automatedTest') }
    $s1 = Model @() $queue1 $agents1 $entries1 $state1 $free $stops

    # 2: due sessioni al lavoro e tre agenti fermi; lo smistatore sta facendo il giro
    # piu sessioni dello stesso ruolo: la prima siede alla scrivania del ruolo, le altre al tavolo dei portatili
    $alive = @((Alive 1042 'dev' 'inDevelopment' 7 14 '48.2k token'), (Alive 1047 'dev' 'inDevelopment' $null 6 $null), (Alive 1048 'dev' 'inDevelopment' $null 2 $null),
        (Alive 1031 'collaudatore' 'automatedTest' $null 3 $null), (Alive 1036 'collaudatore' 'automatedTest' $null 9 $null))
    $queue2 = @($reviewerQueue) + @($devQueue) + @($others | Where-Object Id -ne 1060)
    $s2 = Model $alive $queue2 (Code @{ reviewer = $reviewerQueue; dev = $devQueue }) $none @{} $free $inCycle

    # 2b: tante sessioni: il tavolo dei portatili si riempie e chi non trova posto lavora nell'open space, oltre la porta
    # (ruoli mescolati: al tavolo dev e reviewer, nell'open space reviewer e collaudatore; i posti vanno nell'ordine del flusso e per card)
    $many = @($alive) + @((Alive 1049 'dev' 'inDevelopment' $null 1 $null), (Alive 1054 'reviewer' 'inReview' $null 5 $null),
        (Alive 1058 'reviewer' 'inReview' $null 8 $null), (Alive 1059 'reviewer' 'inReview' $null 3 $null))
    $s2b = Model $many $queue2 (Code @{ reviewer = $reviewerQueue; dev = $devQueue }) $none @{} $free $inCycle

    # 3: la riserva settimanale e oltre la soglia: lo smistatore dorme, a tutta scena
    $block = @{ Type = 'quota'; Cause = 'riserva'; Fino = $now.AddDays(2).ToString('o'); Usage = 0.93; Threshold = 0.9 }
    $s3 = Model @() ($reviewerQueue + $devQueue + $others) (Code @{ reviewer = $reviewerQueue; dev = $devQueue; collaudatore = @(Line 1060 'collaudatore' 'automatedTest') }) $none @{} @{ Block = $block; Usage = 0.93; Threshold = 0.9 } $stops

    # 4: Azure DevOps non risponde: restano le sessioni in corso
    $s4 = Model @(Alive 1042 'dev' 'inDevelopment' $null 22 '12.0k token') @() @() $none @{} $free $stops 'timeout dopo 30 secondi'

    @{
        example = $true
        scenarios = @(
            @{ name = 'Consegna, rimando e fila alla porta (nessuna sessione)'; model = $s1; stoppedForMinutes = 0 }
            @{ name = 'Giornata di lavoro con lo smistatore in giro'; model = $s2; stoppedForMinutes = 0 }
            @{ name = 'Tante sessioni: tavolo dei portatili pieno e open space'; model = $s2b; stoppedForMinutes = 0 }
            @{ name = 'Pausa: riserva settimanale oltre la soglia'; model = $s3; stoppedForMinutes = 0 }
            @{ name = 'Azure DevOps non risponde'; model = $s4; stoppedForMinutes = 0 }
            @{ name = 'Dati fermi da 7 minuti (simulato)'; model = $s2; stoppedForMinutes = 7 }
        )
    }
}

Export-ModuleMember -Function Get-OfficeExample
