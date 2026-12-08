BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/VistaUfficio.psm1') -Force
    $script:Roles = 'responsabile', 'dev', 'reviewer', 'collaudatore', 'mentore'
    $script:Now = [datetime]::Parse('2026-11-24T10:00:00Z', $null, [Globalization.DateTimeStyles]::AdjustToUniversal)
    # una riga di Get-SessioniVista (sessione seduta su una card) e una riga della coda (card che aspetta un ruolo)
    function Session([int]$Id, [string]$Role, [string]$Title = "Card $Id", $Task = $null) {
        [pscustomobject]@{ Id = $Id; Role = $Role; Title = $Title; Task = $Task; TaskTitle = $null }
    }
    function Hold([int]$Id, [string]$Role, [string]$Title = "Card $Id") {
        [pscustomobject]@{ Id = $Id; Role = $Role; Title = $Title }
    }
    # la storia di una card nello stato: chi ha lavorato per ultimo e, se la sua sessione e finita, quando
    function New-History([string]$Last, [string]$End = $null) {
        $s = @{ lastRole = $Last; lastSession = @{} }
        if ($End) { $s.lastSession[$Last] = @{ id = 'sid'; end = $End } }
        $s
    }
    function Outcome([object[]]$InProgress = @(), [object[]]$Queue = @(), $State = @{}, [int]$Window = 60) {
        Get-OfficeStations -Roles $script:Roles -InProgress $InProgress -Queue $Queue -State $State -Now $script:Now -WindowMinutes $Window
    }
    function Character($Outcome, [string]$Role) { @($Outcome.Characters | Where-Object Role -eq $Role)[0] }
    $script:Ten = $script:Now.AddMinutes(-10).ToString('o')
}

Describe 'Get-OfficeStations' {
    It 'senza sessioni ne code ogni personaggio sta alla macchinetta del caffe e non ci sono consegne' {
        $e = Outcome
        @($e.Characters).Count | Should -Be 5
        foreach ($p in $e.Characters) { $p.Slot | Should -Be 'caffe' }
        @($e.Passes).Count | Should -Be 0
    }

    It 'chi ha una sessione sta al PC, con l id e il titolo della card e il task' {
        $e = Outcome -InProgress @(Session 5 'dev' 'Importare le stime' 34)
        $d = Character $e 'dev'
        $d.Slot | Should -Be 'pc'
        $d.Id | Should -Be 5
        $d.Title | Should -Be 'Importare le stime'
        $d.Task | Should -Be 34
        $d.Others | Should -Be 0
        (Character $e 'reviewer').Slot | Should -Be 'caffe'
    }

    It 'con due sessioni dello stesso ruolo siede alla card piu piccola e conta le altre' {
        $e = Outcome -InProgress @((Session 9 'dev'), (Session 5 'dev'))
        $d = Character $e 'dev'
        $d.Id | Should -Be 5
        $d.Others | Should -Be 1
    }

    It 'un ruolo fuori dall elenco (supervisore) non ha un personaggio e non entra nelle consegne' {
        $e = Outcome -InProgress @(Session 7 'supervisore') -Queue @(Hold 7 'dev') -State @{ '7' = (New-History 'supervisore' $script:Ten) }
        @($e.Characters).Count | Should -Be 5
        @($e.Passes).Count | Should -Be 0
    }

    It 'dev consegna a reviewer: i due si avvicinano e parlano della card, e la consegna compare nell elenco' {
        $e = Outcome -Queue @(Hold 12 'reviewer' 'Esportare il PDF') -State @{ '12' = (New-History 'dev' $script:Ten) }
        $d = Character $e 'dev'; $r = Character $e 'reviewer'
        $d.Slot | Should -Be 'parla'; $d.Con | Should -Be 'reviewer'; $d.Id | Should -Be 12
        $r.Slot | Should -Be 'parla'; $r.Con | Should -Be 'dev'; $r.Id | Should -Be 12
        $r.Balloon | Should -Be '#12 Esportare il PDF'
        $d.Direction | Should -Be 'da'
        $r.Direction | Should -Be 'a'
        @($e.Passes).Count | Should -Be 1
        $e.Passes[0].From | Should -Be 'dev'
        $e.Passes[0].To | Should -Be 'reviewer'
        $e.Passes[0].Id | Should -Be 12
    }

    It 'reviewer rimanda a dev che ha gia la card in sessione: dev resta al PC e reviewer gli va a parlare' {
        $e = Outcome -InProgress @(Session 12 'dev') -State @{ '12' = (New-History 'reviewer' $script:Ten) }
        $d = Character $e 'dev'; $r = Character $e 'reviewer'
        $d.Slot | Should -Be 'pc'; $d.Id | Should -Be 12; $d.Con | Should -Be 'reviewer'
        $r.Slot | Should -Be 'parla'; $r.Con | Should -Be 'dev'
    }

    It 'una consegna finita prima della finestra non fa parlare nessuno' {
        $old = $script:Now.AddMinutes(-90).ToString('o')
        $e = Outcome -Queue @(Hold 12 'reviewer') -State @{ '12' = (New-History 'dev' $old) }
        @($e.Passes).Count | Should -Be 0
        (Character $e 'dev').Slot | Should -Be 'caffe'
        (Character $e 'reviewer').Slot | Should -Be 'caffe'
    }

    It 'la finestra si puo allargare' {
        $old = $script:Now.AddMinutes(-90).ToString('o')
        $e = Outcome -Queue @(Hold 12 'reviewer') -State @{ '12' = (New-History 'dev' $old) } -Window 120
        @($e.Passes).Count | Should -Be 1
    }

    It 'il ricevente occupato su un altra card non viene portato a parlare' {
        $e = Outcome -InProgress @(Session 30 'reviewer') -Queue @(Hold 12 'reviewer') -State @{ '12' = (New-History 'dev' $script:Ten) }
        (Character $e 'reviewer').Slot | Should -Be 'pc'
        (Character $e 'reviewer').Id | Should -Be 30
        (Character $e 'dev').Slot | Should -Be 'caffe'
        @($e.Passes).Count | Should -Be 0
    }

    It 'il mittente occupato su un altra card non parla' {
        $e = Outcome -InProgress @(Session 40 'dev') -Queue @(Hold 12 'reviewer') -State @{ '12' = (New-History 'dev' $script:Ten) }
        (Character $e 'dev').Slot | Should -Be 'pc'
        (Character $e 'dev').Id | Should -Be 40
        (Character $e 'reviewer').Slot | Should -Be 'caffe'
        @($e.Passes).Count | Should -Be 0
    }

    It 'una card senza storia, o con lo stesso ruolo che la lavora, non e una consegna' {
        $e = Outcome -InProgress @(Session 13 'dev') -Queue @(Hold 12 'reviewer') -State @{ '13' = (New-History 'dev' $script:Ten) }
        @($e.Passes).Count | Should -Be 0
        (Character $e 'dev').Slot | Should -Be 'pc'
    }

    It 'una sessione finita senza data di fine non e una consegna' {
        $e = Outcome -Queue @(Hold 12 'reviewer') -State @{ '12' = (New-History 'dev') }
        @($e.Passes).Count | Should -Be 0
    }

    It 'una card in coda per un ruolo fuori elenco non e una consegna' {
        $e = Outcome -Queue @(Hold 12 'supervisore') -State @{ '12' = (New-History 'dev' $script:Ten) }
        @($e.Passes).Count | Should -Be 0
    }

    It 'due consegne su card diverse, con ruoli diversi, parlano entrambe' {
        $e = Outcome -Queue @((Hold 12 'reviewer'), (Hold 20 'mentore')) -State @{
            '12' = (New-History 'dev' $script:Ten); '20' = (New-History 'collaudatore' $script:Ten) }
        @($e.Passes).Count | Should -Be 2
        (Character $e 'collaudatore').Con | Should -Be 'mentore'
        (Character $e 'mentore').Con | Should -Be 'collaudatore'
    }

    It 'un ruolo gia impegnato in una consegna non ne apre una seconda: la seconda non parla' {
        $e = Outcome -Queue @((Hold 12 'reviewer'), (Hold 20 'collaudatore')) -State @{
            '12' = (New-History 'dev' $script:Ten); '20' = (New-History 'dev' $script:Ten) }
        @($e.Passes).Count | Should -Be 1
        $e.Passes[0].Id | Should -Be 12
        (Character $e 'collaudatore').Slot | Should -Be 'caffe'
    }
}
