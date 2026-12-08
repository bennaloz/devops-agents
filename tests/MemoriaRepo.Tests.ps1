BeforeAll {
    # D53: i moduli che chiamano Get-Config (Card, MemoriaRepo, Sessioni) leggono impostazioni.json dalla cartella dati: non quella vera di chi lancia i test.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    foreach ($m in 'Comune', 'Config', 'Ado', 'Worktree', 'Memoria', 'MemoriaRepo') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Global -Force }

    $env:GIT_AUTHOR_NAME = 'Test'; $env:GIT_AUTHOR_EMAIL = 'test@example.invalid'
    $env:GIT_COMMITTER_NAME = 'Test'; $env:GIT_COMMITTER_EMAIL = 'test@example.invalid'

    function g([string]$Folder, [string[]]$Arguments) {
        $out = & git -C $Folder @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') fallito: $out" }
        $out
    }
    function Lesson($Role, $N, $Situation = 's') {
        ConvertTo-LessonText -Id ('{0}-{1:000}' -f $Role, $N) -Situation $Situation -WhatToDo 'c' -Why 'perché' -Card '12'
    }
    # Un commit su un ramo di origin passando da un altro clone: la copia sorgente resta indietro, come nella realta.
    function Add-SuOrigin([string]$Branch, [string]$Path, [string]$Text, [switch]$NewFromDevelop) {
        $other = Join-Path $script:Base ('altra-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        & git clone $script:Origin $other 2>&1 | Out-Null
        if ($NewFromDevelop) { g $other 'checkout', '-b', $Branch, 'origin/develop' | Out-Null } else { g $other 'checkout', $Branch | Out-Null }
        $p = Join-Path $other $Path
        New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
        [IO.File]::WriteAllText($p, $Text, [Text.UTF8Encoding]::new($false))
        g $other 'add', '-A' | Out-Null
        g $other 'commit', '-m', "scrive $Path" | Out-Null
        g $other 'push', 'origin', $Branch | Out-Null
    }
    function Add-SuDevelop([string]$Path, [string]$Text) { Add-SuOrigin 'develop' $Path $Text }
    function Add-TrialFile([string]$Path, [string]$Text) {
        $exists = (& git -C $script:Origin branch --list 'memoria/in-prova' 2>&1 | Out-String).Trim() -ne ''
        if ($exists) { Add-SuOrigin 'memoria/in-prova' $Path $Text } else { Add-SuOrigin 'memoria/in-prova' $Path $Text -NewFromDevelop }
    }
    function Get-Head([string]$Ref) { (g $script:Origin 'rev-parse', $Ref) }
}

Describe 'MemoriaRepo' {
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

        $global:PrFake = @()
        # Il default fallisce: una chiamata con progetto, repo o ramo sbagliati non passa per caso.
        Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw "Get-AdoPrDelRamo chiamata con parametri inattesi: $Project / $Repo / $Branch" }
        Mock Get-AdoBranchPr -ModuleName MemoriaRepo { $global:PrFake } -ParameterFilter {
            $Project -eq 'DevOps.Agents' -and $Repo -eq 'DevOps.Agents' -and $Branch -eq 'memoria/in-prova' }
    }
    AfterAll { Remove-Variable PrFake -Scope Global -ErrorAction SilentlyContinue }

    Context 'lo schema dei percorsi' {
        It 'ramo, riferimento e percorso del file hanno un posto solo' {
            Get-MemoryBranch | Should -Be 'memoria/in-prova'
            Get-TrialRef | Should -Be 'origin/memoria/in-prova'
            Get-MemoryPath -Role 'dev' -Name 'comune' | Should -Be 'memoria/dev/comune.md'
            Get-MemoryFolder | Should -Be 'memoria'
            Get-MemoryFolder -Role 'dev' | Should -Be 'memoria/dev'
        }
    }

    Context 'Get-GitText' {
        It 'legge in UTF-8: le lettere accentate restano tali' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            Get-GitText $script:Source 'origin/develop' 'memoria/dev/comune.md' | Should -BeLike '*- Perché: perché*'
        }

        It 'un file che non c e e null' {
            Get-GitText $script:Source 'origin/develop' 'memoria/dev/non-c-e.md' | Should -BeNullOrEmpty
        }
    }

    Context 'Get-RoleMemory' {
        BeforeEach {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'stabile comune') + "`n")
            Add-SuDevelop 'memoria/dev/Acme.AI.md' ((Lesson dev 2 'stabile repo') + "`n")
        }

        It 'con una PR attiva e il ramo restituisce i testi develop e in prova di comune e del repo' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1 'stabile comune') + "`n`n" + (Lesson dev 3 'in prova') + "`n")
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'active'; SourceCommit = (Get-Head 'memoria/in-prova') })
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeTrue
            $r.TrialUsed | Should -BeTrue
            @($r.Reasons).Count | Should -Be 0
            @($r.File | ForEach-Object Name) -join ',' | Should -Be 'comune,Acme.AI'
            $common = $r.File | Where-Object Name -eq 'comune'
            $common.Develop | Should -BeLike '*stabile comune*'
            $common.Develop | Should -Not -BeLike '*in prova*'
            $common.InTrial | Should -BeLike '*dev-003*'
            ($r.File | Where-Object Name -eq 'Acme.AI').Develop | Should -BeLike '*stabile repo*'
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 1 -Exactly
        }

        It 'senza una PR attiva il ramo in prova non si legge: una PR abbandonata vuol dire lezioni bocciate' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 3 'bocciata') + "`n")
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'abandoned'; SourceCommit = (Get-Head 'memoria/in-prova') })
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeTrue
            $r.TrialUsed | Should -BeFalse
            @($r.Reasons).Count | Should -Be 0 -Because 'non e un ripiego: senza PR attiva non ci sono lezioni in prova'
            @($r.File | Where-Object InTrial).Count | Should -Be 0
            ($r.File | Where-Object Name -eq 'comune').Develop | Should -BeLike '*stabile comune*'
        }

        It 'se le PR non si leggono usa solo develop e lo dice, senza lanciare' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 3 'non confermata') + "`n")
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw 'rete giu' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeTrue
            $r.TrialUsed | Should -BeFalse
            ($r.Reasons -join ' ') | Should -BeLike '*rete giu*'
            @($r.File | Where-Object InTrial).Count | Should -Be 0
        }

        It 'una PR attiva senza il ramo su origin vale solo develop, e lo dice' {
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'active'; SourceCommit = $null })
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $r.TrialUsed | Should -BeFalse
            ($r.Reasons -join ' ') | Should -BeLike '*memoria/in-prova*'
        }

        It 'se il fetch fallisce legge i riferimenti che ha e lo dice' {
            g $script:Source 'fetch', 'origin' | Out-Null
            g $script:Source 'remote', 'set-url', 'origin', (Join-Path $script:Base 'non-esiste.git') | Out-Null
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeTrue
            ($r.Reasons -join ' ') | Should -BeLike '*fetch*'
            ($r.File | Where-Object Name -eq 'comune').Develop | Should -BeLike '*stabile comune*'
        }

        It 'se develop non si legge non c e memoria: nessun file, un motivo, nessun errore' {
            $empty = Join-Path $script:Base 'vuota'
            New-Item -ItemType Directory $empty | Out-Null
            $r = Get-RoleMemory -Root $empty -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeFalse
            $r.TrialUsed | Should -BeFalse
            @($r.File).Count | Should -Be 0
            @($r.Reasons).Count | Should -BeGreaterThan 0
        }

        It 'una radice che non esiste non lancia' {
            $r = Get-RoleMemory -Root (Join-Path $script:Base 'niente') -Role 'dev' -Repo 'Acme.AI'
            $r.Available | Should -BeFalse
            @($r.Reasons).Count | Should -BeGreaterThan 0
        }

        It 'per comune c e un solo file' {
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'comune'
            @($r.File).Count | Should -Be 1
            $r.File[0].Name | Should -Be 'comune'
        }

        # Il fetch e le PR si pagano una volta ogni 4 minuti per radice: uno smistatore lancia fino a una sessione per card,
        # la vista legge ogni ruolo e ogni repo.
        It 'piu letture della stessa radice fanno un fetch e una lettura delle PR sole: ruoli e repo diversi condividono la cache' {
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { $global:PrFake } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $a = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $b = Get-RoleMemory -Root $script:Source -Role 'reviewer' -Repo 'Altro.Repo'
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 1 -Exactly
            ($a.File | Where-Object Name -eq 'comune').Develop | Should -BeLike '*stabile comune*'
            $b.Available | Should -BeTrue
        }

        It 'la cache non fa vedere il remoto cambiato prima di 4 minuti, e dopo si rilegge' {
            $global:FakeTime = [datetime]::new(2026, 11, 20, 10, 0, 0, [DateTimeKind]::Utc)
            Mock Get-MemoryNow -ModuleName MemoriaRepo { $global:FakeTime }
            [void](Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI')
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1 'stabile comune') + "`n`n" + (Lesson dev 9 'arrivata dopo') + "`n")
            $global:FakeTime = $global:FakeTime.AddSeconds(239)
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            ($r.File | Where-Object Name -eq 'comune').Develop | Should -Not -BeLike '*arrivata dopo*'
            $global:FakeTime = $global:FakeTime.AddSeconds(2)
            $r = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            ($r.File | Where-Object Name -eq 'comune').Develop | Should -BeLike '*arrivata dopo*'
        }

        It 'radici diverse hanno cache diverse' {
            $other = Join-Path $script:Base 'altra-radice'
            & git clone $script:Origin $other 2>&1 | Out-Null
            [void](Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI')
            [void](Get-RoleMemory -Root $other -Role 'dev' -Repo 'Acme.AI')
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 2 -Exactly
        }

        It 'il fallimento del fetch e delle PR resta nei motivi di ogni lettura servita dalla cache' {
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw 'rete giu' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            $a = Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI'
            $b = Get-RoleMemory -Root $script:Source -Role 'reviewer' -Repo 'Acme.AI'
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 1 -Exactly
            ($a.Reasons -join ' ') | Should -BeLike '*rete giu*'
            ($b.Reasons -join ' ') | Should -BeLike '*rete giu*'
        }

        It 'Get-PrMemoria non usa la cache: chi scrive deve vedere lo stato di adesso' {
            [void](Get-RoleMemory -Root $script:Source -Role 'dev' -Repo 'Acme.AI')
            [void](Get-PrMemory)
            [void](Get-PrMemory)
            Should -Invoke Get-AdoBranchPr -ModuleName MemoriaRepo -Times 3 -Exactly
        }
    }

    Context 'Get-WriteBase' {
        It 'con una PR attiva riparte dal ramo in prova, senza forzare' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'active'; SourceCommit = (Get-Head 'memoria/in-prova') })
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/memoria/in-prova'
            $b.Force | Should -BeFalse
            $b.Pr.Id | Should -Be 7
        }

        It 'senza il ramo remoto parte da develop, senza forzare' {
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/develop'
            $b.Force | Should -BeFalse
            $b.Pr | Should -BeNullOrEmpty
        }

        It 'se la testa del ramo e gia in develop (PR unita) parte da develop e forza' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Origin 'update-ref', 'refs/heads/develop', 'memoria/in-prova' | Out-Null
            g $script:Source 'fetch', 'origin' | Out-Null
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/develop'
            $b.Force | Should -BeTrue
        }

        It 'con una PR completata che ha la testa come ultimo commit sorgente parte da develop e forza' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'completed'; SourceCommit = (Get-Head 'memoria/in-prova') })
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/develop'
            $b.Force | Should -BeTrue
        }

        It 'con una PR abbandonata che ha la testa come ultimo commit sorgente parte da develop e forza' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'abandoned'; SourceCommit = (Get-Head 'memoria/in-prova') })
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/develop'
            $b.Force | Should -BeTrue
        }

        It 'con commit non in develop e nessuna PR che li copra riparte dal ramo: nessuna lezione si butta senza che qualcuno la bocci' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/memoria/in-prova'
            $b.Force | Should -BeFalse
            $b.Pr | Should -BeNullOrEmpty -Because 'la scrittura crea la PR'
        }

        It 'una PR chiusa su un commit piu vecchio della testa non copre i commit nuovi' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            $old = Get-Head 'memoria/in-prova'
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n`n" + (Lesson dev 2) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            $global:PrFake = @([pscustomobject]@{ Id = 7; State = 'abandoned'; SourceCommit = $old })
            $b = Get-WriteBase -Folder $script:Source
            $b.Base | Should -Be 'origin/memoria/in-prova'
            $b.Force | Should -BeFalse
        }

        It 'un errore nel leggere le PR si propaga: nessuna base, nessuna scrittura' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            Mock Get-AdoBranchPr -ModuleName MemoriaRepo { throw 'rete giu' } -ParameterFilter { $Branch -eq 'memoria/in-prova' }
            { Get-WriteBase -Folder $script:Source } | Should -Throw '*rete giu*'
        }
    }

    Context 'Get-HistoricalRoleHeaders' {
        It 'senza storia di memoria e vuoto' {
            @(Read-Lessons (Get-HistoricalRoleHeaders -Folder $script:Source -Role 'dev')).Count | Should -Be 0
        }

        It 'vede gli id di develop anche se la lezione e stata tolta dopo' {
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 5) + "`n")
            Add-SuDevelop 'memoria/dev/comune.md' ((Lesson dev 1) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            Get-NextLessonId -Role 'dev' -Texts @(Get-HistoricalRoleHeaders -Folder $script:Source -Role 'dev') | Should -Be 'dev-006'
        }

        It 'vede gli id del ramo in prova su origin' {
            Add-TrialFile 'memoria/dev/comune.md' ((Lesson dev 8) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            Get-NextLessonId -Role 'dev' -Texts @(Get-HistoricalRoleHeaders -Folder $script:Source -Role 'dev') | Should -Be 'dev-009'
        }

        It 'vede gli id che restano solo nel reflog del ramo locale, ripartito da develop dopo un abbandono' {
            g $script:Source 'checkout', '-b', 'memoria/in-prova' | Out-Null
            New-Item -ItemType Directory -Force (Join-Path $script:Source 'memoria/dev') | Out-Null
            [IO.File]::WriteAllText((Join-Path $script:Source 'memoria/dev/comune.md'), (Lesson dev 4) + "`n")
            g $script:Source 'add', '-A' | Out-Null
            g $script:Source 'commit', '-m', 'lezione poi abbandonata' | Out-Null
            g $script:Source 'checkout', 'develop' | Out-Null
            g $script:Source 'branch', '-f', 'memoria/in-prova', 'origin/develop' | Out-Null
            Get-NextLessonId -Role 'dev' -Texts @(Get-HistoricalRoleHeaders -Folder $script:Source -Role 'dev') | Should -Be 'dev-005'
        }

        It 'non conta gli id degli altri ruoli' {
            Add-SuDevelop 'memoria/reviewer/comune.md' ((Lesson reviewer 9) + "`n")
            g $script:Source 'fetch', 'origin' | Out-Null
            Get-NextLessonId -Role 'dev' -Texts @(Get-HistoricalRoleHeaders -Folder $script:Source -Role 'dev') | Should -Be 'dev-001'
        }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
