BeforeAll {
    # D53: i moduli che chiamano Get-Config (Card, MemoriaRepo, Sessioni) leggono impostazioni.json dalla cartella dati: non quella vera di chi lancia i test.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Memoria.psm1') -Force
    $script:Repo = Split-Path -Parent $PSScriptRoot
    # il massimo utile per il testo della descrizione lo dice Ado.psm1 (Get-AdoLimiteTestoPr): qui un numero qualsiasi
    $script:Limit = 4000

    function Lesson($Role, $N, $Situation = 's', $WhatToDo = 'c', $Why = 'p', $Card = '12') {
        ConvertTo-LessonText -Id ('{0}-{1:000}' -f $Role, $N) -Situation $Situation -WhatToDo $WhatToDo -Why $Why -Card $Card
    }
}

Describe 'Config' {
    It 'il tetto della memoria sta in limiti.json, 25 lezioni per file' {
        $limits = Get-Content (Join-Path $script:Repo 'config/limiti.json') -Raw | ConvertFrom-Json
        $limits.memoryCap | Should -Be 25
    }
}

Describe 'Formato della lezione' {
    It 'il blocco e un titolo con l id e quattro righe: Situazione, Cosa fare, Perche, Card' {
        $t = ConvertTo-LessonText -Id 'dev-003' -Situation 'Il test non parte' -WhatToDo 'Lancia prima il restore' -Why 'Senza pacchetti fallisce' -Card '57'
        $t | Should -Be "### dev-003`n- Situazione: Il test non parte`n- Cosa fare: Lancia prima il restore`n- Perché: Senza pacchetti fallisce`n- Card: 57"
    }

    It 'un file si legge in lezioni con id, ruolo, numero, campi e testo del blocco' {
        $file = (Lesson dev 1 'prima') + "`n`n" + (Lesson dev 2 'seconda') + "`n"
        $l = @(Read-Lessons $file)
        $l.Count | Should -Be 2
        $l[1].Id | Should -Be 'dev-002'
        $l[1].Role | Should -Be 'dev'
        $l[1].Numero | Should -Be 2
        $l[1].Situation | Should -Be 'seconda'
        $l[1].WhatToDo | Should -Be 'c'
        $l[1].Why | Should -Be 'p'
        $l[1].Card | Should -Be '12'
        $l[1].Text | Should -Be (Lesson dev 2 'seconda')
    }

    It 'un testo vuoto o nullo non ha lezioni' {
        @(Read-Lessons $null).Count | Should -Be 0
        @(Read-Lessons "`n`n").Count | Should -Be 0
    }
}

Describe 'Validazione dei campi' {
    It 'una lezione completa non ha errori' {
        @(Test-LessonFields @{ situation = 'a'; whatToDo = 'b'; why = 'c'; card = '9' }).Count | Should -Be 0
    }

    It 'un campo mancante o vuoto e un errore che lo nomina' {
        $e = @(Test-LessonFields ([pscustomobject]@{ situation = 'a'; whatToDo = '   '; card = '9' }))
        $e.Count | Should -Be 2
        ($e -join ' ') | Should -BeLike '*whatToDo*'
        ($e -join ' ') | Should -BeLike '*why*'
    }

    It 'un campo su piu righe e rifiutato: il formato ha una riga per campo' {
        $e = @(Test-LessonFields @{ situation = "a`nb"; whatToDo = 'b'; why = 'c'; card = '9' })
        $e.Count | Should -Be 1
        $e[0] | Should -BeLike '*situation*'
    }
}

Describe 'Id progressivo' {
    It 'senza lezioni parte da 001' {
        Get-NextLessonId -Role 'dev' -Texts @() | Should -Be 'dev-001'
    }

    It 'e il massimo di tutti i file del ruolo piu uno, anche con buchi' {
        $a = (Lesson dev 1) + "`n`n" + (Lesson dev 7)
        $b = Lesson dev 3
        Get-NextLessonId -Role 'dev' -Texts @($a, $b) | Should -Be 'dev-008'
    }

    It 'non conta le lezioni degli altri ruoli' {
        Get-NextLessonId -Role 'reviewer' -Texts @((Lesson dev 9), (Lesson reviewer 2)) | Should -Be 'reviewer-003'
    }

    It 'un testo nullo (file assente) non conta' {
        Get-NextLessonId -Role 'dev' -Texts @($null, (Lesson dev 1)) | Should -Be 'dev-002'
    }
}

Describe 'Tetto' {
    It 'con 24 lezioni ce n e posto per un altra, con 25 no' {
        $n = { param($k) (@(1..$k | ForEach-Object { Lesson dev $_ }) -join "`n`n") }
        Test-MemoryFull -Text (& $n 24) -Cap 25 | Should -BeFalse
        Test-MemoryFull -Text (& $n 25) -Cap 25 | Should -BeTrue
        Test-MemoryFull -Text $null -Cap 25 | Should -BeFalse
    }
}

Describe 'Modifica del testo di un file' {
    BeforeEach {
        $script:File = (Lesson dev 1 'uno') + "`n`n" + (Lesson dev 2 'due') + "`n"
    }

    It 'aggiunge in fondo, con una riga vuota fra i blocchi e a capo finale' {
        $new = Add-LessonToText -Text $script:File -Lesson (Lesson dev 3 'tre')
        $new | Should -Be ((Lesson dev 1 'uno') + "`n`n" + (Lesson dev 2 'due') + "`n`n" + (Lesson dev 3 'tre') + "`n")
    }

    It 'aggiunge a un file vuoto o assente' {
        Add-LessonToText -Text $null -Lesson (Lesson dev 1) | Should -Be ((Lesson dev 1) + "`n")
    }

    It 'sostituisce il blocco con quell id e lascia gli altri' {
        $new = Set-LessonInText -Text $script:File -Id 'dev-002' -Lesson (Lesson dev 2 'DUE CORRETTA')
        $l = @(Read-Lessons $new)
        $l.Count | Should -Be 2
        $l[0].Situation | Should -Be 'uno'
        $l[1].Situation | Should -Be 'DUE CORRETTA'
    }

    It 'toglie il blocco con quell id' {
        $new = Remove-LessonFromText -Text $script:File -Id 'dev-001'
        $l = @(Read-Lessons $new)
        $l.Count | Should -Be 1
        $l[0].Id | Should -Be 'dev-002'
    }

    It 'un id che nel testo non c e restituisce null: chi chiama decide l errore' {
        Set-LessonInText -Text $script:File -Id 'dev-009' -Lesson (Lesson dev 9) | Should -BeNullOrEmpty
        Remove-LessonFromText -Text $script:File -Id 'dev-009' | Should -BeNullOrEmpty
    }

    It 'togliere l ultima lezione lascia un testo vuoto' {
        $only = (Lesson dev 1) + "`n"
        Remove-LessonFromText -Text $only -Id 'dev-001' | Should -Be ''
    }
}

Describe 'In prova o stabile' {
    It 'una lezione identica su develop e stabile, una nuova o cambiata e in prova' {
        $develop = (Lesson dev 1 'uguale') + "`n`n" + (Lesson dev 2 'vecchia') + "`n"
        $inTrial = (Lesson dev 1 'uguale') + "`n`n" + (Lesson dev 2 'cambiata') + "`n`n" + (Lesson dev 3 'new') + "`n"
        $l = @(Get-LessonsWithLabel -Develop $develop -InTrial $inTrial)
        $l.Count | Should -Be 3
        $l[0].InTrial | Should -BeFalse
        $l[1].InTrial | Should -BeTrue
        $l[1].Situation | Should -Be 'cambiata'
        $l[2].InTrial | Should -BeTrue
    }

    It 'se il ramo in prova non c e (null) si usa develop e niente e in prova' {
        $l = @(Get-LessonsWithLabel -Develop (Lesson dev 1) -InTrial $null)
        $l.Count | Should -Be 1
        $l[0].InTrial | Should -BeFalse
    }

    It 'una lezione tolta sul ramo in prova non si mostra piu' {
        $develop = (Lesson dev 1) + "`n`n" + (Lesson dev 2)
        $inTrial = Lesson dev 2
        $l = @(Get-LessonsWithLabel -Develop $develop -InTrial $inTrial)
        $l.Count | Should -Be 1
        $l[0].Id | Should -Be 'dev-002'
    }

    It 'un file che esiste solo sul ramo in prova ha tutte le lezioni in prova' {
        $l = @(Get-LessonsWithLabel -Develop $null -InTrial (Lesson dev 1))
        $l[0].InTrial | Should -BeTrue
    }

    It 'il confronto con develop distingue le maiuscole: una lezione che cambia solo di maiuscole e in prova' {
        $l = @(Get-LessonsWithLabel -Develop (Lesson dev 1 'Uguale') -InTrial (Lesson dev 1 'uguale'))
        $l[0].InTrial | Should -BeTrue
    }

    It 'il testo per la lettura marca il titolo con (in prova) e non le stabili' {
        $l = @(Get-LessonsWithLabel -Develop (Lesson dev 1) -InTrial ((Lesson dev 1) + "`n`n" + (Lesson dev 2)))
        $t = ConvertTo-LessonsText $l
        $t | Should -BeLike "*### dev-001`n*"
        $t | Should -BeLike "*### dev-002 (in prova)`n*"
    }
}

Describe 'Il brief con la memoria (D46)' {
    BeforeAll {
        function File($Name, $Develop = $null, $InTrial = $null) { [pscustomobject]@{ Name = $Name; Develop = $Develop; InTrial = $InTrial } }
    }

    It 'senza lezioni il brief resta identico: nessuna sezione Memoria' {
        New-BriefWithMemory -Brief "# Dev`ncorpo`n" -File @() | Should -BeExactly "# Dev`ncorpo`n"
        New-BriefWithMemory -Brief "# Dev`ncorpo`n" -File @((File 'comune'), (File 'Acme.AI' '' $null)) | Should -BeExactly "# Dev`ncorpo`n"
    }

    It 'dopo il brief vengono le lezioni di comune, poi quelle del repo, ognuna con il suo titolo' {
        $t = New-BriefWithMemory -Brief '# Dev' -File @((File 'Acme.AI' (Lesson dev 2 'del repo')), (File 'comune' (Lesson dev 1 'di tutti')))
        $iBrief = $t.IndexOf('# Dev'); $iMem = $t.IndexOf('# Memoria'); $commonIndex = $t.IndexOf('di tutti'); $iRepo = $t.IndexOf('del repo')
        $iBrief | Should -Be 0
        $iMem | Should -BeGreaterThan $iBrief
        $commonIndex | Should -BeGreaterThan $iMem
        $iRepo | Should -BeGreaterThan $commonIndex
        $t | Should -BeLike '*## Lezioni comuni*'
        $t | Should -BeLike '*## Lezioni del repo Acme.AI*'
    }

    It 'una lezione in prova ha l etichetta nel titolo, una stabile no' {
        $t = New-BriefWithMemory -Brief '# Dev' -File @((File 'comune' (Lesson dev 1) ((Lesson dev 1) + "`n`n" + (Lesson dev 2))))
        $t | Should -BeLike "*### dev-001`n*"
        $t | Should -BeLike "*### dev-002 (in prova)`n*"
    }

    It 'un file senza lezioni non lascia il suo titolo; l altro resta' {
        $t = New-BriefWithMemory -Brief '# Dev' -File @((File 'comune' $null), (File 'Acme.AI' (Lesson dev 1)))
        $t | Should -Not -BeLike '*## Lezioni comuni*'
        $t | Should -BeLike '*## Lezioni del repo Acme.AI*'
    }

    It 'se il ramo in prova ha tolto una lezione di develop non si mostra' {
        $t = New-BriefWithMemory -Brief '# Dev' -File @((File 'comune' ((Lesson dev 1 'tolta') + "`n`n" + (Lesson dev 2 'resta')) (Lesson dev 2 'resta')))
        $t | Should -Not -BeLike '*tolta*'
        $t | Should -BeLike '*resta*'
    }
}

Describe 'Descrizione della PR della memoria' {
    It 'oltre il limite di Azure DevOps tronca le lezioni in prova, prima le piu vecchie, e lo dice' {
        $long = 'x' * 150
        $l = @(1..60 | ForEach-Object { Read-Lessons (Lesson dev $_ $long) })
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial $l
        $d.Length | Should -BeLessOrEqual 4000
        $d | Should -BeLike '*dev-060*'
        $d | Should -Not -BeLike '*dev-001:*'
        $d | Should -BeLike '*non elencate*'
    }

    It 'il limite e quello ricevuto: con 600 caratteri la descrizione sta in 600 e dice quante lezioni ha omesso' {
        $l = @(1..20 | ForEach-Object { Read-Lessons (Lesson dev $_ ('x' * 100)) })
        $d = New-MemoryPrDescription -Limit 600 -LessonsInTrial $l
        $d.Length | Should -BeLessOrEqual 600
        $d | Should -BeLike '*non elencate*600 caratteri*'
        $d | Should -BeLike '*dev-020*'
    }

    It 'sotto il limite non tronca e non dice niente' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @(Read-Lessons (Lesson dev 1 'breve'))
        $d | Should -Not -BeLike '*non elencate*'
    }

    It 'troncando tiene sempre le note di conflitto' {
        $l = @(1..60 | ForEach-Object { Read-Lessons (Lesson dev $_ ('y' * 150)) })
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial $l -Conflicts @('Card 5: contraddice D40', 'Card 8: contraddice il brief')
        $d.Length | Should -BeLessOrEqual 4000
        @(Get-ConflictNote $d).Count | Should -Be 2
    }

    It 'le note di conflitto identiche non si ripetono' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Conflicts @('Card 5: stessa', 'Card 5: stessa', 'Card 6: altra')
        @(Get-ConflictNote $d).Count | Should -Be 2
    }

    It 'elenca le lezioni in prova con id e situazione' {
        $l = @(Get-LessonsWithLabel -Develop $null -InTrial (Lesson dev 1 'Il test non parte'))
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial $l
        $d | Should -BeLike '*dev-001*Il test non parte*'
    }

    It 'senza lezioni dice che non ce ne sono' {
        New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() | Should -BeLike '*nessuna*'
    }

    It 'le note di conflitto ci sono e si rileggono dalla descrizione, una per riga' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Conflicts @('Card 5: la correzione contraddice D40', 'Card 8: contraddice il brief')
        $d | Should -BeLike '*Card 5: la correzione contraddice D40*'
        $notes = @(Get-ConflictNote $d)
        $notes.Count | Should -Be 2
        $notes[1] | Should -Be 'Card 8: contraddice il brief'
    }

    It 'senza note di conflitto la descrizione non ha la sezione e non si rilegge niente' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @()
        $d | Should -Not -BeLike '*onflitt*'
        @(Get-ConflictNote $d).Count | Should -Be 0
        @(Get-ConflictNote $null).Count | Should -Be 0
    }

    It 'una nota su piu righe diventa una riga sola' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Conflicts @("una`ndue")
        @(Get-ConflictNote $d)[0] | Should -Be 'una due'
    }
}

Describe 'Riassunto del registro dell apprendimento' {
    BeforeAll {
        # una riga come la leggerebbe Get-RigheApprendimento (data come stringa ISO o come datetime, ConvertFrom-Json fa il secondo)
        function Line($Data, $Card, [string]$Type, [string]$Role, [string]$Lesson = $null, [string]$Outcome = $null) {
            [pscustomobject]@{ data = $Data; card = $Card; repo = 'Acme.AI'; type = $Type; role = $Role; reason = 'm'; lesson = $Lesson; outcome = $Outcome }
        }
        function Utc([string]$T) { [datetime]::Parse($T, [cultureinfo]::InvariantCulture, 'AdjustToUniversal') }
        $script:Now = Utc '2026-11-20T12:00:00Z'
    }

    It 'conta per ruolo e per settimana blocchi, on-hold, correzioni e lezioni applicate' {
        $lines = @(
            (Line '2026-11-17T08:00:00Z' 5 'blocco' 'dev'), (Line '2026-11-18T08:00:00Z' 5 'blocco' 'dev')
            (Line '2026-11-18T09:00:00Z' 6 'onHold' 'dev'), (Line '2026-11-19T09:00:00Z' 6 'correzione' 'dev')
            (Line '2026-11-19T10:00:00Z' 7 'lezioneApplicata' 'dev' 'dev-001'), (Line '2026-11-19T11:00:00Z' 8 'blocco' 'reviewer'))
        $r = Get-LearningDigest -Lines $lines -Now $script:Now
        $dev = @($r.Lines | Where-Object Role -eq 'dev')
        $dev.Count | Should -Be 1
        $dev[0].Blocks | Should -Be 2
        $dev[0].OnHold | Should -Be 1
        $dev[0].Corrections | Should -Be 1
        $dev[0].AppliedLessons | Should -Be 1
        $revision = @($r.Lines | Where-Object Role -eq 'reviewer')
        $revision[0].Blocks | Should -Be 1
        $revision[0].OnHold | Should -Be 0
    }

    It 'la settimana e ISO e comincia il lunedi: la domenica sta con la settimana prima, il lunedi con la nuova' {
        $lines = @((Line '2026-11-22T23:59:00Z' 1 'blocco' 'dev'), (Line '2026-11-23T00:01:00Z' 2 'blocco' 'dev'))
        $r = Get-LearningDigest -Lines $lines -Now (Utc '2026-11-25T12:00:00Z')
        @($r.Lines).Count | Should -Be 2
        $r.Lines[0].Monday | Should -Be '2026-11-23'
        $r.Lines[0].Week | Should -Be '2026-W48'
        $r.Lines[1].Monday | Should -Be '2026-11-16'
        $r.Lines[1].Week | Should -Be '2026-W47'
    }

    It 'a cavallo d anno la settimana ISO e quella del lunedi (3 gennaio 2027 e la W53 del 2026)' {
        $r = Get-LearningDigest -Lines @(Line '2027-01-03T10:00:00Z' 1 'blocco' 'dev') -Now (Utc '2027-01-05T00:00:00Z')
        $r.Lines[0].Monday | Should -Be '2026-12-28'
        $r.Lines[0].Week | Should -Be '2026-W53'
    }

    It 'la data puo essere un datetime, come la restituisce ConvertFrom-Json' {
        $r = Get-LearningDigest -Lines @(Line (Utc '2026-11-18T08:00:00Z') 1 'blocco' 'dev') -Now $script:Now
        $r.Lines[0].Blocks | Should -Be 1
    }

    It 'le righe di tipo sconosciuto, senza ruolo o con la data illeggibile si ignorano' {
        $lines = @((Line '2026-11-18T08:00:00Z' 1 'altro' 'dev'), (Line '2026-11-18T08:00:00Z' 2 'blocco' ''), (Line 'ieri' 3 'blocco' 'dev'), (Line $null 4 'blocco' 'dev')
            (Line '2026-11-18T08:00:00Z' 5 'blocco' 'dev'))
        $r = Get-LearningDigest -Lines $lines -Now $script:Now
        @($r.Lines).Count | Should -Be 1
        $r.Lines[0].Blocks | Should -Be 1
    }

    It 'tiene le N settimane intere prima di quella in corso e quella in corso (la finestra e N+1 settimane ISO)' {
        # lunedi della settimana in corso: 2026-11-16
        $lines = @((Line '2026-11-18T08:00:00Z' 1 'blocco' 'dev'), (Line '2026-11-04T08:00:00Z' 2 'blocco' 'dev'), (Line '2026-10-20T08:00:00Z' 3 'blocco' 'dev'), (Line '2026-10-14T08:00:00Z' 4 'blocco' 'dev'), (Line '2026-09-01T08:00:00Z' 5 'blocco' 'dev'))
        @((Get-LearningDigest -Lines $lines -Now $script:Now -Weeks 4).Lines).Count | Should -Be 3
        @((Get-LearningDigest -Lines $lines -Now $script:Now -Weeks 8).Lines).Count | Should -Be 4
        @((Get-LearningDigest -Lines $lines -Now $script:Now -Weeks 2).Lines).Count | Should -Be 2
    }

    It 'senza -Settimane la finestra e la costante del modulo (4), la stessa per vista e PR' {
        $r = Get-LearningDigest -Lines @() -Now $script:Now
        $r.Weeks | Should -Be 4
        $r.Window | Should -Be 'ultime 4 settimane intere piu quella in corso'
    }

    It 'una riga con la card non numerica o vuota si salta come una riga non JSON: le altre si contano' {
        $lines = @((Line '2026-11-18T08:00:00Z' 'abc' 'blocco' 'dev'), (Line '2026-11-18T08:00:00Z' '' 'blocco' 'dev'), (Line '2026-11-18T08:00:00Z' $null 'onHold' 'dev')
            (Line '2026-11-18T08:00:00Z' 'x' 'lezioneApplicata' 'dev' 'dev-001'), (Line '2026-11-18T08:00:00Z' 5 'blocco' 'dev'), (Line '2026-11-18T08:00:00Z' '6' 'blocco' 'dev'))
        $r = Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons @{ 'dev-001' = 3 }
        @($r.Lines).Count | Should -Be 1
        $r.Lines[0].Blocks | Should -Be 2
        $r.Lines[0].OnHold | Should -Be 0
        @($r.Avoided).Count | Should -Be 0
    }

    It 'senza righe il riassunto e vuoto e non lancia' {
        $r = Get-LearningDigest -Lines @() -Now $script:Now
        @($r.Lines).Count | Should -Be 0
        @($r.Avoided).Count | Should -Be 0
        @((Get-LearningDigest -Lines $null -Now $script:Now).Lines).Count | Should -Be 0
    }

    It 'una lezione ha evitato un blocco se applicata su un altra card di quella d origine, in una sessione non bloccata e senza uno stop dopo' {
        $known = @{ 'dev-001' = 3; 'dev-002' = 3; 'dev-003' = 3; 'dev-004' = 3; 'dev-005' = 3; 'dev-006' = 3; 'dev-007' = 3; 'dev-008' = 3; 'dev-009' = 3 }
        $lines = @(
            (Line '2026-11-18T08:00:00Z' 5 'lezioneApplicata' 'dev' 'dev-001' 'finito')
            (Line '2026-11-18T08:00:00Z' 3 'lezioneApplicata' 'dev' 'dev-002' 'finito')
            (Line '2026-11-18T08:00:00Z' 9 'lezioneApplicata' 'dev' 'dev-003' 'bloccato')
            (Line '2026-11-18T08:00:00Z' 10 'lezioneApplicata' 'dev' 'dev-004' 'bivio')
            (Line '2026-11-18T08:00:00Z' 11 'lezioneApplicata' 'dev' 'dev-005' 'finito'), (Line '2026-11-18T10:00:00Z' 11 'onHold' 'dev')
            (Line '2026-11-18T08:00:00Z' 12 'lezioneApplicata' 'dev' 'dev-006' 'finito'), (Line '2026-11-18T10:00:00Z' 12 'blocco' 'reviewer')
            (Line '2026-11-18T08:00:00Z' 13 'lezioneApplicata' 'dev' 'dev-007'), (Line '2026-11-18T07:00:00Z' 13 'blocco' 'dev')
            (Line '2026-11-18T08:00:00Z' 14 'lezioneApplicata' 'dev' 'dev-008' 'finito'), (Line '2026-11-18T10:00:00Z' 14 'correzione' 'dev')
            (Line '2026-11-18T08:00:00Z' 15 'lezioneApplicata' 'dev' 'dev-009' 'finito'), (Line '2026-11-18T10:00:00Z' 15 'blocco' 'dev'))
        $e = @((Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons $known).Avoided)
        # 001: tutto in regola; 002: e la card d'origine; 003 e 004: la sessione e finita bloccata o in bivio; 005: onHold dopo;
        # 006: il blocco dopo e di un altro ruolo; 007: il blocco e prima e senza esito la sessione non risulta bloccata;
        # 008: la correzione dopo e il fallimento che la lezione doveva evitare; 009: blocco dopo
        @($e | ForEach-Object { $_.Lesson } | Sort-Object) | Should -Be @('dev-001', 'dev-006', 'dev-007')
    }

    It 'una lezione di cui non si conosce l origine, o senza lezioni conosciute, non conta come evitata' {
        $lines = @(Line '2026-11-18T08:00:00Z' 5 'lezioneApplicata' 'dev' 'dev-001' 'finito')
        @((Get-LearningDigest -Lines $lines -Now $script:Now).Avoided).Count | Should -Be 0
        @((Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons @{ 'dev-002' = 3 }).Avoided).Count | Should -Be 0
        @((Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons @{ 'dev-001' = 5 }).Avoided).Count | Should -Be 0
    }

    It 'lo stop e dello stesso ruolo e della stessa card: un blocco dopo su un altra card o di un altro ruolo non conta' {
        $lines = @((Line '2026-11-18T08:00:00Z' 5 'lezioneApplicata' 'dev' 'dev-001' 'finito'), (Line '2026-11-18T10:00:00Z' 6 'blocco' 'dev'), (Line '2026-11-18T10:00:00Z' 5 'correzione' 'reviewer'))
        @((Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons @{ 'dev-001' = 3 }).Avoided).Count | Should -Be 1
    }

    It 'con un registro grande il calcolo e lineare: migliaia di righe in pochi secondi' {
        $lines = @(foreach ($n in 1..2500) {
                Line '2026-11-18T08:00:00Z' $n 'lezioneApplicata' 'dev' ('dev-{0:000}' -f ($n % 50 + 1)) 'finito'
                Line '2026-11-18T09:00:00Z' $n 'blocco' 'reviewer'
                Line '2026-11-18T09:00:00Z' ($n + 5000) 'onHold' 'dev' })
        $known = @{}; foreach ($k in 1..50) { $known[('dev-{0:000}' -f $k)] = 9999 }
        $time = Measure-Command { $script:Big = Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons $known }
        $time.TotalSeconds | Should -BeLessThan 5
        @($script:Big.Avoided).Count | Should -Be 50
    }

    It 'la stessa lezione su piu card si raggruppa e le card si elencano una volta' {
        $lines = @((Line '2026-11-18T08:00:00Z' 5 'lezioneApplicata' 'dev' 'dev-001'), (Line '2026-11-18T09:00:00Z' 5 'lezioneApplicata' 'dev' 'dev-001')
            (Line '2026-11-19T08:00:00Z' 8 'lezioneApplicata' 'dev' 'dev-001'))
        $e = @((Get-LearningDigest -Lines $lines -Now $script:Now -KnownLessons @{ 'dev-001' = 3 }).Avoided)
        $e.Count | Should -Be 1
        $e[0].Role | Should -Be 'dev'
        @($e[0].Card) | Should -Be @(5, 8)
    }

    It 'una lezione applicata senza id non entra fra quelle che hanno evitato un blocco' {
        $e = @((Get-LearningDigest -Lines @(Line '2026-11-18T08:00:00Z' 5 'lezioneApplicata' 'dev' '') -Now $script:Now).Avoided)
        $e.Count | Should -Be 0
    }
}

Describe 'Le lezioni conosciute e la cache del riassunto' {
    It 'le lezioni conosciute sono id -> card d origine, per tutte le lezioni, stabili o in prova; l origine illeggibile non entra' {
        $l = @(Read-Lessons ((Lesson dev 1 's' 'c' 'p' '5') + "`n`n" + (Lesson dev 2 's' 'c' 'p' 'boh') + "`n`n" + (Lesson reviewer 1 's' 'c' 'p' ' 7 ')))
        $c = ConvertTo-KnownLessons $l
        $c['dev-001'] | Should -Be 5
        $c['reviewer-001'] | Should -Be 7
        $c.ContainsKey('dev-002') | Should -BeFalse
        (ConvertTo-KnownLessons $null).Count | Should -Be 0
    }

    It 'il riassunto si ricalcola solo se la chiave cambia' {
        $script:Computations = 0; $cache = @{}
        $compute = { param($x) $script:Computations++; "$x$script:Computations" }
        Get-DigestFromCache $cache 'a' $compute @('v') | Should -Be 'v1'
        Get-DigestFromCache $cache 'a' $compute @('v') | Should -Be 'v1'
        Get-DigestFromCache $cache 'b' $compute @('v') | Should -Be 'v2'
        Get-DigestFromCache @{} 'b' $compute @('v') | Should -Be 'v3'
        $script:Computations | Should -Be 3
    }
}
Describe 'Il riassunto nella descrizione della PR della memoria' {
    BeforeAll {
        function Line($Data, $Card, [string]$Type, [string]$Role, [string]$Lesson = $null, [string]$Outcome = $null) {
            [pscustomobject]@{ data = $Data; card = $Card; repo = 'r'; type = $Type; role = $Role; reason = 'm'; lesson = $Lesson; outcome = $Outcome }
        }
        $script:Now = [datetime]::Parse('2026-11-20T12:00:00Z', [cultureinfo]::InvariantCulture, 'AdjustToUniversal')
        $script:Summary = Get-LearningDigest -Weeks 4 -Now $script:Now -KnownLessons @{ 'dev-003' = 1 } -Lines @(
            (Line '2026-11-18T08:00:00Z' 5 'blocco' 'dev'), (Line '2026-11-11T08:00:00Z' 6 'blocco' 'dev'), (Line '2026-11-18T09:00:00Z' 6 'correzione' 'reviewer')
            (Line '2026-11-18T10:00:00Z' 7 'lezioneApplicata' 'dev' 'dev-003'))
    }

    It 'ha i totali per ruolo delle settimane e le lezioni che hanno evitato un blocco' {
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Digest $script:Summary
        $d | Should -BeLike '*## Apprendimento (ultime 4 settimane intere piu quella in corso)*'
        $d | Should -BeLike '*dev: 2 blocchi, 0 on-hold, 0 correzioni, 1 lezioni applicate*'
        $d | Should -BeLike '*reviewer: 0 blocchi, 0 on-hold, 1 correzioni, 0 lezioni applicate*'
        $d | Should -BeLike '*dev-003*card 7*'
    }

    It 'senza riassunto o con un riassunto vuoto la descrizione e quella di prima' {
        $senza = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @()
        New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Digest $null | Should -Be $senza
        New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Digest (Get-LearningDigest -Lines @() -Now $script:Now) | Should -Be $senza
        $senza | Should -Not -BeLike '*Apprendimento*'
    }

    It 'sta nel limite: prima le note di conflitto, poi le lezioni in prova, il riassunto solo con lo spazio che resta' {
        $l = @(1..60 | ForEach-Object { Read-Lessons (Lesson dev $_ ('y' * 150)) })
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial $l -Conflicts @('Card 5: contraddice D40', 'Card 8: contraddice il brief') -Digest $script:Summary
        $d.Length | Should -BeLessOrEqual 4000
        @(Get-ConflictNote $d).Count | Should -Be 2
        $d | Should -BeLike '*dev-060*'
    }

    It 'un riassunto enorme non fa sforare il limite ne perdere le note di conflitto' {
        $lines = @(1..300 | ForEach-Object { Line '2026-11-18T08:00:00Z' $_ 'lezioneApplicata' 'dev' ('dev-{0:000}' -f $_) })
        $known = @{}; foreach ($n in 1..300) { $known[('dev-{0:000}' -f $n)] = 9999 }
        $big = Get-LearningDigest -Lines $lines -Now $script:Now -Weeks 4 -KnownLessons $known
        $d = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @(Read-Lessons (Lesson dev 1 'breve')) -Conflicts @('Card 5: contraddice D40') -Digest $big
        $d.Length | Should -BeLessOrEqual 4000
        @(Get-ConflictNote $d).Count | Should -Be 1
        $d | Should -BeLike '*dev-001: breve*'
    }
}

# ---- il comando memoria.ps1: git vero su repo finti in TestDrive, Azure DevOps solo Mock ---------------------------

Describe 'memoria.ps1' {
    BeforeAll {
        foreach ($m in 'Comune', 'Config', 'Ado', 'Card', 'Worktree', 'MemoriaRepo', 'Stato') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Global }
        $script:PsMemory1 = Join-Path $script:Repo 'src/memoria.ps1'
        # Le funzioni del comando: lo script non esegue niente se lo si carica con il punto.
        . $script:PsMemory1

        # Il registro dell'apprendimento si legge dalla cartella dati: mai quella vera dell'utente.
        $script:DataBefore = $env:ATTREZZI_DATI
        $env:GIT_AUTHOR_NAME = 'Test'; $env:GIT_AUTHOR_EMAIL = 'test@example.invalid'
        $env:GIT_COMMITTER_NAME = 'Test'; $env:GIT_COMMITTER_EMAIL = 'test@example.invalid'
        function g([string]$Folder, [string[]]$Arguments) {
            $out = & git -C $Folder @Arguments 2>&1
            if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') fallito: $out" }
            $out
        }
        # Un file su un ramo di origin, passando da un altro clone: la copia sorgente resta indietro come nella realta.
        function Add-OnBranch([string]$Branch, [string]$Path, [string]$Text) {
            $other = Join-Path $script:Base ('altra-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            & git clone $script:Origin $other 2>&1 | Out-Null
            g $other 'checkout', $Branch | Out-Null
            $p = Join-Path $other $Path
            New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
            [IO.File]::WriteAllText($p, $Text)
            g $other 'add', '-A' | Out-Null
            g $other 'commit', '-m', "aggiunge $Path" | Out-Null
            g $other 'push', 'origin', $Branch | Out-Null
        }
        function Add-SuDevelop([string]$Path, [string]$Text) { Add-OnBranch 'develop' $Path $Text }
        function Get-DaOrigin([string]$Ref, [string]$Path) {
            # git scrive UTF-8: con la tabella della console le lettere accentate si leggerebbero storte
            $prima = [Console]::OutputEncoding; [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
            try { $r = & git -C $script:Origin show "${Ref}:$Path" 2>&1 } finally { [Console]::OutputEncoding = $prima }
            if ($LASTEXITCODE -ne 0) { return $null }
            (@($r) -join "`n")
        }
        function Test-BranchOnOrigin { (& git -C $script:Origin branch --list 'memoria/in-prova' 2>&1 | Out-String).Trim() -ne '' }
        function Get-TestFields($S = 'Il test non parte', $C = 'Lancia prima il restore', $P = 'Senza pacchetti fallisce', $Card = '57') {
            [pscustomobject]@{ situation = $S; whatToDo = $C; why = $P; card = $Card }
        }
        # Le PR della memoria come le restituisce Get-AdoPrDelRamo: la attiva, o una chiusa su un commit.
        function Set-ActivePr { $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'active'; SourceCommit = $null }) }
        function Set-PrClosedOn([string]$State = 'abandoned') {
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = $State; SourceCommit = (g $script:Origin 'rev-parse', 'memoria/in-prova') })
        }
        # Il progetto e il repo di Azure DevOps sono quelli del repo della memoria: un Mock che non li controlla lascerebbe
        # passare una chiamata verso il repo sbagliato.
        $script:AdoFilter = { $Project -eq 'DevOps.Agents' -and $Repo -eq 'DevOps.Agents' }
        $script:RepoA = 'Acme.AI'
        $script:RepoB = 'Acme.Workflow'
    }

    BeforeEach {
        $script:Base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Origin = Join-Path $script:Base 'origin.git'
        $script:Source = Join-Path $script:Base 'sorgente'
        New-Item -ItemType Directory $script:Base | Out-Null
        & git init --bare -b develop $script:Origin 2>&1 | Out-Null
        & git clone $script:Origin $script:Source 2>&1 | Out-Null
        g $script:Source 'checkout', '-b', 'develop' | Out-Null
        Set-Content (Join-Path $script:Source 'LEGGIMI.md') 'prova'
        g $script:Source 'add', '-A' | Out-Null
        g $script:Source 'commit', '-m', 'iniziale' | Out-Null
        g $script:Source 'push', '-u', 'origin', 'develop' | Out-Null

        $script:Wt = Join-Path $script:Base 'wt/memoria'
        $script:Ctx = New-MemoryContext -Worktree $script:Wt -Source $script:Source
        $script:Ctx.MutexHoldSeconds = 5

        $script:Data = Join-Path $script:Base 'dati'
        $env:ATTREZZI_DATI = $script:Data
        $global:PrFake = @()
        $global:FakeDescription = ''
        # Senza il filtro giusto ogni chiamata fallisce.
        Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw "Get-AdoPrDelRamo chiamata con parametri inattesi: $Project / $Repo / $Branch" }
        Mock Get-AdoBranchPr -ModuleName MemoriaRepo { $global:PrFake } -ParameterFilter { $Project -eq 'DevOps.Agents' -and $Repo -eq 'DevOps.Agents' -and $Branch -eq 'memoria/in-prova' }
        Mock New-AdoPr { throw 'New-AdoPr chiamata con parametri inattesi' }
        Mock New-AdoPr { 7 } -ParameterFilter { $Project -eq 'DevOps.Agents' -and $Repo -eq 'DevOps.Agents' -and $Branch -eq 'memoria/in-prova' }
        Mock Get-AdoPrDescription { throw 'Get-AdoDescrizionePr chiamata con parametri inattesi' }
        Mock Get-AdoPrDescription { $global:FakeDescription } -ParameterFilter $script:AdoFilter
        Mock Set-AdoPrDescription { throw 'Set-AdoDescrizionePr chiamata con parametri inattesi' }
        Mock Set-AdoPrDescription { } -ParameterFilter $script:AdoFilter
        Mock Add-CardComment { 99 }
    }
    AfterAll {
        Remove-Variable PrFake, FakeDescription -Scope Global -ErrorAction SilentlyContinue
        $env:ATTREZZI_DATI = $script:DataBefore
    }

    Context 'il riassunto dell apprendimento nella descrizione della PR' {
        It 'legge il registro dalla cartella dati e mette in descrizione i totali per ruolo' {
            Add-LearningLine -DataFolder $script:Data -Card 5 -Type 'blocco' -Role 'dev' -Reason 'm'
            Add-LearningLine -DataFolder $script:Data -Card 6 -Type 'lezioneApplicata' -Role 'dev' -Lesson 'dev-001'
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields))
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*## Apprendimento (ultime 4 settimane intere piu quella in corso)*dev: 1 blocchi, 0 on-hold, 0 correzioni, 1 lezioni applicate*dev-001 (dev): card 6*' }
        }

        It 'una lezione applicata sulla card da cui nasce non e fra quelle che hanno evitato un blocco (la card d origine di dev-001 e la 57)' {
            Add-LearningLine -DataFolder $script:Data -Card 57 -Type 'lezioneApplicata' -Role 'dev' -Lesson 'dev-001'
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields))
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*## Apprendimento*dev: 0 blocchi, 0 on-hold, 0 correzioni, 1 lezioni applicate*' -and $Description -notlike '*hanno evitato*' }
        }

        It 'la descrizione che arriva a New-AdoPr sta nel massimo che Ado.psm1 dice, anche con una lezione che da sola lo supera' {
            $huge = Get-TestFields ('x' * 4500)
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' $huge)
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description.Length -le (Get-AdoPrTextLimit) -and $Description -like '*non elencate*' }
        }

        It 'senza registro la descrizione esce senza riassunto' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields))
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*dev-001*' -and $Description -notlike '*Apprendimento*' }
        }

        It 'con un registro che non si legge la lezione si scrive lo stesso e la descrizione esce senza riassunto' {
            # una cartella al posto del file: aprirlo come file fallisce
            New-Item -ItemType Directory -Path (Join-Path $script:Data 'registro-apprendimento.jsonl') -Force | Out-Null
            $r = Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields)
            $r.Id | Should -Be 'dev-001'
            $r.PrError | Should -BeNullOrEmpty
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*dev-001*' -and $Description -notlike '*Apprendimento*' }
        }
    }

    Context 'scrivi' {
        It 'assegna l id, committa e pusha su memoria/in-prova, crea la PR e il worktree' {
            $r = Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields)
            $r.Id | Should -Be 'dev-001'
            $r.PrError | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:Wt '.git') | Should -BeTrue
            (g $script:Wt 'branch', '--show-current') | Should -Be 'memoria/in-prova'
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -BeLike '*### dev-001*'
            $f | Should -BeLike '*- Situazione: Il test non parte*'
            $f | Should -BeLike '*- Perché: Senza pacchetti fallisce*'
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Branch -eq 'memoria/in-prova' -and $Description -like '*dev-001*Il test non parte*' }
            Should -Invoke Set-AdoPrDescription -Times 0 -Exactly
        }

        It 'con la PR gia attiva riparte dal ramo remoto, non crea una PR nuova e ne aggiorna la descrizione' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Set-ActivePr
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda')).Id | Should -Be 'dev-002'
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -BeLike '*- Situazione: prima*'
            $f | Should -BeLike '*- Situazione: seconda*'
            Should -Invoke New-AdoPr -Times 1 -Exactly
            Should -Invoke Set-AdoPrDescription -Times 1 -Exactly -ParameterFilter { $Id -eq 7 -and $Description -like '*dev-001*prima*dev-002*seconda*' }
            (g $script:Origin 'rev-list', '--count', 'develop..memoria/in-prova') | Should -Be '2'
        }

        # Cambiato: prima la PR abbandonata faceva ripartire da develop e riusava dev-001. Ora l id non si riusa mai
        # (punto 6) e la PR chiusa si riconosce dal commit su cui e stata chiusa (punto 3).
        It 'con la PR abbandonata riparte da develop e forza il push, ma l id della lezione bocciata non si riusa' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'abbandonata'))
            Set-PrClosedOn 'abandoned'
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'nuova')).Id | Should -Be 'dev-002'
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -Not -BeLike '*abbandonata*'
            $f | Should -BeLike '*- Situazione: nuova*'
            (g $script:Origin 'rev-list', '--count', 'develop..memoria/in-prova') | Should -Be '1'
            Should -Invoke New-AdoPr -Times 2 -Exactly
        }

        It 'con la PR completata (anche a squash: la testa non e in develop) riparte da develop e forza il push' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'unita-con-squash'))
            Set-PrClosedOn 'completed'
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'dopo'))
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -Not -BeLike '*unita-con-squash*'
            (g $script:Origin 'rev-list', '--count', 'develop..memoria/in-prova') | Should -Be '1'
        }

        It 'a PR unita (le lezioni sono su develop) riparte da develop e prosegue la numerazione' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'unita'))
            g $script:Origin 'update-ref', 'refs/heads/develop', 'memoria/in-prova' | Out-Null
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'dopo')).Id | Should -Be 'dev-002'
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -BeLike '*- Situazione: unita*'
            $f | Should -BeLike '*- Situazione: dopo*'
        }

        It 'a PR unita con il ramo cancellato riparte da develop e prosegue la numerazione' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'unita'))
            g $script:Origin 'update-ref', 'refs/heads/develop', 'memoria/in-prova' | Out-Null
            g $script:Origin 'branch', '-D', 'memoria/in-prova' | Out-Null
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'dopo')).Id | Should -Be 'dev-002'
        }

        It 'se la PR non e mai nata (il push era riuscito) riparte dal ramo e la scrittura crea la PR: le lezioni non si buttano' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            $global:PrFake = @()   # nessuna PR, attiva o chiusa
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda')).Id | Should -Be 'dev-002'
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -BeLike '*- Situazione: prima*'
            $f | Should -BeLike '*- Situazione: seconda*'
            (g $script:Origin 'rev-list', '--count', 'develop..memoria/in-prova') | Should -Be '2'
            Should -Invoke New-AdoPr -Times 2 -Exactly
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*dev-001*prima*dev-002*seconda*' }
        }

        It 'una PR chiusa su un commit vecchio non copre le lezioni scritte dopo: si riparte dal ramo' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Set-ActivePr
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda'))
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'abandoned'; SourceCommit = (g $script:Origin 'rev-parse', 'memoria/in-prova~1') })
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'terza'))
            $f = Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'
            $f | Should -BeLike '*- Situazione: prima*'
            $f | Should -BeLike '*- Situazione: seconda*'
            $f | Should -BeLike '*- Situazione: terza*'
        }

        It 'un errore nel leggere le PR ferma la scrittura: niente push, niente forza, niente PR' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            $head = g $script:Origin 'rev-parse', 'memoria/in-prova'
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw 'rete giu' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            { Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda') } | Should -Throw '*rete giu*'
            (g $script:Origin 'rev-parse', 'memoria/in-prova') | Should -Be $head
            Should -Invoke New-AdoPr -Times 1 -Exactly
            Should -Invoke Set-AdoPrDescription -Times 0 -Exactly
        }

        It 'il push con --force-with-lease e respinto se nel frattempo un altro clone ha pushato sul ramo' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Set-PrClosedOn 'abandoned'   # si riparte da develop e si forza
            $otherClone = {
                param($c)
                Add-OnBranch 'memoria/in-prova' 'memoria/dev/altro.md' ((Lesson dev 9 'di un altro clone') + "`n")
                Write-MemoryFile (Join-Path $c.Worktree 'memoria/dev/comune.md') ((Lesson dev 2 'mia') + "`n")
            }
            { Save-MemoryChange $script:Ctx $otherClone 'chore(memoria): prova' $null } | Should -Throw '*push*'
            (Get-DaOrigin 'memoria/in-prova' 'memoria/dev/altro.md') | Should -BeLike '*di un altro clone*'
            Should -Invoke New-AdoPr -Times 1 -Exactly
        }

        It 'l id continua oltre le lezioni dello stesso ruolo negli altri file, anche su develop' {
            Add-SuDevelop "memoria/dev/$script:RepoA.md" (Lesson dev 4)
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields))
            Set-ActivePr
            (Invoke-WriteMemory $script:Ctx 'dev' $script:RepoB (Get-TestFields)).Id | Should -Be 'dev-006'
        }

        It 'l id non ripete quello di una lezione tolta da develop in un commit precedente' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 7) + "`n")
            Add-SuDevelop 'memoria/dev/comune.md' ''
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields)).Id | Should -Be 'dev-008'
        }

        It 'l id non ripete quello di una lezione tolta sul ramo in prova' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'una'))
            Set-ActivePr
            [void](Invoke-RemoveMemory $script:Ctx 'dev-001')
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'due')).Id | Should -Be 'dev-002'
        }

        It 'rifiuta un campo mancante o vuoto e non scrive niente' {
            { Invoke-WriteMemory $script:Ctx 'dev' 'comune' ([pscustomobject]@{ situation = 'a'; whatToDo = ''; card = '1' }) } |
                Should -Throw '*whatToDo*'
            Test-BranchOnOrigin | Should -BeFalse
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 0 -Exactly
            Should -Invoke New-AdoPr -Times 0 -Exactly
        }

        It 'rifiuta un ruolo che non e in ruoli.json' {
            { Invoke-WriteMemory $script:Ctx 'cuoco' 'comune' (Get-TestFields) } | Should -Throw "*cuoco*"
            Test-BranchOnOrigin | Should -BeFalse
        }

        It 'rifiuta un repo che non e comune ne un repo di mappa.json, anche per le maiuscole o un percorso' {
            foreach ($where in 'Repo.Inventato', 'acme.ai', '..\..\LEGGIMI') {
                { Invoke-WriteMemory $script:Ctx 'dev' $where (Get-TestFields) } | Should -Throw '*sconosciuto*'
            }
            Test-BranchOnOrigin | Should -BeFalse
        }

        It 'accetta un repo di mappa.json col nome esatto' {
            (Invoke-WriteMemory $script:Ctx 'dev' $script:RepoA (Get-TestFields)).Id | Should -Be 'dev-001'
        }

        It 'oltre il tetto rifiuta e chiede il consolidamento' {
            $script:Ctx.Cap = 3
            Add-SuDevelop 'memoria/dev/comune.md' (((1..3 | ForEach-Object { Lesson dev $_ }) -join "`n`n") + "`n")
            { Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields) } | Should -Throw '*consolid*'
            Test-BranchOnOrigin | Should -BeFalse
            Should -Invoke New-AdoPr -Times 0 -Exactly
        }
    }

    Context 'dopo il push, la PR che non si aggiorna' {
        It 'scrivi: se la creazione della PR fallisce la lezione e pubblicata e l errore e nel risultato, non un throw' {
            Mock New-AdoPr { throw 'ADO non risponde' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $r = Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields)
            $r.Id | Should -Be 'dev-001'
            $r.PrError | Should -BeLike '*ADO non risponde*'
            (Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md') | Should -BeLike '*### dev-001*'
            Get-OutcomeMessage $r 'scritta' | Should -Be 'lezione dev-001 scritta; PR non aggiornata: ADO non risponde'
        }

        It 'scrivi: se l aggiornamento della descrizione fallisce la lezione e pubblicata e l errore e nel risultato' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Set-ActivePr
            Mock Set-AdoPrDescription { throw 'ADO non risponde' } -ParameterFilter $script:AdoFilter
            $r = Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda')
            $r.PrError | Should -BeLike '*ADO non risponde*'
            (Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md') | Should -BeLike '*seconda*'
        }

        It 'la PR si sistema alla scrittura dopo: il ramo con commit non coperti riparte da li e la PR nasce' {
            Mock New-AdoPr { throw 'ADO non risponde' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Mock New-AdoPr { 8 } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $r = Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda')
            $r.PrError | Should -BeNullOrEmpty
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*dev-001*prima*dev-002*seconda*' }
        }

        It 'rivedi e togli: stesso comportamento, lezione scritta e PR non aggiornata nel risultato' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'una'))
            Set-ActivePr
            Mock Set-AdoPrDescription { throw 'ADO non risponde' } -ParameterFilter $script:AdoFilter
            $r = Invoke-ReviewMemory $script:Ctx 'dev-001' (Get-TestFields 'rivista')
            $r.PrError | Should -BeLike '*ADO non risponde*'
            $r.Id | Should -Be 'dev-001'
            $t = Invoke-RemoveMemory $script:Ctx 'dev-001'
            $t.PrError | Should -BeLike '*ADO non risponde*'
        }

        It 'senza errore il messaggio e quello normale' {
            Get-OutcomeMessage ([pscustomobject]@{ Id = 'dev-003'; PrError = $null }) 'rivista' | Should -Be 'Lezione dev-003 rivista.'
        }

        It 'conflitto: se la PR non si aggiorna fallisce e non commenta la card, cosi il tentativo dopo non fa doppioni' {
            Mock New-AdoPr { throw 'ADO non risponde' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            { Invoke-MemoryConflict $script:Ctx 55 'contraddice D40' } | Should -Throw '*ADO non risponde*'
            Should -Invoke Add-CardComment -Times 0 -Exactly
        }
    }

    Context 'il worktree fisso' {
        It 'una cartella che esiste ma non e un worktree registrato del repo si rifiuta' {
            New-Item -ItemType Directory -Force $script:Wt | Out-Null
            Set-Content (Join-Path $script:Wt 'estraneo.txt') 'non mio'
            { Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields) } | Should -Throw '*registrato*'
            Test-BranchOnOrigin | Should -BeFalse
            Test-Path (Join-Path $script:Wt 'estraneo.txt') | Should -BeTrue
        }

        It 'se la cartella e sparita ma il worktree e ancora registrato, lo ripulisce e lo ricrea' {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'prima'))
            Remove-Item -Recurse -Force $script:Wt
            Set-ActivePr
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'seconda')).Id | Should -Be 'dev-002'
            Test-Path (Join-Path $script:Wt '.git') | Should -BeTrue
        }
    }

    Context 'rivedi e togli' {
        BeforeEach {
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'uno'))
            Set-ActivePr
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'due'))
        }

        It 'rivedi sostituisce la lezione con quell id, che resta lo stesso' {
            [void](Invoke-ReviewMemory $script:Ctx 'dev-001' (Get-TestFields 'uno corretta' 'fai X' 'perche Y' '60'))
            $l = @(Read-Lessons (Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'))
            $l.Count | Should -Be 2
            $l[0].Id | Should -Be 'dev-001'
            $l[0].Situation | Should -Be 'uno corretta'
            $l[0].Card | Should -Be '60'
            $l[1].Situation | Should -Be 'due'
        }

        It 'rivedi vuole i quattro campi' {
            { Invoke-ReviewMemory $script:Ctx 'dev-001' ([pscustomobject]@{ situation = 'x' }) } | Should -Throw '*whatToDo*'
        }

        It 'togli toglie la lezione' {
            [void](Invoke-RemoveMemory $script:Ctx 'dev-001')
            $l = @(Read-Lessons (Get-DaOrigin 'memoria/in-prova' 'memoria/dev/comune.md'))
            $l.Count | Should -Be 1
            $l[0].Id | Should -Be 'dev-002'
        }

        It 'con un id che non esiste e un errore e non pubblica niente di nuovo' {
            $prima = g $script:Origin 'rev-parse', 'memoria/in-prova'
            { Invoke-ReviewMemory $script:Ctx 'dev-009' (Get-TestFields) } | Should -Throw '*dev-009*'
            { Invoke-RemoveMemory $script:Ctx 'dev-009' } | Should -Throw '*dev-009*'
            { Invoke-RemoveMemory $script:Ctx 'storto' } | Should -Throw '*storto*'
            (g $script:Origin 'rev-parse', 'memoria/in-prova') | Should -Be $prima
        }

        It 'si puo rivedere una lezione stabile (su develop): diventa in prova con lo stesso id' {
            Set-PrClosedOn 'abandoned'   # chiusa la PR si riparte da develop, che ora ha il file
            Add-SuDevelop 'memoria/reviewer/comune.md' ((Lesson reviewer 1 'stabile') + "`n")
            [void](Invoke-ReviewMemory $script:Ctx 'reviewer-001' (Get-TestFields 'rivista'))
            $l = @(Read-Lessons (Get-DaOrigin 'memoria/in-prova' 'memoria/reviewer/comune.md'))
            $l[0].Situation | Should -Be 'rivista'
        }
    }

    Context 'conflitto' {
        It 'commenta la card come mentore e mette la nota nella PR, creandola con un commit vuoto' {
            $r = Invoke-MemoryConflict $script:Ctx 55 'La correzione contraddice D40'
            Should -Invoke Add-CardComment -Times 1 -Exactly -ParameterFilter { $Id -eq 55 -and $Role -eq 'mentore' -and $Text -like '*contraddice D40*' }
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -like '*Card 55: La correzione contraddice D40*' }
            (g $script:Origin 'rev-list', '--count', 'develop..memoria/in-prova') | Should -Be '1'
            $r | Should -BeLike '*55*'
        }

        It 'con la PR gia attiva tiene le note vecchie e aggiunge la nuova' {
            Set-ActivePr
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields))
            $global:FakeDescription = New-MemoryPrDescription -Limit $script:Limit -LessonsInTrial @() -Conflicts @('Card 5: nota vecchia')
            [void](Invoke-MemoryConflict $script:Ctx 8 'nota nuova')
            Should -Invoke Set-AdoPrDescription -Times 1 -Exactly -ParameterFilter {
                $Description -like '*dev-001*' -and $Description -like '*Card 5: nota vecchia*' -and $Description -like '*Card 8: nota nuova*' }
        }

        It 'senza testo e un errore' {
            { Invoke-MemoryConflict $script:Ctx 55 '  ' } | Should -Throw '*testo*'
            Should -Invoke Add-CardComment -Times 0 -Exactly
        }
    }

    Context 'leggi' {
        It 'con una PR attiva mostra le lezioni stabili senza etichetta e quelle in prova con (in prova)' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'stabile') + "`n")
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'in prova'))
            Set-ActivePr
            $t = Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA
            $t | Should -BeLike "*### dev-001`n*Situazione: stabile*"
            $t | Should -BeLike "*### dev-002 (in prova)`n*Situazione: in prova*"
            $t | Should -BeLike '*- Perché: Senza pacchetti fallisce*'
        }

        It 'senza una PR attiva le lezioni in prova non si servono, nemmeno se il ramo c e' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'stabile') + "`n")
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'bocciata'))
            Set-PrClosedOn 'abandoned'
            $t = Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA
            $t | Should -BeLike '*Situazione: stabile*'
            $t | Should -Not -BeLike '*bocciata*'
        }

        It 'se le PR non si leggono serve solo develop e lo dice' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'stabile') + "`n")
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'non confermata'))
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw 'rete giu' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $t = Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA
            $t | Should -BeLike '*Situazione: stabile*'
            $t | Should -Not -BeLike '*non confermata*'
            $t | Should -BeLike '*rete giu*'
        }

        It 'senza il ramo in prova legge develop e niente e in prova' {
            Add-SuDevelop "memoria/dev/$script:RepoA.md" ((Lesson dev 1 'di repo') + "`n")
            $t = Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA
            $t | Should -BeLike '*Situazione: di repo*'
            $t | Should -Not -BeLike '*in prova)*'
        }

        It 'senza lezioni lo dice' {
            Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA | Should -BeLike '*nessuna lezione*'
        }

        It 'una lezione tolta sul ramo in prova non si legge piu' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'tolta') + "`n")
            Set-ActivePr
            [void](Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields 'altra'))
            [void](Invoke-RemoveMemory $script:Ctx 'dev-001')
            Invoke-ReadMemory $script:Ctx 'dev' $script:RepoA | Should -Not -BeLike '*tolta*'
        }

        It 'rifiuta un repo che non e di mappa.json' {
            { Invoke-ReadMemory $script:Ctx 'dev' 'Repo.Inventato' } | Should -Throw '*sconosciuto*'
        }
    }

    Context 'due scritture insieme' {
        It 'una scrittura aspetta il mutex e, se non lo ottiene, rinuncia senza toccare niente' {
            $script:Ctx.MutexHoldSeconds = 1
            $name = Get-MemoryMutexName $script:Ctx
            $job = Start-ThreadJob -ArgumentList $name {
                param($n)
                $m = [System.Threading.Mutex]::new($false, $n)
                [void]$m.WaitOne()
                Start-Sleep -Seconds 5
                $m.ReleaseMutex()
            }
            try {
                Start-Sleep -Milliseconds 1500
                { Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields) } | Should -Throw '*in corso*'
                Test-BranchOnOrigin | Should -BeFalse
            }
            finally { Wait-Job $job | Remove-Job }
            # rilasciato il mutex, la scrittura riesce
            $script:Ctx.MutexHoldSeconds = 5
            (Invoke-WriteMemory $script:Ctx 'dev' 'comune' (Get-TestFields)).Id | Should -Be 'dev-001'
        }
    }

    Context 'la riga di comando' {
        BeforeAll {
            # Il comando gira in un processo suo, dove i Mock non arrivano: con i valori predefiniti leggerebbe il PAT vero
            # dello smistatore dalla cartella utente e userebbe come sorgente questo repo, con l'origin vero. E successo il
            # 23/11/2026: un test rosso ha pushato memoria/in-prova, aperto la PR 1080 e commentato la card 6 veri. Qui il
            # processo ha una cartella utente vuota (nessun PAT: Azure DevOps rifiuta prima di partire), una sorgente git
            # senza remoto e un worktree in TestDrive, salvo che il test li dia lui.
            function Invoke-Cli([string]$Stdin, [string[]]$Arguments) {
                $fakeHome = Join-Path $TestDrive 'casa-finta'
                New-Item -ItemType Directory -Path $fakeHome -Force | Out-Null
                $source = Join-Path $TestDrive 'sorgente-finta'
                if (-not (Test-Path -LiteralPath $source)) { git init -q $source 2>&1 | Out-Null }
                $arguments = @($Arguments)
                if ($arguments -notcontains '-source') { $arguments += @('-source', $source) }
                if ($arguments -notcontains '-Worktree') { $arguments += @('-Worktree', (Join-Path $TestDrive 'worktree-finto')) }
                $old = @{ USERPROFILE = $env:USERPROFILE; HOME = $env:HOME }
                try {
                    $env:USERPROFILE = $fakeHome; $env:HOME = $fakeHome
                    $out = if ($null -ne $Stdin) { $Stdin | & pwsh -NoProfile -File $script:PsMemory1 @arguments 2>&1 } else { & pwsh -NoProfile -File $script:PsMemory1 @arguments 2>&1 }
                    $code = $LASTEXITCODE
                }
                finally { foreach ($k in $old.Keys) { Set-Item "Env:$k" $old[$k] } }
                [pscustomobject]@{ Code = $code; Text = ($out | Out-String) }
            }
        }

        It 'il processo del comando non raggiunge il mondo vero: un conflitto valido fallisce senza PAT e senza remoto' {
            $prima = $env:ATTREZZI_CARD
            try {
                Remove-Item Env:ATTREZZI_CARD -ErrorAction SilentlyContinue
                $r = Invoke-Cli 'La correzione contraddice una regola scritta' @('conflitto', '6')
                $r.Code | Should -Be 1 -Because $r.Text
                $r.Text | Should -Not -BeLike '*PR 1*'
            }
            finally { if ($null -ne $prima) { $env:ATTREZZI_CARD = $prima } }
        }

        It 'un comando sconosciuto esce con 1 e un messaggio' {
            $r = Invoke-Cli $null @('boh')
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*memoria:*comando sconosciuto*'
        }

        It 'conflitto in una sessione di agente (ATTREZZI_CARD impostata) accetta solo la card della sessione, e non tocca git' {
            $prima = $env:ATTREZZI_CARD
            try {
                $env:ATTREZZI_CARD = '5'
                $r = Invoke-Cli '  ' @('conflitto', '6', '-Worktree', (Join-Path $TestDrive 'mai'))
                $r.Code | Should -Be 1
                $r.Text | Should -BeLike '*ATTREZZI_CARD*'
                Test-Path (Join-Path $TestDrive 'mai') | Should -BeFalse
                # stdin vuoto in entrambi i casi: se il controllo mancasse, il comando si fermerebbe lo stesso prima di git e di Azure DevOps
                # la card giusta passa il controllo: l'errore e un altro (qui il testo vuoto)
                $ok = Invoke-Cli '  ' @('conflitto', '5', '-Worktree', (Join-Path $TestDrive 'mai'))
                $ok.Code | Should -Be 1
                $ok.Text | Should -Not -BeLike '*ATTREZZI_CARD*'
                $ok.Text | Should -BeLike '*testo*'
            }
            finally { $env:ATTREZZI_CARD = $prima }
        }

        It 'scrivi con un campo vuoto esce con 1 e dice quale, prima di toccare git o Azure DevOps' {
            $r = Invoke-Cli '{"situation":"a","whatToDo":"","why":"c","card":"1"}' @('scrivi', 'dev', 'comune', '-Worktree', (Join-Path $TestDrive 'mai'))
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*whatToDo*'
            Test-Path (Join-Path $TestDrive 'mai') | Should -BeFalse
        }

        It 'scrivi con uno stdin che non e JSON esce con 1' {
            $r = Invoke-Cli 'non json' @('scrivi', 'dev', 'comune', '-Worktree', (Join-Path $TestDrive 'mai'))
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*JSON*'
        }

        It 'scrivi con un ruolo sconosciuto esce con 1' {
            $r = Invoke-Cli '{}' @('scrivi', 'cuoco', 'comune', '-Worktree', (Join-Path $TestDrive 'mai'))
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*cuoco*'
        }

        It 'scrivi con un repo sconosciuto esce con 1 prima di toccare git' {
            $r = Invoke-Cli '{}' @('scrivi', 'dev', 'Repo.Inventato', '-Worktree', (Join-Path $TestDrive 'mai'))
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*sconosciuto*'
            Test-Path (Join-Path $TestDrive 'mai') | Should -BeFalse
        }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
