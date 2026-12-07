BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Stato.psm1') -Force
}

Describe 'Stato' {
    BeforeEach {
        $script:Dir = Join-Path ([IO.Path]::GetTempPath()) ("stato-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Dir | Out-Null
        $script:File = Join-Path $script:Dir 'stato.json'
    }
    AfterEach { Remove-Item $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'file assente dà tabella vuota' {
        $s = Get-State -Path $script:File
        $s.Count | Should -Be 0
    }

    It 'salva e rilegge senza perdite' {
        $s = Get-State -Path $script:File
        $c = Get-CardState -State $s -Id 42
        $c.lastComment = 17
        $c.branch = 'feature/x'
        $c.lastSession = @{ dev = @{ id = 's1'; outcome = 'ok' } }
        Save-State -State $s -Path $script:File

        $r = Get-State -Path $script:File
        $r['42'].lastComment | Should -Be 17
        $r['42'].branch | Should -Be 'feature/x'
        $r['42'].lastSession.dev.outcome | Should -Be 'ok'
    }

    It 'Get-StatoCard crea la voce con i valori predefiniti' {
        $s = @{}
        $c = Get-CardState -State $s -Id 7
        $s.Contains('7') | Should -BeTrue
        $c.lastComment | Should -Be 0
        $c.reviewCycles | Should -Be 0
        $c.consecutiveFailures | Should -Be 0
        $c.handledFailed | Should -BeNullOrEmpty
        $c.onHoldFor | Should -BeNullOrEmpty
        @($c.notices).Count | Should -Be 0
        $c.session | Should -BeNullOrEmpty
        $c.lastSession.Count | Should -Be 0
        $c.retries | Should -Be 0
        $c.retryOf | Should -BeNullOrEmpty
        ($c.Keys | Sort-Object) | Should -Be (@('lastComment', 'reviewCycles', 'consecutiveFailures', 'handledFailed', 'retries', 'retryOf', 'completePr',
                'onHoldFor', 'holdUnderConsideration', 'donePasses', 'notices', 'branch', 'folder', 'prId', 'runId', 'runAfterRevision', 'session', 'lastRole',
                'lastSession', 'doneMentors', 'mentors') | Sort-Object)
        @($c.doneMentors).Count | Should -Be 0
        @($c.mentors).Count | Should -Be 0
    }

    It 'Get-StatoCard aggiunge mentori (le sessioni dei mentori in corso) a una voce vecchia che non lo ha' {
        $c = Get-CardState -State @{ '7' = [ordered]@{ lastComment = 4 } } -Id 7
        $c.Contains('mentors') | Should -BeTrue
        @($c.mentors).Count | Should -Be 0
    }

    It 'Get-StatoCard aggiunge doneMentors a una voce vecchia che non lo ha' {
        $s = @{ '7' = [ordered]@{ lastComment = 4; reviewCycles = 0 } }
        $c = Get-CardState -State $s -Id 7
        $c.lastComment | Should -Be 4
        $c.Contains('doneMentors') | Should -BeTrue
        @($c.doneMentors).Count | Should -Be 0
    }

    It 'Add-RevNostra scrive una riga nel file della card e Get-RevNostre le restituisce' {
        Get-OurReviews -Id 42 -Path $script:File | Should -BeNullOrEmpty
        Add-OurReview -Id 42 -Revision 5 -Path $script:File
        Add-OurReview -Id 42 -Revision 5 -Path $script:File
        Add-OurReview -Id 42 -Revision 6 -Path $script:File
        Add-OurReview -Id 43 -Revision 9 -Path $script:File
        $f = Join-Path $script:Dir 'rev-nostre/42.txt'
        Test-Path $f | Should -BeTrue
        @(Get-Content $f).Count | Should -Be 3
        @(Get-OurReviews -Id 42 -Path $script:File) | Should -Be @(5, 6)
        @(Get-OurReviews -Id 43 -Path $script:File) | Should -Be @(9)
    }

    It 'Add-RevNostra non legge ne riscrive stato.json' {
        $s = Get-State -Path $script:File
        (Get-CardState -State $s -Id 42).lastComment = 3
        Save-State -State $s -Path $script:File
        $prima = [IO.File]::ReadAllBytes($script:File)
        $t0 = (Get-Item $script:File).LastWriteTimeUtc
        # file tenuto aperto in esclusiva: se Add-RevNostra lo toccasse, fallirebbe
        $block = [IO.File]::Open($script:File, 'Open', 'Read', 'None')
        try { Add-OurReview -Id 42 -Revision 7 -Path $script:File } finally { $block.Dispose() }
        [IO.File]::ReadAllBytes($script:File) | Should -Be $prima
        (Get-Item $script:File).LastWriteTimeUtc | Should -Be $t0
        @(Get-OurReviews -Id 42 -Path $script:File) | Should -Be @(7)
    }

    It 'un Save-Stato dello smistatore con copia vecchia non cancella le revisioni nostre' {
        $oldCopy = Get-State -Path $script:File
        Add-OurReview -Id 42 -Revision 21 -Path $script:File
        (Get-CardState -State $oldCopy -Id 42).lastComment = 4
        Save-State -State $oldCopy -Path $script:File
        @(Get-OurReviews -Id 42 -Path $script:File) | Should -Be @(21)
    }

    It 'un file bloccato per un istante (Save-Stato che lo sostituisce) si legge al tentativo dopo' {
        $s = @{}; (Get-CardState -State $s -Id 7).lastComment = 5
        Save-State -State $s -Path $script:File
        # un altro thread tiene il file in esclusiva per 300 ms, come fa File.Replace di Save-Stato
        $ready = Join-Path $script:Dir 'readyToDevelop'
        $j = Start-ThreadJob -ArgumentList $script:File, $ready { param($f, $p) $b = [IO.File]::Open($f, 'Open', 'Read', 'None'); New-Item $p | Out-Null; Start-Sleep -Milliseconds 300; $b.Dispose() }
        while (-not (Test-Path $ready)) { Start-Sleep -Milliseconds 10 }
        try { (Get-State -Path $script:File)['7'].lastComment | Should -Be 5 }
        finally { $j | Wait-Job | Remove-Job }
    }

    It 'un file che resta bloccato fa lanciare, non restituisce uno stato vuoto' {
        Save-State -State @{ '1' = @{ lastComment = 1 } } -Path $script:File
        $block = [IO.File]::Open($script:File, 'Open', 'Read', 'None')
        try { { Get-State -Path $script:File -Attempts 3 -HoldMs 10 } | Should -Throw '*non si legge dopo 3 tentativi*' }
        finally { $block.Dispose() }
    }

    It 'un salvataggio interrotto non lascia un file a metà' {
        $s = Get-State -Path $script:File
        (Get-CardState -State $s -Id 1).lastComment = 1
        Save-State -State $s -Path $script:File
        $prima = Get-Content $script:File -Raw

        (Get-CardState -State $s -Id 1).lastComment = 99
        # Il file di destinazione e' tenuto aperto: la sostituzione fallisce.
        $block = [IO.File]::Open($script:File, 'Open', 'Read', 'None')
        try { { Save-State -State $s -Path $script:File } | Should -Throw }
        finally { $block.Dispose() }

        (Get-Content $script:File -Raw) | Should -Be $prima
        @(Get-ChildItem $script:Dir -Filter '*.tmp').Count | Should -Be 0
    }
}

Describe 'Giro' {
    BeforeEach { $script:Name = "Acme.Test.Giro.$([guid]::NewGuid().ToString('N'))" }
    AfterEach { Exit-Cycle -Name $script:Name }

    It 'Get-NomeGiro da un nome per cartella dati: uguale per la stessa cartella, diverso per un altra' {
        $a = Get-CycleName -DataFolder 'C:\Dati\Uno'
        $a | Should -BeLike 'Global\DevOps.Agents.Smistatore-*'
        Get-CycleName -DataFolder 'c:/dati/uno/' | Should -Be $a
        Get-CycleName -DataFolder 'C:\Dati\Due' | Should -Not -Be $a
    }

    It 'Enter-Giro chiamato due volte restituisce false la seconda' {
        Enter-Cycle -Name $script:Name | Should -BeTrue
        Enter-Cycle -Name $script:Name | Should -BeFalse
    }

    It 'dopo Exit-Giro si puo rientrare' {
        Enter-Cycle -Name $script:Name | Should -BeTrue
        Exit-Cycle -Name $script:Name
        Enter-Cycle -Name $script:Name | Should -BeTrue
    }

    It 'Exit-Giro senza Enter-Giro non fallisce' {
        { Exit-Cycle -Name $script:Name } | Should -Not -Throw
    }

    It 'un altro processo non entra mentre il giro e preso, entra dopo Exit-Giro' {
        $module = Join-Path $PSScriptRoot '../src/Stato.psm1'
        $test = "Import-Module '$module'; if (Enter-Cycle -Name '$($script:Name)') { 'preso' } else { 'occupato' }"
        Enter-Cycle -Name $script:Name | Should -BeTrue
        (pwsh -NoProfile -Command $test) | Should -Be 'occupato'
        Exit-Cycle -Name $script:Name
        (pwsh -NoProfile -Command $test) | Should -Be 'preso'
    }
}

Describe 'Stato: cartella dati e mutex globale' {
    BeforeEach { $script:Old = $env:ATTREZZI_DATI }
    AfterEach { $env:ATTREZZI_DATI = $script:Old }

    It 'le revisioni nostre di card.ps1 vanno nella cartella dati della variabile ATTREZZI_DATI' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:ATTREZZI_DATI = $d
        Add-OurReview -Id 42 -Revision 9
        @(Get-OurReviews -Id 42) | Should -Contain 9
        Test-Path (Join-Path $d 'rev-nostre/42.txt') | Should -BeTrue
    }

    It 'stato.json e nella stessa cartella dati' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $env:ATTREZZI_DATI = $d
        Save-State -State @{ '1' = @{ to = 1 } }
        Test-Path (Join-Path $d 'stato.json') | Should -BeTrue
    }

    It 'il giro predefinito prende un mutex Global\, visibile anche senza utente connesso' {
        try {
            Enter-Cycle | Should -BeTrue
            $m = $null
            [System.Threading.Mutex]::TryOpenExisting('Global\DevOps.Agents.Smistatore', [ref]$m) | Should -BeTrue
            if ($m) { $m.Dispose() }
        }
        finally { Exit-Cycle }
    }
}

Describe 'Registro dell apprendimento (D46)' {
    BeforeEach {
        $script:Dir = Join-Path ([IO.Path]::GetTempPath()) ("appr-" + [guid]::NewGuid())
        $script:Reg = Join-Path $script:Dir 'registro-apprendimento.jsonl'
    }
    AfterEach { Remove-Item $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'Add-RigaApprendimento crea la cartella e il file e scrive una riga JSON con i campi del registro' {
        Add-LearningLine -DataFolder $script:Dir -Card 42 -Repo 'Acme.AI' -Type 'onHold' -Role 'dev' -Reason 'serve una scelta'
        Test-Path $script:Reg | Should -BeTrue
        $r = @(Get-Content $script:Reg)
        $r.Count | Should -Be 1
        $o = $r[0] | ConvertFrom-Json
        $o.card | Should -Be 42
        $o.repo | Should -Be 'Acme.AI'
        $o.type | Should -Be 'onHold'
        $o.role | Should -Be 'dev'
        $o.reason | Should -Be 'serve una scelta'
        $o.PSObject.Properties.Name | Should -Contain 'lesson'
        [datetime]$o.data | Should -BeOfType [datetime]
    }

    It 'la riga porta l esito della sessione (vuoto se non c e) per chi deve sapere se la sessione e finita bloccata' {
        Add-LearningLine -DataFolder $script:Dir -Card 1 -Type 'lezioneApplicata' -Role 'dev' -Lesson 'dev-001' -Outcome 'bloccato'
        Add-LearningLine -DataFolder $script:Dir -Card 2 -Type 'blocco' -Role 'dev'
        $r = @(Get-Content $script:Reg | ForEach-Object { $_ | ConvertFrom-Json })
        $r[0].outcome | Should -Be 'bloccato'
        $r[1].outcome | Should -Be ''
    }

    It 'l impronta del registro cambia quando il file cresce e non c e senza file' {
        Get-LearningLogFingerprint -DataFolder $script:Dir | Should -Be ''
        Add-LearningLine -DataFolder $script:Dir -Card 1 -Type 'blocco' -Role 'dev'
        $a = Get-LearningLogFingerprint -DataFolder $script:Dir
        $a | Should -Not -BeNullOrEmpty
        Get-LearningLogFingerprint -DataFolder $script:Dir | Should -Be $a
        Add-LearningLine -DataFolder $script:Dir -Card 2 -Type 'blocco' -Role 'dev'
        Get-LearningLogFingerprint -DataFolder $script:Dir | Should -Not -Be $a
    }
    It 'solo aggiunta: le righe gia scritte restano com erano' {
        Add-LearningLine -DataFolder $script:Dir -Card 1 -Repo 'r' -Type 'blocco' -Role 'dev' -Reason 'a'
        $prima = Get-Content $script:Reg -Raw
        Add-LearningLine -DataFolder $script:Dir -Card 2 -Repo 'r' -Type 'onHold' -Role 'reviewer' -Reason 'b'
        (Get-Content $script:Reg -Raw).StartsWith($prima) | Should -BeTrue
        @(Get-Content $script:Reg).Count | Should -Be 2
    }

    It 'un tipo che non e del registro viene rifiutato' {
        { Add-LearningLine -DataFolder $script:Dir -Card 1 -Repo 'r' -Type 'boh' -Role 'dev' } | Should -Throw
    }

    It 'Get-RigheApprendimento restituisce le righe nell ordine e salta quelle illeggibili' {
        Add-LearningLine -DataFolder $script:Dir -Card 1 -Repo 'r' -Type 'blocco' -Role 'dev' -Reason 'a'
        [IO.File]::AppendAllText($script:Reg, "questa non e json`n{rotta`n")
        Add-LearningLine -DataFolder $script:Dir -Card 2 -Repo 'r' -Type 'onHold' -Role 'reviewer' -Reason 'b'
        $r = @(Get-LearningLines -DataFolder $script:Dir)
        $r.Count | Should -Be 2
        $r[0].card | Should -Be 1
        $r[1].card | Should -Be 2
    }

    It 'Get-RigheApprendimento legge anche mentre un altro processo tiene il file aperto in scrittura (la vista legge, lo smistatore aggiunge)' {
        Add-LearningLine -DataFolder $script:Dir -Card 1 -Repo 'r' -Type 'blocco' -Role 'dev' -Reason 'a'
        $writer = [IO.FileStream]::new($script:Reg, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        try {
            @(Get-LearningLines -DataFolder $script:Dir).Count | Should -Be 1
        }
        finally { $writer.Dispose() }
    }

    It 'Get-RigheApprendimento senza file non restituisce niente' {
        @(Get-LearningLines -DataFolder $script:Dir).Count | Should -Be 0
    }
}

Describe 'Giro: il processo precedente e morto senza rilasciare' {
    It 'un mutex abbandonato non blocca il giro: Enter-Giro lo prende' {
        $name = "Acme.Test.Abbandonato.$([guid]::NewGuid().ToString('N'))"
        try {
            # il processo prende il mutex ed esce senza rilasciarlo: per Windows e abbandonato
            pwsh -NoProfile -Command "`$m = [System.Threading.Mutex]::new(`$true, '$name'); exit 0"
            Enter-Cycle -Name $name | Should -BeTrue
            Enter-Cycle -Name $name | Should -BeFalse
        }
        finally { Exit-Cycle -Name $name }
    }
}

Describe 'Quota (D51): quota.json' {
    BeforeEach {
        $script:Dir = Join-Path ([IO.Path]::GetTempPath()) ("quota-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Dir | Out-Null
        $script:File = Join-Path $script:Dir 'quota.json'
    }
    AfterEach { Remove-Item $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'file assente da una quota vuota' {
        (Get-Quota -Path $script:File).Count | Should -Be 0
    }

    It 'salva e rilegge senza perdite, anche su un file che esiste gia' {
        Save-Quota -Quota @{ read = '2026-11-23T10:00:00.0000000Z'; fiveHour = @{ utilization = 0.38; resetsAt = '2026-11-23T12:00:00.0000000Z' }; pauseUntil = $null; pauseWindow = $null } -Path $script:File
        Save-Quota -Quota @{ read = '2026-11-23T11:00:00.0000000Z'; sevenDay = @{ utilization = 0.26; resetsAt = '2026-11-27T10:00:00.0000000Z' }; pauseUntil = '2026-11-23T12:05:00.0000000Z'; pauseWindow = 'five_hour' } -Path $script:File
        $q = Get-Quota -Path $script:File
        $q['sevenDay']['utilization'] | Should -Be 0.26
        $q['pauseWindow'] | Should -Be 'five_hour'
        $q.ContainsKey('fiveHour') | Should -BeFalse
        Get-ChildItem $script:Dir -Filter '*.tmp' | Should -BeNullOrEmpty
    }

    It 'un file bloccato oltre i tentativi lancia, non da una quota vuota' {
        Save-Quota -Quota @{ read = 'x' } -Path $script:File
        $fs = [IO.File]::Open($script:File, 'Open', 'Read', 'None')
        try { { Get-Quota -Path $script:File -Attempts 2 -HoldMs 10 } | Should -Throw '*quota.json*' }
        finally { $fs.Dispose() }
    }
}

# Integrazione di D51 (2026-11-24): soglia-quota.json, l'override della soglia dalla vista. Qui solo i file: la regola e in Decisioni. Tutto in $TestDrive.
Describe 'Soglia della quota: soglia-quota.json (solo lettura e scrittura)' {
    BeforeEach { $script:S = Join-Path $TestDrive "soglia-$([guid]::NewGuid().ToString('N')).json" }

    It 'il nome del file sta in un posto solo: la cartella dati passata, o quella predefinita' {
        Get-DefaultQuotaThresholdPath 'C:\dati' | Should -Be (Join-Path 'C:\dati' 'soglia-quota.json')
        Get-DefaultQuotaThresholdPath | Should -Be (Join-Path (Get-DataFolder) 'soglia-quota.json')
    }
    It 'il file che manca e un override vuoto; quello rotto da un errore, senza lanciare' {
        (Get-QuotaThreshold -Path $script:S).Count | Should -Be 0
        [IO.File]::WriteAllText($script:S, '{ non json', [Text.UTF8Encoding]::new($false))
        (Get-QuotaThreshold -Path $script:S).error | Should -Match 'JSON'
        [IO.File]::WriteAllText($script:S, '[1,2]', [Text.UTF8Encoding]::new($false))
        (Get-QuotaThreshold -Path $script:S).error | Should -Not -BeNullOrEmpty
    }
    It 'un file bloccato oltre i tentativi non lancia: da un errore' {
        Save-QuotaThreshold -Override @{ threshold = 0.8 } -Path $script:S
        $fs = [IO.File]::Open($script:S, 'Open', 'Read', 'None')
        try { (Get-QuotaThreshold -Path $script:S -Attempts 2 -HoldMs 10).error | Should -Match 'soglia-quota.json' }
        finally { $fs.Dispose() }
    }
    It 'salva e rilegge senza perdite, senza file temporanei; Remove-SogliaQuota lo cancella e non si lamenta se manca' {
        Save-QuotaThreshold -Override @{ threshold = 0.85; ignoreReserve = $true; fino = '2026-11-27T10:00:00Z'; set = '2026-11-24T10:00:00Z' } -Path $script:S
        Save-QuotaThreshold -Override @{ threshold = $null; ignoreReserve = $true; fino = '2026-11-27T10:00:00Z'; set = '2026-11-24T11:00:00Z' } -Path $script:S
        $o = Get-QuotaThreshold -Path $script:S
        $o.threshold | Should -BeNullOrEmpty; $o.ignoreReserve | Should -BeTrue
        Get-ChildItem $TestDrive -Filter '*.tmp' | Should -BeNullOrEmpty
        Remove-QuotaThreshold -Path $script:S
        Test-Path $script:S | Should -BeFalse
        { Remove-QuotaThreshold -Path $script:S } | Should -Not -Throw
    }
}

Describe 'Get-IdCardConSessione (D53): la definizione di sessione in corso' {
    It 'le card con il campo sessione valorizzato, in ordine numerico' {
        $state = @{ '300' = @{ session = @{ id = 'a' } }; '20' = @{ session = $null }; '100' = @{ session = @{ id = 'b' } }; '5' = @{ prId = 7 }; '7' = $null }
        @(Get-CardIdWithSession $state) | Should -Be @(100, 300)
    }
    It 'uno stato vuoto non ha sessioni' {
        @(Get-CardIdWithSession @{}).Count | Should -Be 0
    }
}
