BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Riepilogo.psm1') -Force

    function script:Line([int]$Card, [string]$Role, [string]$Outcome, [string]$Start, [int]$Minutes = 10, [int64]$Token = 1000) {
        $i = [datetime]::Parse($Start, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        [pscustomobject]@{ card = $Card; repo = 'Acme.AI'; role = $Role; outcome = $Outcome; start = $i.ToString('o'); end = $i.AddMinutes($Minutes).ToString('o')
            tokenIn = $Token; tokenOut = 0; cacheReads = 0; cacheWrites = 0 }
    }
}

Describe 'Get-CardSummary' {
    It 'somma token e minuti, conta i giri e dice se la revisione e passata al primo colpo' {
        $s = @(
            (script:Line 1 'responsabile' 'fatto' '2026-11-23T08:00:00Z')
            (script:Line 1 'dev' 'fatto' '2026-11-23T09:00:00Z' 30 5000)
            (script:Line 1 'reviewer' 'bloccante' '2026-11-23T10:00:00Z')
            (script:Line 1 'dev' 'fatto' '2026-11-23T11:00:00Z')
            (script:Line 1 'reviewer' 'superata' '2026-11-23T12:00:00Z')
            (script:Line 1 'collaudatore' 'respinta' '2026-11-23T13:00:00Z')
            (script:Line 1 'dev' 'errore' '2026-11-23T14:00:00Z')
        )
        $a = @([pscustomobject]@{ card = 1; type = 'onHold'; reason = 'troppe rosse' }, [pscustomobject]@{ card = 2; type = 'onHold'; reason = 'x' },
            [pscustomobject]@{ card = 1; type = 'correzione'; reason = 'rilievi' })
        $r = Get-CardSummary -Sessions $s -Learning $a
        $r.Card | Should -Be 1
        $r.Sessions | Should -Be 7
        $r.Token | Should -Be 11000
        $r.AgentMinutes | Should -Be 90
        $r.ByRole['dev'] | Should -Be 3
        $r.FirstTryReview | Should -BeFalse
        $r.ReviewCycles | Should -Be 1
        $r.RejectedAcceptances | Should -Be 1
        $r.Errors | Should -Be 1
        $r.OnHold | Should -Be 1
        $r.OnHoldReasons | Should -Be @('troppe rosse')
        $r.Corrections | Should -Be 1
    }

    It 'una revisione finita in errore non conta come primo colpo; senza reviewer il primo colpo non si sa' {
        $r = @(Get-CardSummary -Sessions @(
            (script:Line 1 'reviewer' 'errore' '2026-11-23T10:00:00Z'), (script:Line 1 'reviewer' 'superata' '2026-11-23T11:00:00Z'),
            (script:Line 2 'dev' 'fatto' '2026-11-23T10:00:00Z')))
        $r[0].FirstTryReview | Should -BeTrue
        $r[1].FirstTryReview | Should -BeNullOrEmpty
    }
}

Describe 'Get-WeeksSummary' {
    It 'raggruppa per il lunedi della settimana dell ultima sessione e calcola le medie' {
        $c = @(Get-CardSummary -Sessions @(
            (script:Line 1 'reviewer' 'superata' '2026-11-22T10:00:00Z' 10 2000),
            (script:Line 2 'reviewer' 'bloccante' '2026-11-24T10:00:00Z' 10 4000),
            (script:Line 3 'reviewer' 'superata' '2026-11-26T10:00:00Z' 10 6000)))
        $s = @(Get-WeeksSummary -Card $c)
        $s.Week | Should -Be @('2026-11-16', '2026-11-23')
        $s[1].Card | Should -Be 2
        $s[1].AverageTokens | Should -Be 5000
        $s[1].FirstTry | Should -Be 0.5
    }
}

Describe 'Read-Log' {
    It 'un file che non c e e vuoto, una riga rotta si salta' {
        @(Read-Log (Join-Path $TestDrive 'manca.jsonl')).Count | Should -Be 0
        $p = Join-Path $TestDrive 'r.jsonl'
        Set-Content -LiteralPath $p -Value '{"card":1}', 'non json', '', '{"card":2}'
        @(Read-Log $p).card | Should -Be @(1, 2)
    }
}
