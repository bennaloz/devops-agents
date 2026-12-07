BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/CosaFare.psm1') -Force -Global
}

Describe 'Get-PersonDirections' {
    It 'legge le tre righe in testa al testo, con o senza accento, elenco e grassetto' {
        $t = "**Per Titolare:** rilancia la validazione del gateway sulla PR 1146`n- Perché: il test e instabile, verde in locale`nPerche non gli agenti: dev non rilancia una build (D38)`n`nDiagnosi lunga...`nESITO=bloccato"
        $i = Get-PersonDirections $t
        $i.ManualAction | Should -Be 'rilancia la validazione del gateway sulla PR 1146'
        $i.Why | Should -Be 'il test e instabile, verde in locale'
        $i.WhyNotAgents | Should -Be 'dev non rilancia una build (D38)'
        $i.Source | Should -Be 'agente'
    }
    It 'la riga del brief del responsabile, Per il titolare:, vale come Per Titolare:' {
        (Get-PersonDirections "Per il titolare: rilancia la validazione`nPerche: instabile").ManualAction | Should -Be 'rilancia la validazione'
    }
    It 'senza la riga Per Titolare non ci sono indicazioni' {
        Get-PersonDirections "Perche: qualcosa`nESITO=bloccato" | Should -BeNullOrEmpty
        Get-PersonDirections '' | Should -BeNullOrEmpty
    }
    It 'vale la prima occorrenza di ogni riga' {
        (Get-PersonDirections "Per Titolare: primo`nPer Titolare: secondo").ManualAction | Should -Be 'primo'
    }
}

Describe 'Get-HoldDirections' {
    It 'le righe del ruolo, completate dal predefinito dove mancano' {
        $i = Get-HoldDirections 'Per Titolare: rilancia la validazione sulla PR 7' 'dev chiede di nuovo di rilanciare la validazione: il test che fallisce va guardato da una persona' 'limite' ''
        $i.Source | Should -Be 'agente'
        $i.ManualAction | Should -Be 'rilancia la validazione sulla PR 7'
        $i.Why | Should -Match 'seconda volta'
        $i.WhyNotAgents | Should -Match 'supervisore non rilancia le validazioni'
    }
    It 'un on-hold di Close-Sessione ignora le righe della sessione: lo ha deciso lo smistatore' {
        $i = Get-HoldDirections 'Per Titolare: altro' 'x' 'sessione' 'scritture'
        $i.Source | Should -Be 'predefinita'
        $i.ManualAction | Should -Match 'worktree'
    }
    It 'ogni caso predefinito ha gesto, perche e perche non gli agenti' {
        foreach ($c in @(@('m', 'sessione', 'fallita'), @('m', 'sessione', 'silenzio'), @('m', 'sessione', 'morta'), @('troppe validazioni rosse di fila', 'limite', ''),
                @('m', 'deploy', ''), @('m', $null, ''), @('m', 'sessione', ''))) {
            $i = Get-HoldDirections '' $c[0] $c[1] $c[2]
            $i.Source | Should -Be 'predefinita'
            $i.ManualAction | Should -Not -BeNullOrEmpty; $i.Why | Should -Not -BeNullOrEmpty; $i.WhyNotAgents | Should -Not -BeNullOrEmpty
        }
        (Get-HoldDirections '' 'troppe validazioni rosse di fila' 'limite' '').Why | Should -Be 'troppe validazioni rosse di fila'
    }
}

Describe 'Get-RigheCosaFare e Format-CosaFare' {
    BeforeAll { $script:Ind = [ordered]@{ ManualAction = 'rilancia la validazione sulla PR 1146'; Why = 'test instabile'; WhyNotAgents = 'D38'; Source = 'agente' } }
    It 'i passi in ordine, poi perche, perche non gli agenti e l avviso su Draft e New' {
        $r = @(Get-WhatToDoLines $script:Ind 'limite')
        $r[0] | Should -Be '1. rilancia la validazione sulla PR 1146'
        $r[1] | Should -Be "2. Togli l'on-hold: i contatori ripartono da zero e lo smistatore riprende la card dallo stato in cui e."
        $r[2] | Should -Be 'Perche: test instabile'
        $r[3] | Should -Be "Perche non l'hanno fatto gli agenti: D38"
        $r[4] | Should -Match '^Non riportarla in Draft o in New'
        $r.Count | Should -Be 5
    }
    It 'l effetto di togliere l on-hold dipende da onHoldFor' {
        Get-RemoveHoldEffect 'sessione' | Should -Match "riparte l'agente"
        Get-RemoveHoldEffect 'deploy' | Should -Match 'riaccoda il deploy'
        Get-RemoveHoldEffect 'limite' | Should -Match 'contatori ripartono'
        Get-RemoveHoldEffect $null | Should -Match 'prossimo giro'
    }
    It 'senza indicazioni non c e la sezione' {
        @(Get-WhatToDoLines $null 'limite').Count | Should -Be 0
        Format-WhatToDo $null 'limite' | Should -Be ''
    }
    It 'nel commento un paragrafo per riga sotto il titolo' {
        $t = Format-WhatToDo $script:Ind 'deploy'
        $t | Should -Match '^\*\*Cosa fare\*\*\n\n1\. rilancia'
        $t | Should -Match "\n\n2\. Togli l'on-hold: lo smistatore dimentica il run fallito"
    }
}

Describe 'Get-LastCardSession' {
    It 'la sessione finita per ultima, la senza fine conta dall inizio' {
        $sc = @{ lastSession = @{
                dev = @{ start = '2026-11-26T08:00:00Z'; end = '2026-11-26T09:00:00Z'; text = 'd' }
                responsabile = @{ start = '2026-11-26T10:00:00Z'; text = 'r' } } }
        $u = Get-LastCardSession $sc
        $u.Role | Should -Be 'responsabile'; $u.Session.text | Should -Be 'r'
        Get-LastCardSession @{} | Should -BeNullOrEmpty
    }
}

Describe 'Format-PredecessorManualActionOnHold' {
    It 'il gesto della predecessora, poi togliere l on-hold' {
        Format-PredecessorManualActionOnHold @{ ManualAction = 'rilancia la validazione del gateway sulla PR 1146.' } | Should -Be "e in on-hold: rilancia la validazione del gateway sulla PR 1146, poi togli l'on-hold"
    }
    It 'senza indicazioni rimanda al commento' {
        Format-PredecessorManualActionOnHold $null | Should -Match 'commento dello smistatore'
    }
}
