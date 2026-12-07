BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Riepilogo.psm1') -Force

    function script:Riga([int]$Card, [string]$Ruolo, [string]$Esito, [string]$Inizio, [int]$Minuti = 10, [int64]$Token = 1000) {
        $i = [datetime]::Parse($Inizio, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        [pscustomobject]@{ card = $Card; repo = 'Acme.AI'; ruolo = $Ruolo; esito = $Esito; inizio = $i.ToString('o'); fine = $i.AddMinutes($Minuti).ToString('o')
            tokenIn = $Token; tokenOut = 0; cacheLetti = 0; cacheScritti = 0 }
    }
}

Describe 'Get-RiepilogoCard' {
    It 'somma token e minuti, conta i giri e dice se la revisione e passata al primo colpo' {
        $s = @(
            (script:Riga 1 'responsabile' 'fatto' '2026-11-23T08:00:00Z')
            (script:Riga 1 'dev' 'fatto' '2026-11-23T09:00:00Z' 30 5000)
            (script:Riga 1 'reviewer' 'bloccante' '2026-11-23T10:00:00Z')
            (script:Riga 1 'dev' 'fatto' '2026-11-23T11:00:00Z')
            (script:Riga 1 'reviewer' 'superata' '2026-11-23T12:00:00Z')
            (script:Riga 1 'collaudatore' 'respinta' '2026-11-23T13:00:00Z')
            (script:Riga 1 'dev' 'errore' '2026-11-23T14:00:00Z')
        )
        $a = @([pscustomobject]@{ card = 1; tipo = 'onHold'; motivo = 'troppe rosse' }, [pscustomobject]@{ card = 2; tipo = 'onHold'; motivo = 'x' },
            [pscustomobject]@{ card = 1; tipo = 'correzione'; motivo = 'rilievi' })
        $r = Get-RiepilogoCard -Sessioni $s -Apprendimento $a
        $r.Card | Should -Be 1
        $r.Sessioni | Should -Be 7
        $r.Token | Should -Be 11000
        $r.MinutiAgente | Should -Be 90
        $r.PerRuolo['dev'] | Should -Be 3
        $r.RevisionePrimoColpo | Should -BeFalse
        $r.GiriRevisione | Should -Be 1
        $r.CollaudiRespinti | Should -Be 1
        $r.Errori | Should -Be 1
        $r.OnHold | Should -Be 1
        $r.MotiviOnHold | Should -Be @('troppe rosse')
        $r.Correzioni | Should -Be 1
    }

    It 'una revisione finita in errore non conta come primo colpo; senza reviewer il primo colpo non si sa' {
        $r = @(Get-RiepilogoCard -Sessioni @(
            (script:Riga 1 'reviewer' 'errore' '2026-11-23T10:00:00Z'), (script:Riga 1 'reviewer' 'superata' '2026-11-23T11:00:00Z'),
            (script:Riga 2 'dev' 'fatto' '2026-11-23T10:00:00Z')))
        $r[0].RevisionePrimoColpo | Should -BeTrue
        $r[1].RevisionePrimoColpo | Should -BeNullOrEmpty
    }
}

Describe 'Get-RiepilogoSettimane' {
    It 'raggruppa per il lunedi della settimana dell ultima sessione e calcola le medie' {
        $c = @(Get-RiepilogoCard -Sessioni @(
            (script:Riga 1 'reviewer' 'superata' '2026-11-22T10:00:00Z' 10 2000),
            (script:Riga 2 'reviewer' 'bloccante' '2026-11-24T10:00:00Z' 10 4000),
            (script:Riga 3 'reviewer' 'superata' '2026-11-26T10:00:00Z' 10 6000)))
        $s = @(Get-RiepilogoSettimane -Card $c)
        $s.Settimana | Should -Be @('2026-11-16', '2026-11-23')
        $s[1].Card | Should -Be 2
        $s[1].TokenMedi | Should -Be 5000
        $s[1].PrimoColpo | Should -Be 0.5
    }
}

Describe 'Read-Registro' {
    It 'un file che non c e e vuoto, una riga rotta si salta' {
        @(Read-Registro (Join-Path $TestDrive 'manca.jsonl')).Count | Should -Be 0
        $p = Join-Path $TestDrive 'r.jsonl'
        Set-Content -LiteralPath $p -Value '{"card":1}', 'non json', '', '{"card":2}'
        @(Read-Registro $p).card | Should -Be @(1, 2)
    }
}
