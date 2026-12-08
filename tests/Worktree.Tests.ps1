BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Worktree.psm1') -Force

    # git nei test: identita fissa, nessuna configurazione dell'utente, errore se il comando fallisce.
    $env:GIT_AUTHOR_NAME = 'Test'; $env:GIT_AUTHOR_EMAIL = 'test@example.invalid'
    $env:GIT_COMMITTER_NAME = 'Test'; $env:GIT_COMMITTER_EMAIL = 'test@example.invalid'
    function g([string]$Folder, [string[]]$Arguments) {
        $out = & git -C $Folder @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') fallito: $out" }
        $out
    }
    function Add-Commit([string]$Folder, [string]$File, [string]$Text) {
        Set-Content -LiteralPath (Join-Path $Folder $File) -Value $Text
        g $Folder 'add', '-A' | Out-Null
        g $Folder 'commit', '-m', "aggiunge $File" | Out-Null
        (g $Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim()
    }
    function Remove-Wt($AreaEntry = $script:AreaEntry, $Id = 42, $Branch = $script:Wt.Branch, $Folder = $script:Wt.Folder) {
        Remove-WorktreeCard -AreaEntry $AreaEntry -Id $Id -Branch $Branch -Folder $Folder -WorktreeRoot $script:Root
    }
    function New-Card($Id, $Title, $Type = 'User Story') { [pscustomobject]@{ Id = $Id; Title = $Title; Type = $Type } }
}

Describe 'Worktree della card' {
    BeforeEach {
        $base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Origin = Join-Path $base 'origin.git'
        $script:Main = Join-Path $base 'principale'
        $script:Root = Join-Path $base '_wt'
        New-Item -ItemType Directory $base, $script:Root | Out-Null
        & git init --bare -b develop $script:Origin 2>&1 | Out-Null
        & git clone $script:Origin $script:Main 2>&1 | Out-Null
        g $script:Main 'checkout', '-b', 'develop' | Out-Null
        $script:Initial = Add-Commit $script:Main 'a.txt' 'uno'
        g $script:Main 'push', '-u', 'origin', 'develop' | Out-Null
        $script:AreaEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = $script:Main }
    }

    It 'crea cartella e ramo da origin/develop, non dal develop locale vecchio' {
        # origin va avanti, il develop locale della copia principale resta indietro
        $other = Join-Path (Split-Path -Parent $script:Main) 'altra'
        & git clone $script:Origin $other 2>&1 | Out-Null
        g $other 'checkout', 'develop' | Out-Null
        $new = Add-Commit $other 'b.txt' 'due'
        g $other 'push', 'origin', 'develop' | Out-Null

        $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root

        $r.Folder | Should -Be (Join-Path $script:Root 'Repo.Prova\card-42')
        $r.Branch | Should -Be 'feature/42-aggiungi-il-filtro'
        Test-Path (Join-Path $r.Folder 'b.txt') | Should -BeTrue
        (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $new
        (g $r.Folder 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be $r.Branch
        # la copia principale non si e mossa
        (g $script:Main 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be 'develop'
        (g $script:Main 'rev-parse', 'develop' | Select-Object -First 1).Trim() | Should -Be $script:Initial
    }

    It 'chiamato due volte non fallisce e non crea un secondo ramo' {
        $card = New-Card 42 'Aggiungi il filtro'
        $first = New-WorktreeCard -AreaEntry $script:AreaEntry -Card $card -WorktreeRoot $script:Root
        $second = New-WorktreeCard -AreaEntry $script:AreaEntry -Card $card -WorktreeRoot $script:Root
        $second.Folder | Should -Be $first.Folder
        $second.Branch | Should -Be $first.Branch
        @(g $script:Main 'branch', '--list', 'feature/*').Count | Should -Be 1
    }

    Context 'card presa in carico da un altro (ramo gia su origin)' {
        BeforeEach {
            # un collega ha lavorato sulla card da un altro PC e ha pubblicato il ramo
            $script:Other = Join-Path (Split-Path -Parent $script:Main) 'collega'
            & git clone $script:Origin $script:Other 2>&1 | Out-Null
            g $script:Other 'checkout', 'develop' | Out-Null
            function script:Publish-Branch([string]$Branch, [string]$File = 'lavoro.txt') {
                g $script:Other 'checkout', '-B', $Branch, 'origin/develop' | Out-Null
                $c = Add-Commit $script:Other $File 'fatto dal collega'
                g $script:Other 'push', '-f', 'origin', $Branch | Out-Null
                $c
            }
        }

        It 'ricrea il worktree dal ramo remoto della card, trovato per id anche se il titolo e cambiato' {
            $commit = Publish-Branch 'feature/42-titolo-di-prima'
            $r = New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'Titolo cambiato dopo') -WorktreeRoot $script:Root
            $r.Folder | Should -Be (Join-Path $script:Root 'Repo.Prova\card-42')
            $r.Branch | Should -Be 'feature/42-titolo-di-prima'
            (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $commit
            (g $r.Folder 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be 'feature/42-titolo-di-prima'
        }

        It 'non confonde la card 4 con la 42' {
            Publish-Branch 'feature/42-un-altra' | Out-Null
            $commit = Publish-Branch 'feature/4-questa' 'q.txt'
            $r = New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 4 'Questa') -WorktreeRoot $script:Root
            $r.Branch | Should -Be 'feature/4-questa'
            (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $commit
        }

        It 'una cartella card-42 gia presente ma su un ramo che non e della card 42: si ferma' {
            Publish-Branch 'feature/42-x' | Out-Null
            g $script:Main 'fetch', 'origin' | Out-Null
            g $script:Main 'worktree', 'add', '-b', 'feature/7-altra', (Join-Path $script:Root 'Repo.Prova\card-42'), 'origin/develop' | Out-Null
            { New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'X') -WorktreeRoot $script:Root } | Should -Throw '*non e della card 42*'
        }

        It 'senza un ramo della card su origin restituisce niente e non crea niente: decide chi chiama' {
            New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'X') -WorktreeRoot $script:Root | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:Root 'Repo.Prova\card-42') | Should -BeFalse
        }

        It 'con due rami della stessa card su origin si ferma: non sceglie lui' {
            Publish-Branch 'feature/42-uno' | Out-Null
            Publish-Branch 'fix/42-due' 'd.txt' | Out-Null
            { New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'X') -WorktreeRoot $script:Root } | Should -Throw '*piu di un ramo*'
        }

        It 'un ramo locale rimasto indietro viene portato al remoto' {
            Publish-Branch 'feature/42-x' | Out-Null
            g $script:Main 'fetch', 'origin' | Out-Null
            g $script:Main 'branch', 'feature/42-x', 'origin/feature/42-x' | Out-Null
            g $script:Other 'checkout', 'feature/42-x' | Out-Null
            $new = Add-Commit $script:Other 'altro.txt' 'ancora'
            g $script:Other 'push', 'origin', 'feature/42-x' | Out-Null
            $r = New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'X') -WorktreeRoot $script:Root
            (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $new
        }

        It 'un ramo locale con commit non pubblicati non si sovrascrive: si ferma' {
            Publish-Branch 'feature/42-x' | Out-Null
            g $script:Main 'fetch', 'origin' | Out-Null
            $wt = Join-Path $TestDrive ('tmp-' + [guid]::NewGuid().ToString('N'))
            g $script:Main 'worktree', 'add', '-b', 'feature/42-x', $wt, 'origin/feature/42-x' | Out-Null
            Add-Commit $wt 'mio.txt' 'non pubblicato' | Out-Null
            g $script:Main 'worktree', 'remove', $wt | Out-Null
            { New-WorktreeFromRemote -AreaEntry $script:AreaEntry -Card (New-Card 42 'X') -WorktreeRoot $script:Root } | Should -Throw '*non pubblicati*'
            Test-Path (Join-Path $script:Root 'Repo.Prova\card-42') | Should -BeFalse
        }
    }

    It 'riusa il ramo se esiste gia ma il worktree no' {
        $card = New-Card 42 'Aggiungi il filtro'
        $first = New-WorktreeCard -AreaEntry $script:AreaEntry -Card $card -WorktreeRoot $script:Root
        g $script:Main 'worktree', 'remove', $first.Folder | Out-Null
        $again = New-WorktreeCard -AreaEntry $script:AreaEntry -Card $card -WorktreeRoot $script:Root
        $again.Branch | Should -Be $first.Branch
        Test-Path $again.Folder | Should -BeTrue
    }

    It 'lo slug di "Aggiungi l''età minima al preventivo" e aggiungi-l-eta-minima-al' {
        $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 7 "Aggiungi l'età minima al preventivo") -WorktreeRoot $script:Root
        $r.Branch | Should -Be 'feature/7-aggiungi-l-eta-minima-al'
    }

    It 'un Bug da il prefisso fix/' {
        $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 8 'Il totale e sbagliato' 'Bug') -WorktreeRoot $script:Root
        $r.Branch | Should -Be 'fix/8-il-totale-e-sbagliato'
    }

    It 'un titolo senza parole usa solo l id' {
        $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 9 '???') -WorktreeRoot $script:Root
        $r.Branch | Should -Be 'feature/9'
    }

    Context 'Remove-WorktreeCard' {
        BeforeEach {
            $script:Wt = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root
        }

        It 'si rifiuta con un file non tracciato e non tocca niente' {
            Set-Content (Join-Path $script:Wt.Folder 'nuovo.txt') 'lavoro mio'
            { Remove-Wt } | Should -Throw '*non salvato*'
            Test-Path (Join-Path $script:Wt.Folder 'nuovo.txt') | Should -BeTrue
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 1
        }

        It 'si rifiuta con una modifica non committata' {
            Set-Content (Join-Path $script:Wt.Folder 'a.txt') 'cambiato'
            { Remove-Wt } | Should -Throw '*non salvato*'
        }

        It 'con il worktree pulito rimuove cartella e ramo locale gia assorbito' {
            $r = Remove-Wt
            Test-Path $script:Wt.Folder | Should -BeFalse
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 0
            $r.DeletedBranch | Should -BeTrue
        }

        It 'toglie la cartella anche se restano file ignorati (node_modules)' {
            Set-Content (Join-Path $script:Wt.Folder '.gitignore') 'node_modules/'
            g $script:Wt.Folder 'add', '.gitignore' | Out-Null
            g $script:Wt.Folder 'commit', '-m', 'ignora' | Out-Null
            g $script:Wt.Folder 'push', 'origin', "$($script:Wt.Branch):develop" | Out-Null   # il ramo e assorbito
            New-Item -ItemType Directory (Join-Path $script:Wt.Folder 'node_modules/x') -Force | Out-Null
            Set-Content (Join-Path $script:Wt.Folder 'node_modules/x/y.js') 'x'
            Remove-Wt | Out-Null
            Test-Path $script:Wt.Folder | Should -BeFalse
            (g $script:Main 'worktree', 'list' | Out-String) | Should -Not -Match 'card-42'
        }

        It 'si rifiuta se il ramo ha commit non pubblicati: non toglie ne cartella ne ramo' {
            Add-Commit $script:Wt.Folder 'c.txt' 'lavoro committato' | Out-Null
            { Remove-Wt } | Should -Throw '*non pubblicati*'
            Test-Path (Join-Path $script:Wt.Folder 'c.txt') | Should -BeTrue
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 1
        }

        It 'con i commit pubblicati sul ramo remoto ma non in develop toglie la cartella e tiene il ramo locale' {
            Add-Commit $script:Wt.Folder 'c.txt' 'lavoro' | Out-Null
            g $script:Wt.Folder 'push', 'origin', $script:Wt.Branch | Out-Null
            $r = Remove-Wt
            Test-Path $script:Wt.Folder | Should -BeFalse
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 1
            $r.DeletedBranch | Should -BeFalse
        }

        It 'con -CancellaRamoPubblicato toglie anche il ramo locale che un ramo remoto contiene (card ceduta a un collega)' {
            Add-Commit $script:Wt.Folder 'c.txt' 'lavoro' | Out-Null
            g $script:Wt.Folder 'push', 'origin', $script:Wt.Branch | Out-Null
            $r = Remove-WorktreeCard -AreaEntry $script:AreaEntry -Id 42 -Branch $script:Wt.Branch -Folder $script:Wt.Folder -WorktreeRoot $script:Root -DeletePublishedBranch
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 0
            $r.DeletedBranch | Should -BeTrue
        }

        It 'riconosce il ramo assorbito guardando origin/develop, non il develop locale' {
            Add-Commit $script:Wt.Folder 'c.txt' 'lavoro' | Out-Null
            g $script:Wt.Folder 'push', 'origin', "$($script:Wt.Branch):develop" | Out-Null   # origin/develop lo contiene, il develop locale no
            $r = Remove-Wt
            $r.DeletedBranch | Should -BeTrue
            @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 0
        }

        It 'rifiuta una cartella fuori dalla radice dei worktree' {
            { Remove-Wt -Folder $script:Main } | Should -Throw '*non e il worktree*'
            Test-Path $script:Main | Should -BeTrue
        }

        It 'rifiuta un clone completo sotto la radice, anche pulito e con il suo .git' {
            $clone = Join-Path $script:Root 'Repo.Prova\card-77'
            & git clone $script:Origin $clone 2>&1 | Out-Null
            g $clone 'checkout', '-b', 'feature/77-x' | Out-Null
            Add-Commit $clone 'mio.txt' 'commit mai pubblicato' | Out-Null
            { Remove-Wt -Id 77 -Branch 'feature/77-x' -Folder $clone } | Should -Throw '*non e un worktree*'
            Test-Path (Join-Path $clone '.git') | Should -BeTrue
            Test-Path (Join-Path $clone 'mio.txt') | Should -BeTrue
        }

        It 'rifiuta un clone completo al posto atteso della card che git non ha registrato come worktree' {
            $branch = $script:Wt.Branch
            Remove-Wt | Out-Null
            $clone = Join-Path $script:Root 'Repo.Prova\card-42'
            & git clone $script:Origin $clone 2>&1 | Out-Null
            g $clone 'checkout', '-b', $branch | Out-Null
            { Remove-Wt -Branch $branch } | Should -Throw '*non e un worktree*'
            Test-Path (Join-Path $clone '.git') | Should -BeTrue
        }

        It 'rifiuta il worktree di un altra card' {
            $other = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 43 'Altra cosa') -WorktreeRoot $script:Root
            { Remove-Wt -Branch $other.Branch -Folder $other.Folder } | Should -Throw '*non e il worktree*'
            Test-Path $other.Folder | Should -BeTrue
            @(g $script:Main 'branch', '--list', $other.Branch).Count | Should -Be 1
        }

        It 'rifiuta un worktree di Titolare accanto a quelli delle card' {
            $reportedTask = Join-Path $script:Root 'Repo.Prova\mio-lavoro'
            g $script:Main 'worktree', 'add', '-b', 'feature/mio', $reportedTask, 'origin/develop' | Out-Null
            { Remove-Wt -Branch 'feature/mio' -Folder $reportedTask } | Should -Throw '*non e il worktree*'
            Test-Path $reportedTask | Should -BeTrue
        }

        It 'rifiuta se la voce e di un altro repo: il percorso atteso cambia' {
            $otherEntry = [pscustomobject]@{ repo = 'Altro.Repo'; folder = $script:Main }
            { Remove-Wt -AreaEntry $otherEntry } | Should -Throw '*non e il worktree*'
            Test-Path $script:Wt.Folder | Should -BeTrue
        }

        It 'rifiuta se la copia principale della voce e un altro repo che non conosce quella cartella' {
            $other = Join-Path (Split-Path -Parent $script:Main) 'altro-repo'
            & git clone $script:Origin $other 2>&1 | Out-Null
            $otherEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = $other }
            { Remove-Wt -AreaEntry $otherEntry } | Should -Throw '*non e un worktree*'
            Test-Path (Join-Path $script:Wt.Folder '.git') | Should -BeTrue
        }

        It 'rifiuta se il worktree ha un ramo diverso da quello della card' {
            g $script:Wt.Folder 'checkout', '-b', 'feature/altro' | Out-Null
            { Remove-Wt } | Should -Throw '*ramo*'
            Test-Path $script:Wt.Folder | Should -BeTrue
        }

        It 'se git non riesce a togliere un worktree ancora registrato lancia un errore e non cancella la cartella' {
            g $script:Main 'worktree', 'lock', $script:Wt.Folder | Out-Null   # git rifiuta di toglierlo e resta registrato
            { Remove-Wt } | Should -Throw '*ancora registrato*'
            Test-Path (Join-Path $script:Wt.Folder '.git') | Should -BeTrue
        }

        It 'il worktree nuovo non traccia origin/develop: un push non puo finire su develop' {
            (& git -C $script:Main config --get-all "branch.$($script:Wt.Branch).merge") | Should -BeNullOrEmpty
        }

        It 'toglie dalla copia principale i riferimenti ai rami che Azure DevOps ha cancellato' {
            g $script:Wt.Folder 'push', 'origin', "$($script:Wt.Branch):develop", $script:Wt.Branch | Out-Null
            g $script:Origin 'branch', '-D', $script:Wt.Branch | Out-Null   # come fa Azure DevOps al completamento
            Remove-Wt | Out-Null
            (& git -C $script:Main rev-parse --verify --quiet "refs/remotes/origin/$($script:Wt.Branch)") | Should -BeNullOrEmpty
        }
    }

    Context 'D52: il ramo della funzionalita' {
        BeforeEach {
            # un collega (o un altro smistatore) che pubblica rami su origin
            $script:Other = Join-Path (Split-Path -Parent $script:Main) 'collega'
            & git clone $script:Origin $script:Other 2>&1 | Out-Null
            g $script:Other 'checkout', 'develop' | Out-Null
            function script:Publish-Other([string]$Branch) {
                g $script:Other 'push', 'origin', "origin/develop:refs/heads/$Branch" | Out-Null
            }
            function script:New-Feature($Id = 7, $Title = 'Il filtro degli ordini', $Tag = @()) { [pscustomobject]@{ Id = $Id; Title = $Title; Tag = @($Tag) } }
            function script:Get-OriginRef([string]$Branch) { (& git -C $script:Origin rev-parse --verify --quiet "refs/heads/$Branch" 2>$null) }
        }

        Context 'Get-FeatureGroupBranchName' {
            It 'feature/f7-slug per una funzionalita, bugfix/f7-slug con il tag bug' {
                Get-FeatureGroupBranchName (script:New-Feature 7 'Il filtro degli ordini') -TagBug 'bug' | Should -Be 'feature/f7-il-filtro-degli-ordini'
                Get-FeatureGroupBranchName (script:New-Feature 7 'Il filtro' @('altro', 'bug')) -TagBug 'bug' | Should -Be 'bugfix/f7-il-filtro'
            }
            It 'un titolo senza parole usa solo l id' {
                Get-FeatureGroupBranchName (script:New-Feature 7 '???') -TagBug 'bug' | Should -Be 'feature/f7'
            }
        }

        Context 'Find-FeatureGroupBranch' {
            It 'senza un ramo della funzionalita su origin da null' {
                Find-FeatureGroupBranch -Main $script:Main -IdFeature 7 | Should -BeNullOrEmpty
            }
            It 'lo trova per id anche se il prefisso e il titolo sono cambiati dopo la creazione' {
                script:Publish-Other 'bugfix/f7-un-altro-titolo-del-tutto'
                Find-FeatureGroupBranch -Main $script:Main -IdFeature 7 | Should -Be 'bugfix/f7-un-altro-titolo-del-tutto'
            }
            It 'non confonde la Feature 7 con la 70, ne con la card 7' {
                script:Publish-Other 'feature/f70-altra'
                script:Publish-Other 'feature/7-card-sette'
                script:Publish-Other 'fix/7-card-sette-bug'
                Find-FeatureGroupBranch -Main $script:Main -IdFeature 7 | Should -BeNullOrEmpty
            }
            It 'con due rami della stessa funzionalita si ferma: non sceglie lui' {
                script:Publish-Other 'feature/f7-a'
                script:Publish-Other 'bugfix/f7-b'
                { Find-FeatureGroupBranch -Main $script:Main -IdFeature 7 } | Should -Throw '*bugfix/f7-b*feature/f7-a*'
            }
        }

        Context 'Publish-FeatureGroupBranch' {
            It 'crea il ramo da origin/develop (non dal develop locale vecchio) e lo pubblica, senza toccare la copia principale' {
                $new = Add-Commit $script:Other 'b.txt' 'due'
                g $script:Other 'push', 'origin', 'develop' | Out-Null
                $r = Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug'
                $r | Should -Be 'feature/f7-il-filtro-degli-ordini'
                (script:Get-OriginRef $r).Trim() | Should -Be $new
                (g $script:Main 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be 'develop'
                @(g $script:Main 'branch', '--list', $r).Count | Should -Be 0
            }
            It 'una Feature con il tag bug da un ramo bugfix/' {
                Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature 8 'Errore nel conteggio' @('bug')) -TagBug 'bug' |
                    Should -Be 'bugfix/f8-errore-nel-conteggio'
                script:Get-OriginRef 'bugfix/f8-errore-nel-conteggio' | Should -Not -BeNullOrEmpty
            }
            It 'se il ramo c e gia (anche con un altro titolo) lo usa e non ne crea un secondo' {
                script:Publish-Other 'feature/f7-titolo-vecchio'
                Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug' | Should -Be 'feature/f7-titolo-vecchio'
                script:Get-OriginRef 'feature/f7-il-filtro-degli-ordini' | Should -BeNullOrEmpty
            }
            It 'chiamato due volte non fallisce e da lo stesso ramo' {
                $a = Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug'
                Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug' | Should -Be $a
            }
            It 'un push rifiutato perche un altro smistatore ha creato il ramo nel frattempo non e un errore: usa quello' {
                # l'hook di origin crea il ramo (con un altro titolo) e rifiuta il push, come una corsa fra due smistatori
                $hook = Join-Path $script:Origin 'hooks/pre-receive'
                Set-Content -LiteralPath $hook -Value "#!/bin/sh`nunset GIT_QUARANTINE_PATH`ngit update-ref refs/heads/feature/f7-creato-da-altri refs/heads/develop`nexit 1`n" -NoNewline
                $r = Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug'
                $r | Should -Be 'feature/f7-creato-da-altri'
            }
            It 'un push rifiutato per un altro motivo e un errore' {
                Set-Content -LiteralPath (Join-Path $script:Origin 'hooks/pre-receive') -Value "#!/bin/sh`nexit 1`n" -NoNewline
                { Publish-FeatureGroupBranch -Main $script:Main -Feature (script:New-Feature) -TagBug 'bug' } | Should -Throw '*push*'
            }
        }

        Context 'New-WorktreeCard -Base' {
            It 'il ramo della card nasce dalla base su origin, non da develop' {
                script:Publish-Other 'feature/f7-il-filtro'
                g $script:Other 'checkout', '-B', 'feature/f7-il-filtro', 'origin/feature/f7-il-filtro' | Out-Null
                $on_branch = Add-Commit $script:Other 'base.txt' 'sul ramo della funzionalita'
                g $script:Other 'push', 'origin', 'feature/f7-il-filtro' | Out-Null
                $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro'
                $r.Branch | Should -Be 'feature/42-aggiungi-il-filtro'
                (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $on_branch
                Test-Path (Join-Path $r.Folder 'base.txt') | Should -BeTrue
                # non traccia la base: un push non puo finire sul ramo della funzionalita
                (& git -C $r.Folder config --get "branch.$($r.Branch).merge") | Should -BeNullOrEmpty
            }
            It 'un ramo locale vecchio, gia contenuto in un ref remoto, si riporta alla base' {
                script:Publish-Other 'feature/f7-il-filtro'
                g $script:Other 'checkout', '-B', 'feature/f7-il-filtro', 'origin/feature/f7-il-filtro' | Out-Null
                $new = Add-Commit $script:Other 'base.txt' 'nuovo'
                g $script:Other 'push', 'origin', 'feature/f7-il-filtro' | Out-Null
                # un ramo locale della card, rimasto indietro, da un tentativo di prima: il suo commit sta in origin/develop
                g $script:Main 'branch', 'feature/42-aggiungi-il-filtro', $script:Initial | Out-Null
                $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro'
                (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $new
            }
            It 'un ramo locale con commit non pubblicati non si tocca: errore chiaro, il commit resta, nessun worktree' {
                script:Publish-Other 'feature/f7-il-filtro'
                g $script:Main 'branch', 'feature/42-aggiungi-il-filtro', $script:Initial | Out-Null
                $tmp = Join-Path (Split-Path -Parent $script:Main) 'tmp-lavoro'
                g $script:Main 'worktree', 'add', $tmp, 'feature/42-aggiungi-il-filtro' | Out-Null
                $lost = Add-Commit $tmp 'mio.txt' 'lavoro non pubblicato'
                g $script:Main 'worktree', 'remove', '--force', $tmp | Out-Null
                { New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro' } |
                    Should -Throw '*non pubblicati*'
                (g $script:Main 'rev-parse', 'feature/42-aggiungi-il-filtro' | Select-Object -First 1).Trim() | Should -Be $lost
                Test-Path (Join-Path $script:Root 'Repo.Prova\card-42') | Should -BeFalse
            }
            It 'se il ramo della card e gia su origin si riparte da quello, non dalla base' {
                script:Publish-Other 'feature/f7-il-filtro'
                g $script:Other 'checkout', '-B', 'feature/42-aggiungi-il-filtro', 'origin/feature/f7-il-filtro' | Out-Null
                $work = Add-Commit $script:Other 'card.txt' 'lavoro della card gia pubblicato'
                g $script:Other 'push', 'origin', 'feature/42-aggiungi-il-filtro' | Out-Null
                $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro'
                (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $work
                Test-Path (Join-Path $r.Folder 'card.txt') | Should -BeTrue
            }
            It 'il fetch pota i ref remoti spariti: un ramo della card cancellato su origin non e piu una partenza' {
                script:Publish-Other 'feature/f7-il-filtro'
                $base = (g $script:Other 'rev-parse', 'origin/feature/f7-il-filtro' | Select-Object -First 1).Trim()
                g $script:Other 'checkout', '-B', 'feature/42-aggiungi-il-filtro', 'origin/feature/f7-il-filtro' | Out-Null
                Add-Commit $script:Other 'card.txt' 'lavoro gia unito' | Out-Null
                g $script:Other 'push', 'origin', 'feature/42-aggiungi-il-filtro' | Out-Null
                # la copia principale lo vede, poi origin lo cancella (e il completamento della PR a farlo)
                g $script:Main 'fetch', 'origin' | Out-Null
                g $script:Other 'push', 'origin', '--delete', 'feature/42-aggiungi-il-filtro' | Out-Null
                $r = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro'
                (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $base
                Test-Path (Join-Path $r.Folder 'card.txt') | Should -BeFalse
            }
            It 'una base che non e su origin e un errore, e non crea niente' {
                { New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-non-c-e' } | Should -Throw
                Test-Path (Join-Path $script:Root 'Repo.Prova\card-42') | Should -BeFalse
            }
        }

        Context 'Remove-WorktreeCard -Destinazione' {
            BeforeEach {
                script:Publish-Other 'feature/f7-il-filtro'
                $script:Wt = New-WorktreeCard -AreaEntry $script:AreaEntry -Card (New-Card 42 'Aggiungi il filtro') -WorktreeRoot $script:Root -Base 'feature/f7-il-filtro'
                Add-Commit $script:Wt.Folder 'c.txt' 'lavoro' | Out-Null
                # la PR verso il ramo della funzionalita e completata: il ramo della funzionalita contiene il lavoro, develop no
                g $script:Wt.Folder 'push', 'origin', "$($script:Wt.Branch):feature/f7-il-filtro" | Out-Null
            }
            It 'cancella il ramo locale se la destinazione su origin lo contiene' {
                $r = Remove-WorktreeCard -AreaEntry $script:AreaEntry -Id 42 -Branch $script:Wt.Branch -Folder $script:Wt.Folder -WorktreeRoot $script:Root -Destination 'feature/f7-il-filtro'
                $r.DeletedBranch | Should -BeTrue
                @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 0
            }
            It 'senza destinazione guarda origin/develop, che non lo contiene: il ramo locale resta' {
                $r = Remove-WorktreeCard -AreaEntry $script:AreaEntry -Id 42 -Branch $script:Wt.Branch -Folder $script:Wt.Folder -WorktreeRoot $script:Root
                $r.DeletedBranch | Should -BeFalse
                @(g $script:Main 'branch', '--list', $script:Wt.Branch).Count | Should -Be 1
            }
        }

        # D52, gruppo 4: la card di chiusura ha un worktree vero ma in sola lettura: detached su origin/<ramo della funzionalita>, nella
        # cartella standard delle card. Nessun ramo suo, quindi niente commit che si possano pubblicare per sbaglio.
        Context 'Update-ClosingWorktree' {
            BeforeEach {
                script:Publish-Other 'feature/f7-il-filtro'
                $script:CardClosing = New-Card 22 'Collaudo funzionalita: il filtro'
                function script:New-BranchCommit([string]$File = 'sorella.txt') {
                    g $script:Other 'checkout', '-B', 'feature/f7-il-filtro', 'origin/feature/f7-il-filtro' | Out-Null
                    $c = Add-Commit $script:Other $File 'una sorella e entrata nel ramo'
                    g $script:Other 'push', 'origin', 'feature/f7-il-filtro' | Out-Null
                    $c
                }
            }

            It 'primo lancio: crea il worktree nella cartella standard, detached su origin/<ramo>, senza ramo locale' {
                $c1 = New-BranchCommit
                $r = Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root
                $r.Folder | Should -Be (Join-Path $script:Root 'Repo.Prova\card-22')
                (g $r.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $c1
                Test-Path (Join-Path $r.Folder 'sorella.txt') | Should -BeTrue
                # detached: nessun ramo, quindi nessun commit che qualcuno possa pubblicare per sbaglio con un push del ramo
                (g $r.Folder 'branch', '--show-current' | Out-String).Trim() | Should -BeNullOrEmpty
                & git -C $r.Folder symbolic-ref -q HEAD 2>$null; $LASTEXITCODE | Should -Not -Be 0
                @(g $script:Main 'branch', '--list', 'feature/f7-*').Count | Should -Be 0
                # la copia principale non si e mossa
                (g $script:Main 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be 'develop'
            }

            It 'a ogni lancio il worktree e riportato a origin/<ramo> aggiornato: una sorella entrata nel ramo si vede' {
                New-BranchCommit | Out-Null
                $first = Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root
                $c2 = New-BranchCommit 'altra-sorella.txt'
                $second = Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root
                $second.Folder | Should -Be $first.Folder
                (g $second.Folder 'rev-parse', 'HEAD' | Select-Object -First 1).Trim() | Should -Be $c2
                Test-Path (Join-Path $second.Folder 'altra-sorella.txt') | Should -BeTrue
                (g $second.Folder 'branch', '--show-current' | Out-String).Trim() | Should -BeNullOrEmpty
            }

            It 'cio che un ruolo ha lasciato nei file tracciati non resta: il worktree torna com e il ramo' {
                New-BranchCommit | Out-Null
                $r = Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root
                Set-Content (Join-Path $r.Folder 'sorella.txt') 'modificato'
                Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root | Out-Null
                (Get-Content (Join-Path $r.Folder 'sorella.txt') -Raw).Trim() | Should -Be 'una sorella e entrata nel ramo'
            }

            It 'senza il ramo su origin da un errore che lo dice, e non crea la cartella' {
                { Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f9-non-c-e' -WorktreeRoot $script:Root } | Should -Throw '*feature/f9-non-c-e*'
                Test-Path (Join-Path $script:Root 'Repo.Prova\card-22') | Should -BeFalse
            }

            It 'una cartella che e sul ramo di una card (non detached) non si usa' {
                $wt = New-WorktreeCard -AreaEntry $script:AreaEntry -Card $script:CardClosing -WorktreeRoot $script:Root
                { Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root } | Should -Throw '*non e detached*'
                (g $wt.Folder 'branch', '--show-current' | Select-Object -First 1).Trim() | Should -Be $wt.Branch
            }

            It 'Remove-WorktreeCard toglie un worktree detached (anche sporco) senza toccare nessun ramo locale con lo stesso nome' {
                New-BranchCommit | Out-Null
                g $script:Main 'branch', 'feature/f7-il-filtro', 'origin/develop' | Out-Null
                $r = Update-ClosingWorktree -AreaEntry $script:AreaEntry -Card $script:CardClosing -Branch 'feature/f7-il-filtro' -WorktreeRoot $script:Root
                Set-Content (Join-Path $r.Folder 'sporco.txt') 'avanzo di una prova'
                $out = Remove-WorktreeCard -AreaEntry $script:AreaEntry -Id 22 -Branch 'feature/f7-il-filtro' -Folder $r.Folder -WorktreeRoot $script:Root
                Test-Path $r.Folder | Should -BeFalse
                $out.DeletedBranch | Should -BeFalse
                @(g $script:Main 'branch', '--list', 'feature/f7-il-filtro').Count | Should -Be 1
                Get-RegisteredWorktree $script:Main $r.Folder | Should -BeNullOrEmpty
            }

            It 'Remove-WorktreeCard rifiuta ancora una cartella che non e un worktree registrato' {
                $fake = Join-Path $script:Root 'Repo.Prova\card-22'
                New-Item -ItemType Directory $fake | Out-Null
                { Remove-WorktreeCard -AreaEntry $script:AreaEntry -Id 22 -Branch 'feature/f7-il-filtro' -Folder $fake -WorktreeRoot $script:Root } | Should -Throw '*non e un worktree*'
            }
        }
    }

    It 'git non apre prompt di credenziali: un fetch che le chiede fallisce invece di restare appeso' {
        # l'ambiente di chi lancia puo gia averle impostate: si tolgono prima, e si rimettono dopo
        $prima = @{ GIT_TERMINAL_PROMPT = $env:GIT_TERMINAL_PROMPT; GCM_INTERACTIVE = $env:GCM_INTERACTIVE }
        Remove-Item Env:GIT_TERMINAL_PROMPT, Env:GCM_INTERACTIVE -ErrorAction SilentlyContinue
        try {
            InModuleScope Worktree -Parameters @{ P = $script:Main } {
                param($P)
                (Invoke-Git $P @('-c', 'alias.vedi=!echo "$GIT_TERMINAL_PROMPT/$GCM_INTERACTIVE"', 'vedi')) | Should -Be '0/never'
            }
            # e dopo la chiamata l'ambiente di chi lancia e com'era
            $env:GIT_TERMINAL_PROMPT | Should -BeNullOrEmpty
        }
        finally { foreach ($k in $prima.Keys) { Set-Item "Env:$k" $prima[$k] -ErrorAction SilentlyContinue } }
    }
}

Describe 'Impronta del worktree' {
    BeforeEach {
        $script:Wt = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Wt | Out-Null
        & git init -b feature/7-prova $script:Wt 2>&1 | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Wt '.gitignore') -Value 'bin/'
        Add-Commit $script:Wt 'a.txt' 'uno' | Out-Null
        $script:Prima = Get-WorktreeFingerprint -Folder $script:Wt
    }

    It 'un worktree che nessuno ha toccato non ha differenze' {
        @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt)).Count | Should -Be 0
    }

    It 'l impronta salvata nello stato (JSON) e riletta si confronta come quella appena presa' {
        $reread = $script:Prima | ConvertTo-Json | ConvertFrom-Json -AsHashtable
        @(Compare-WorktreeFingerprint -Prima $reread -Dopo (Get-WorktreeFingerprint -Folder $script:Wt)).Count | Should -Be 0
    }

    It 'un file nuovo e una differenza, con il suo nome' {
        Set-Content -LiteralPath (Join-Path $script:Wt 'nuovo.txt') -Value 'x'
        $d = @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt))
        $d.Count | Should -Be 1
        $d[0] | Should -Match 'nuovo\.txt'
    }

    It 'un file che git ignora (il prodotto di una build) non e una differenza' {
        New-Item -ItemType Directory (Join-Path $script:Wt 'bin') | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Wt 'bin/x.dll') -Value 'x'
        @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt)).Count | Should -Be 0
    }

    It 'un file tracciato modificato e una differenza, con il suo nome' {
        Set-Content -LiteralPath (Join-Path $script:Wt 'a.txt') -Value 'due'
        $d = @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt))
        $d.Count | Should -Be 1
        $d[0] | Should -Match 'a\.txt'
    }

    It 'un commit e una differenza, con il commit di prima e quello di dopo' {
        $new = Add-Commit $script:Wt 'b.txt' 'due'
        $d = @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt))
        ($d -join ' ') | Should -Match $script:Prima['head'].Substring(0, 7)
        ($d -join ' ') | Should -Match $new.Substring(0, 7)
    }

    It 'un altro ramo sullo stesso commit e una differenza' {
        g $script:Wt 'checkout', '-b', 'altro' | Out-Null
        $d = @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt))
        ($d -join ' ') | Should -Match 'altro'
    }

    It 'un file gia modificato che cambia ancora e una differenza, anche se git status e uguale' {
        Set-Content -LiteralPath (Join-Path $script:Wt 'a.txt') -Value 'due'
        $dirty = Get-WorktreeFingerprint -Folder $script:Wt
        Set-Content -LiteralPath (Join-Path $script:Wt 'a.txt') -Value 'tre'
        $dopo = Get-WorktreeFingerprint -Folder $script:Wt
        $dopo['state'] | Should -Be $dirty['state']
        @(Compare-WorktreeFingerprint -Prima $dirty -Dopo $dopo).Count | Should -Be 1
    }

    It 'piu file cambiati di quanti se ne elencano: dice quanti restano fuori' {
        1..4 | ForEach-Object { Set-Content -LiteralPath (Join-Path $script:Wt "n$_.txt") -Value 'x' }
        $d = @(Compare-WorktreeFingerprint -Prima $script:Prima -Dopo (Get-WorktreeFingerprint -Folder $script:Wt) -MaxFiles 3)
        $d[0] | Should -Match 'altri 1'
    }
}
