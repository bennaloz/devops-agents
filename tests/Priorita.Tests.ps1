BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Decisioni.psm1') -Force
    $script:States = Get-Content (Join-Path $PSScriptRoot '../config/stati.json') -Raw | ConvertFrom-Json
    function script:Card([int]$Id, $Parent = $null, [string]$Key = 'readyToDevelop', [string[]]$Tag = @()) {
        [pscustomobject]@{ Id = $Id; State = $script:States.$Key; Tag = @($script:States.tagAgents) + $Tag; ParentId = $Parent }
    }
    function script:Feature([int]$Id, $Rank = $null, [string[]]$Tag = @()) {
        [pscustomobject]@{ Id = $Id; Title = "F$Id"; Rank = $Rank; Tag = $Tag }
    }
}

Describe 'Get-FermoPriorita: pausa e Feature obbligatoria (D60)' {
    BeforeAll {
        $script:Ctx = @{ States = $script:States; Feature = (Get-FeatureMap @((script:Feature 10 1000 @($script:States.tagPaused)), (script:Feature 20 2000)) $script:States) }
    }
    It 'una card figlia di una Feature in pausa e ferma, e il motivo dice quale Feature' {
        $m = Get-PriorityStop (script:Card 1 10) $script:Ctx
        $m.Type | Should -Be 'pausa'; $m.Feature | Should -Be 10
    }
    It 'una card figlia di una Feature non in pausa va' {
        Get-PriorityStop (script:Card 2 20) $script:Ctx | Should -BeNullOrEmpty
    }
    It 'il tag di pausa sulla card la ferma anche se la Feature va' {
        $m = Get-PriorityStop (script:Card 3 20 'readyToDevelop' @($script:States.tagPaused)) $script:Ctx
        $m.Type | Should -Be 'pausa'; $m.Feature | Should -BeNullOrEmpty
    }
    It 'una card in New senza Feature non parte; oltre New finisce il suo giro' {
        (Get-PriorityStop (script:Card 4 $null 'new') $script:Ctx).Type | Should -Be 'senzaFeature'
        Get-PriorityStop (script:Card 5 $null 'inDevelopment') $script:Ctx | Should -BeNullOrEmpty
    }
    It 'una Feature che non e fra le aperte lette non mette in pausa; in New conta come nessuna Feature' {
        Get-PriorityStop (script:Card 6 99) $script:Ctx | Should -BeNullOrEmpty
        (Get-PriorityStop (script:Card 8 99 'new') $script:Ctx).Type | Should -Be 'senzaFeature'
    }
    It 'Test-CardInPausa: solo la pausa, non la Feature mancante' {
        Test-CardPaused (script:Card 1 10 'inDevelopment') $script:Ctx | Should -BeTrue
        Test-CardPaused (script:Card 4 $null 'new') $script:Ctx | Should -BeFalse
        Test-CardPaused (script:Card 2 20 'inDevelopment') $script:Ctx | Should -BeFalse
    }
    It 'Get-Decisione non lancia niente per una card in pausa e dice il motivo' {
        $snapshot = @{ Card = (script:Card 7 10 'readyToDevelop'); CardState = @{} }
        $ctx = $script:Ctx.Clone(); $ctx.Limits = @{ activeSessions = 3 }; $ctx.ActiveSessions = 0
        $d = Get-Decision -Snapshot $snapshot -Context $ctx
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'pausa'
        Format-QueueReason $d.Reason | Should -Match 'Feature #10'
    }
}

Describe 'Get-OrdineCard e Get-OrdineFeature: la priorita dal backlog (D60)' {
    It 'le Feature vanno per Stack Rank, quelle mai ordinate in fondo per id' {
        $o = Get-FeatureOrder @((script:Feature 5), (script:Feature 3 2000), (script:Feature 4), (script:Feature 9 500))
        @($o | ForEach-Object Id) | Should -Be @(9, 3, 4, 5)
    }
    It 'le card seguono la Feature padre, poi le Feature senza rank, poi le card senza Feature; a parita per id' {
        $m = Get-FeatureMap @((script:Feature 10 2000), (script:Feature 20 1000), (script:Feature 30)) $script:States
        $card = @((script:Card 1), (script:Card 2 10), (script:Card 3 20), (script:Card 4 30), (script:Card 5 20), (script:Card 6 77))
        @(Get-CardOrder $card $m | ForEach-Object Id) | Should -Be @(3, 5, 2, 4, 1, 6)
    }
}

Describe 'Get-RankRiordino: lo spostamento dalla vista (D60)' {
    It 'mai ordinate: si numerano tutte nell ordine nuovo' {
        $r = Get-ReorderRank @((script:Feature 1), (script:Feature 2), (script:Feature 3)) 3 0
        @($r | ForEach-Object { "$($_.Id)=$($_.Rank)" }) | Should -Be @('3=1000', '1=2000', '2=3000')
    }
    It 'con tutte ordinate scrive solo la Feature spostata, a meta fra le vicine' {
        $f = @((script:Feature 1 1000), (script:Feature 2 2000), (script:Feature 3 3000), (script:Feature 4 4000))
        @(Get-ReorderRank $f 2 3 | ForEach-Object { "$($_.Id)=$($_.Rank)" }) | Should -Be @('2=3500')
        @(Get-ReorderRank $f 4 0 | ForEach-Object { "$($_.Id)=$($_.Rank)" }) | Should -Be @('4=0')
        @(Get-ReorderRank $f 1 4 | ForEach-Object { "$($_.Id)=$($_.Rank)" }) | Should -Be @('1=5000')
    }
    It 'senza spazio fra le vicine rinumera e scrive solo quelle che cambiano' {
        $f = @((script:Feature 1 1000), (script:Feature 2 1000), (script:Feature 3 3000))
        @(Get-ReorderRank $f 3 1 | ForEach-Object { "$($_.Id)=$($_.Rank)" }) | Should -Be @('3=2000', '2=3000')
    }
    It 'rifiuta id e posizioni che non sono fra le Feature aperte' {
        $f = @((script:Feature 1 1000), (script:Feature 2 2000))
        { Get-ReorderRank $f 9 0 } | Should -Throw '*9*'
        { Get-ReorderRank $f 1 9 } | Should -Throw '*9*'
        { Get-ReorderRank $f 1 1 } | Should -Throw
    }
}

Describe 'La soglia delle 5 ore (D60)' {
    BeforeAll {
        $script:Now = '2026-11-26T10:00:00Z'
        $script:Reset5 = '2026-11-26T12:00:00.0000000Z'
        $script:Quota = @{ fiveHour = @{ utilization = 0.72; resetsAt = $script:Reset5 }; sevenDay = @{ utilization = 0.13; resetsAt = '2026-12-03T02:00:00Z' } }
        $script:Limits = @{ weeklyQuotaThreshold = 0.70; fiveHourQuotaThreshold = 0.60 }
        function script:Ctx5($Quota = $script:Quota, $Override = $null) { @{ Quota = $Quota; Now = $script:Now; Limits = $script:Limits; OverrideQuota = $Override } }
    }
    It 'oltre la soglia blocca fino al reset della finestra' {
        $b = Get-QuotaBlock (script:Ctx5)
        $b.Cause | Should -Be 'cinqueOre'; $b.Threshold | Should -Be 0.60
        (ConvertTo-DataUtc $b.Fino) | Should -Be (ConvertTo-DataUtc $script:Reset5)
        Format-QueueReason $b | Should -Match 'soglia delle 5 ore'
    }
    It 'un reset gia passato non blocca' {
        $q = @{ fiveHour = @{ utilization = 0.9; resetsAt = '2026-11-26T09:00:00Z' } }
        Get-QuotaBlock (script:Ctx5 $q) | Should -BeNullOrEmpty
        (Get-QuotaSummary (script:Ctx5 $q)).FiveHourUsage | Should -Be 0
    }
    It 'ignorare la riserva settimanale non salta la soglia delle 5 ore' {
        (Get-QuotaBlock (script:Ctx5 $script:Quota @{ threshold = $null; ignoreReserve = $true; fino = '2026-12-03T02:00:00Z' })).Cause | Should -Be 'cinqueOre'
    }
    It 'alzata dalla vista sopra l uso sblocca, e scade al reset della finestra' {
        $r = Get-QuotaThresholdOverride @{ fiveHourThreshold = '0.8' } $script:Quota @{} $script:Now
        $r.Outcome | Should -Be 'ok'
        $r.Override.fiveHourThreshold | Should -Be 0.8
        (ConvertTo-DataUtc $r.Override.untilFiveHours) | Should -Be (ConvertTo-DataUtc $script:Reset5)
        Get-QuotaBlock (script:Ctx5 $script:Quota $r.Override) | Should -BeNullOrEmpty
        $q = Get-QuotaSummary (script:Ctx5 $script:Quota $r.Override)
        $q.FiveHourThreshold | Should -Be 0.8; $q.FromFiveHourOverride | Should -BeTrue
        (Get-Effective5HourThreshold $script:Limits $r.Override '2026-11-26T12:30:00Z').DaOverride | Should -BeFalse
    }
    It 'cambiare la soglia settimanale lascia quella delle 5 ore, e viceversa' {
        $c = (Get-QuotaThresholdOverride @{ fiveHourThreshold = '0.8' } $script:Quota @{} $script:Now).Override
        $o = (Get-QuotaThresholdOverride @{ threshold = '0.85' } $script:Quota $c $script:Now).Override
        $o.threshold | Should -Be 0.85; $o.fiveHourThreshold | Should -Be 0.8
        $o2 = (Get-QuotaThresholdOverride @{ fiveHourThreshold = '0.7' } $script:Quota $o $script:Now).Override
        $o2.threshold | Should -Be 0.85; $o2.fiveHourThreshold | Should -Be 0.7
    }
    It 'rifiuta una soglia fuori range' {
        (Get-QuotaThresholdOverride @{ fiveHourThreshold = '0.99' } $script:Quota @{} $script:Now).Outcome | Should -Be 'errore'
    }
}
