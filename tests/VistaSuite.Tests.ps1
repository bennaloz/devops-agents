BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Comune.psm1') -Force -Global
    Import-Module (Join-Path $PSScriptRoot '../src/Aggiornamento.psm1') -Force -Global
    Import-Module (Join-Path $PSScriptRoot '../src/VistaSuite.psm1') -Force -Global
}

Describe 'Format-RequisitoMancante: la frase (D53, punto 5)' {
    It 'dice cosa serve e cosa c e' {
        Format-MissingRequirement @{ Name = 'claude'; Request = '2.1'; Found = '2.0.9' } | Should -Match "claude.*serve la versione 2.1.*c'e la 2.0.9"
    }
    It 'un programma che non c e: non e installato; legge anche la forma salvata in aggiornamento.json' {
        Format-MissingRequirement @{ Name = 'claude'; Request = '2.1'; Found = $null } | Should -Match 'non e installato'
        Format-MissingRequirement @{ name = 'powershell'; request = '7.4'; found = '5.1.1' } | Should -Match "powershell.*7.4.*c'e la 5.1.1"
    }
}

Describe 'ConvertTo-ModelloSuite: cosa vede la vista (D53, punto 8)' {
    It 'senza stato: non letto, con una frase che lo dice' {
        $m = ConvertTo-SuiteModel @{} $true
        $m.Read | Should -BeFalse; $m.Automatic | Should -BeTrue; $m.State | Should -Match 'nessun controllo'
    }
    It 'aggiornata: versioni, ultimo controllo, nessun allarme' {
        $s = @{ channel = 'main'; installed = @{ channel = 'main'; hash = 'abc1234'; data = '2026-11-25T09:30:00Z' }; available = $null; lastCheck = '2026-11-25T10:00:00Z'
            lastOutcome = @{ outcome = 'aggiornato'; when = '2026-11-25T10:00:00Z' }; incomingPr = @() }
        $m = ConvertTo-SuiteModel $s $false
        $m.Read | Should -BeTrue; $m.Installed | Should -Match 'main abc1234'; $m.Available | Should -BeNullOrEmpty
        $m.State | Should -Match 'aggiornata'; $m.Alarm | Should -BeFalse; $m.Automatic | Should -BeFalse
        $m.LastCheck | Should -Match '^\d\d/\d\d \d\d:\d\d$'
    }
    It 'le PR in arrivo portano numero, titolo e link' {
        $s = @{ channel = 'main'; installed = @{ hash = 'a' }; available = @{ channel = 'main'; hash = 'b'; data = '2026-11-25T09:30:00Z' }
            lastOutcome = @{ outcome = 'daAggiornare' }; incomingPr = @(@{ numero = 1201; title = 'Una PR'; url = 'https://x/pullrequest/1201' }) }
        $m = ConvertTo-SuiteModel $s $false
        $m.Pr[0].Numero | Should -Be 1201; $m.Pr[0].Title | Should -Be 'Una PR'; $m.Pr[0].Url | Should -Be 'https://x/pullrequest/1201'
        $m.State | Should -Match 'automatico e spento'
    }
    It 'ogni esito che chiede qualcosa a una persona e un allarme, con la sua frase' {
        $cases = @{
            requisitiMancanti = @{ outcome = 'requisitiMancanti'; list = @(@{ name = 'claude'; request = '9.0'; found = '2.1.3' }) }
            modificheLocali = @{ outcome = 'modificheLocali'; file = @('src/x.ps1') }
            copiaAvanti = @{ outcome = 'copiaAvanti' }; divergente = @{ outcome = 'divergente' }; ramoCanaleDivergente = @{ outcome = 'ramoCanaleDivergente' }
            fallitoTornatoIndietro = @{ outcome = 'fallitoTornatoIndietro'; error = 'rotto'; discardedCommit = 'abcdef0123456789' }
            errore = @{ outcome = 'errore'; error = 'git non risponde' }
        }
        foreach ($k in $cases.Keys) {
            $m = ConvertTo-SuiteModel @{ channel = 'main'; installed = @{ hash = 'a' }; lastOutcome = $cases[$k]; incomingPr = @() } $true
            $m.Alarm | Should -BeTrue -Because $k
            $m.Outcome | Should -Be $k
        }
        (ConvertTo-SuiteModel @{ channel = 'main'; lastOutcome = $cases.requisitiMancanti } $true).State | Should -Match 'claude.*9.0.*2.1.3'
        (ConvertTo-SuiteModel @{ channel = 'main'; lastOutcome = $cases.modificheLocali } $true).State | Should -Match 'src/x.ps1'
        (ConvertTo-SuiteModel @{ channel = 'main'; lastOutcome = $cases.fallitoTornatoIndietro } $true).State | Should -Match 'abcdef0.*rotto'
    }
    It 'l attesa delle sessioni e un allarme solo se dura da oltre la soglia' {
        $e = { param($oltre) @{ channel = 'main'; lastOutcome = @{ outcome = 'inAttesaSessioni'; from = '2026-11-25T08:00:00Z'; beyondThreshold = $oltre } } }
        (ConvertTo-SuiteModel (& $e $false) $true).Alarm | Should -BeFalse
        (ConvertTo-SuiteModel (& $e $false) $true).State | Should -Match 'in attesa che finiscano le sessioni'
        (ConvertTo-SuiteModel (& $e $true) $true).Alarm | Should -BeTrue
    }
    It 'un errore nel controllo di origin e un allarme anche se l esito e aggiornato' {
        $m = ConvertTo-SuiteModel @{ channel = 'main'; checkError = 'git fetch origin e fallito: rete'; lastOutcome = @{ outcome = 'aggiornato' } } $true
        $m.Alarm | Should -BeTrue; $m.CheckError | Should -Match 'rete'
    }
}


Describe 'VistaSuite: gli esiti nuovi della revisione' {
    It 'il ramo del canale divergente: dice che il ramo locale ha commit che origine non ha' {
        $m = ConvertTo-SuiteModel @{ channel = 'main'; installed = @{ hash = 'a' }; lastOutcome = @{ outcome = 'ramoCanaleDivergente' }; incomingPr = @() } $true
        $m.State | Should -Match 'ramo locale main ha commit che origin/main non ha'
        $m.Alarm | Should -BeTrue
    }
    It 'un errore con la copia lasciata a meta e un allarme che porta il messaggio' {
        $m = ConvertTo-SuiteModel @{ channel = 'main'; lastOutcome = @{ outcome = 'errore'; error = 'copia lasciata a abc1234' } } $true
        $m.Alarm | Should -BeTrue; $m.State | Should -Match 'copia lasciata a abc1234'
    }
}
