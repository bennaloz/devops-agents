BeforeAll {
    # D53: i moduli che chiamano Get-Config (Card, MemoriaRepo, Sessioni) leggono impostazioni.json dalla cartella dati: non quella vera di chi lancia i test.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Card.psm1') -Force
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:CardPs1 = Join-Path $script:Repo 'src/card.ps1'

    # La configurazione vera, senza il controllo dei brief (arrivano col task 8).
    $global:FxConfig = [pscustomobject]@{
        States = Get-Content (Join-Path $script:Repo 'config/stati.json') -Raw | ConvertFrom-Json
        Roles = Get-Content (Join-Path $script:Repo 'config/ruoli.json') -Raw | ConvertFrom-Json
        Map = Get-Content (Join-Path $script:Repo 'config/mappa.json') -Raw | ConvertFrom-Json
        Limits = Get-Content (Join-Path $script:Repo 'config/limiti.json') -Raw | ConvertFrom-Json
    }
}

AfterAll { Remove-Variable FxConfig, FxCard, FxComments -Scope Global -ErrorAction SilentlyContinue }

Describe 'Card' {
    BeforeEach {
        Mock Get-Config -ModuleName Card { $global:FxConfig }
        Mock Get-AdoCard -ModuleName Card { $global:FxCard }
        Mock Get-AdoComments -ModuleName Card { $global:FxComments }
        Mock Get-AdoTaskChildren -ModuleName Card { @() }
        Mock Add-AdoComment -ModuleName Card { 99 }
        Mock Set-AdoCard -ModuleName Card { 21 }
        Mock Add-OurReview -ModuleName Card { }
        $global:FxCard = [pscustomobject]@{ Id = 5; Revision = 20; Type = 'User Story'; Title = 'Titolo di prova'
            Description = 'Descrizione di prova'; Criteria = 'Criteri di prova'; State = $global:FxConfig.States.new; Tag = @($global:FxConfig.States.tagAgents)
            Area = 'DevOps.Agents\AI\Stime'; CreatedBy = $null }
        $global:FxComments = @()
    }

    Context 'Read-Card' {
        It 'mostra titolo, descrizione e criteri' {
            $t = Read-Card -Id 5
            $t | Should -BeLike '*Titolo di prova*'
            $t | Should -BeLike '*Descrizione di prova*'
            $t | Should -BeLike '*Criteri di prova*'
        }

        It 'non supera i 10 commenti e li mette dal più vecchio al più nuovo' {
            $global:FxComments = 1..15 | ForEach-Object {
                [pscustomobject]@{ Id = $_; Author = 'X'; Text = "testo-$_"; When = '2026-11-16' } }
            $t = Read-Card -Id 5
            ([regex]::Matches($t, 'testo-\d+')).Count | Should -Be 10
            $t | Should -Not -BeLike '*testo-5*' -Because 'sono tenuti gli ultimi 10: dal 6 al 15'
            $t | Should -BeLike '*testo-6*'
            $t.IndexOf('testo-6') | Should -BeLessThan $t.IndexOf('testo-15')
            $t.IndexOf('testo-14') | Should -BeLessThan $t.IndexOf('testo-15')
        }
    }

    Context 'Read-Card: tag e funzionalita (D52, gruppo 4)' {
        BeforeEach {
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'La funzione'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @(5, 6, 22) } }
            Mock Get-AdoFeatureChildren -ModuleName Card { @(
                    [pscustomobject]@{ Id = 5; State = 'In feature branch'; Tag = @('agents'); Type = 'User Story'; Title = 'Prima sorella' }
                    [pscustomobject]@{ Id = 6; State = 'In development'; Tag = @('agents', 'no-test-deploy'); Type = 'Bug'; Title = 'Seconda sorella' }
                    [pscustomobject]@{ Id = 22; State = 'New'; Tag = @('agents', 'collaudo-funzionalita'); Type = 'User Story'; Title = 'Collaudo funzionalita: La funzione' }) }
        }

        It 'mostra i tag della card' {
            $global:FxCard.Tag = @('agents', 'human-test')
            Read-Card -Id 5 | Should -Match "TAG\r?\nagents, human-test"
        }

        It 'una card senza padre non legge la Feature e non ha la sezione della funzionalita' {
            $t = Read-Card -Id 5
            $t | Should -Not -BeLike '*FUNZIONALITA*'
            Should -Invoke Get-AdoFeature -ModuleName Card -Times 0 -Exactly
        }

        It 'una card di una funzionalita mostra la Feature (id, titolo, stato) e le sorelle (id, titolo, stato, tag) senza la chiusura' {
            $global:FxCard | Add-Member ParentId 7 -Force
            $t = Read-Card -Id 5
            $t | Should -BeLike '*FUNZIONALITA*'
            $t | Should -Match ([regex]::Escape('Feature 7 [Active] La funzione'))
            $t | Should -Match ([regex]::Escape('#6 [In development] Seconda sorella (agents, no-test-deploy)'))
            $t | Should -BeLike '*card di chiusura: #22*'
            $t | Should -BeLike '*questa card e una sorella*'
            $t | Should -Not -Match ([regex]::Escape('#22 [New]'))
        }

        It 'sulla card di chiusura lo dice, e le sorelle sono le altre figlie' {
            $global:FxCard.Id = 22
            $global:FxCard | Add-Member ParentId 7 -Force
            $t = Read-Card -Id 22
            $t | Should -BeLike '*questa card e la card di chiusura*'
            $t | Should -Match ([regex]::Escape('#5 [In feature branch] Prima sorella'))
        }

        It 'un padre che non e una Feature, o una Feature senza card di chiusura, non e una funzionalita' {
            $global:FxCard | Add-Member ParentId 7 -Force
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 7; Type = 'Epic'; Title = 'x'; State = 'New'; Tag = @(); Area = 'x'; ChildrenIds = @(5) } }
            Read-Card -Id 5 | Should -Not -BeLike '*FUNZIONALITA*'
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'x'; State = 'New'; Tag = @(); Area = 'x'; ChildrenIds = @(5) } }
            Mock Get-AdoFeatureChildren -ModuleName Card { @([pscustomobject]@{ Id = 5; State = 'New'; Tag = @(); Type = 'User Story'; Title = 'a' }) }
            Read-Card -Id 5 | Should -Not -BeLike '*FUNZIONALITA*'
        }

        It 'se la Feature non si legge la lettura della card non salta: lo dice' {
            $global:FxCard | Add-Member ParentId 7 -Force
            Mock Get-AdoFeature -ModuleName Card { throw 'ADO non risponde' }
            $t = Read-Card -Id 5
            $t | Should -BeLike '*FUNZIONALITA*non si legge*ADO non risponde*'
            $t | Should -BeLike '*Titolo di prova*'
        }
    }

    Context 'Set-CardHumanTest' {
        It 'rifiuta un ruolo che non e responsabile' {
            { Set-CardHumanTest -Id 5 -Role 'dev' -Reason 'x' } | Should -Throw '*solo responsabile*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }
        It 'senza motivo non fa niente' {
            { Set-CardHumanTest -Id 5 -Role 'responsabile' -Reason ' ' } | Should -Throw '*motivo*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }
        It 'per responsabile aggiunge il tag human-test e scrive il motivo sulla card' {
            Set-CardHumanTest -Id 5 -Role 'responsabile' -Reason 'Il criterio sul layout lo giudica una persona.'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains $global:FxConfig.States.tagHumanTest }
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match '^\[responsabile\]' -and $Text -match 'human-test' -and $Text -match 'layout' }
        }
    }

    Context 'Read-Card: il deploy in Test scelto' {
        It 'mostra i parametri dell ultimo commento di deploy, anche se e fuori dagli ultimi 10' {
            $deploy = [pscustomobject]@{ Id = 1; Author = 'X'; When = 'd'; Text = "[responsabile] Parametri del deploy in Test: deployDatabases, deployStime`n`nPerche: x" }
            $global:FxComments = @($deploy) + @(2..15 | ForEach-Object { [pscustomobject]@{ Id = $_; Author = 'X'; Text = "testo-$_"; When = 'd' } })
            $t = Read-Card -Id 5
            $t | Should -Match "DEPLOY IN TEST\r?\ndeployDatabases, deployStime"
        }

        It 'D59: con la voce collaudo dice che si prova nell.ambiente Docker della card, non che manca la scelta' {
            $global:FxConfig.Map.areas[0] | Add-Member -NotePropertyName acceptance -NotePropertyValue ([pscustomobject]@{ compose = 'c.yaml'; ports = @('WEB') }) -Force
            try {
                $t = Read-Card -Id 5
                $t | Should -Match "DEPLOY IN TEST\r?\nsi prova nell.ambiente Docker della card \(D59\)"
                $t | Should -Not -Match 'nessuna scelta'
            }
            finally { $global:FxConfig.Map.areas[0].PSObject.Properties.Remove('acceptance') }
        }

        It 'senza scelta lo dice' {
            $t = Read-Card -Id 5
            $t | Should -Match "DEPLOY IN TEST\r?\nnessuna scelta"
        }
    }

    Context 'Add-CardComment' {
        It 'aggiunge prefisso e riga di attribuzione' {
            Add-CardComment -Id 5 -Role 'dev' -Text 'fatto' | Should -Be 99
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text.StartsWith('[dev] fatto') -and $Text.EndsWith('— scritto da Claude (dev)') }
        }

        It 'non raddoppia prefisso e firma se il ruolo li ha gia scritti (visto nel pilota sulla card 6)' {
            $text = "[reviewer] Revisione superata`n`n— scritto da Claude (reviewer)"
            Add-CardComment -Id 5 -Role 'reviewer' -Text $text | Out-Null
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Text -eq "[reviewer] Revisione superata`n`n— scritto da Claude (reviewer)" }
        }
    }

    Context 'Move-Card' {
        It 'accetta nuova -> pronto per responsabile e registra la revisione scritta' {
            Move-Card -Id 5 -Role 'responsabile' -State 'readyToDevelop' | Should -Be 21
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq $global:FxConfig.States.readyToDevelop }
            Should -Invoke Add-OurReview -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Revision -eq 21 }
        }

        It 'per ogni coppia (da, a) il responsabile passa solo se la coppia e nella sua lista' {
            $config = $global:FxConfig
            $keys = @($config.States.PSObject.Properties.Name | Where-Object { $_ -notlike 'tag*' -and $_ -notlike 'feature*' })
            $allowed = @($config.Roles.responsabile.transitions | ForEach-Object { "$($_[0])>$($_[1])" })
            $allowed.Count | Should -BeGreaterThan 0
            foreach ($da in $keys) {
                foreach ($a in $keys) {
                    $global:FxCard.State = $config.States.$da
                    $outcome = try { Move-Card -Id 5 -Role 'responsabile' -State $a | Out-Null; 'passa' } catch { 'rifiutata' }
                    $expected = if ("$da>$a" -in $allowed) { 'passa' } else { 'rifiutata' }
                    $outcome | Should -Be $expected -Because "$da -> $a"
                }
            }
        }

        It 'rifiuta inReview -> pronto per responsabile (destinazione valida, origine sbagliata)' {
            $global:FxCard.State = $global:FxConfig.States.inReview
            { Move-Card -Id 5 -Role 'responsabile' -State 'readyToDevelop' } | Should -Throw
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'rifiuta qualunque transizione per dev' {
            $config = $global:FxConfig
            $keys = @($config.States.PSObject.Properties.Name | Where-Object { $_ -notlike 'tag*' -and $_ -notlike 'feature*' })
            foreach ($da in $keys) {
                $global:FxCard.State = $config.States.$da
                foreach ($a in $keys) {
                    { Move-Card -Id 5 -Role 'dev' -State $a } | Should -Throw
                }
            }
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'rifiuta una chiave di stato sconosciuta' {
            { Move-Card -Id 5 -Role 'responsabile' -State 'inventato' } | Should -Throw '*sconosciuto*'
        }
    }

    Context 'Set-CardCriteria' {
        It 'rifiuta dev' {
            { Set-CardCriteria -Id 5 -Role 'dev' -Text 'x' } | Should -Throw
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'scrive i criteri per responsabile' {
            Set-CardCriteria -Id 5 -Role 'responsabile' -Text 'nuovi criteri'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Criteria -eq 'nuovi criteri' }
        }
    }

    Context 'Set-CardNoTest' {
        # niente prova in Test: lo decide responsabile quando nessun criterio si verifica nell'ambiente di Test, e lo motiva
        It 'rifiuta un ruolo che non e responsabile' {
            { Set-CardNoTest -Id 5 -Role 'dev' -Reason 'x' } | Should -Throw '*solo responsabile*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'senza motivo non fa niente' {
            { Set-CardNoTest -Id 5 -Role 'responsabile' -Reason '  ' } | Should -Throw '*motivo*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'per responsabile aggiunge il tag e scrive il motivo sulla card' {
            Set-CardNoTest -Id 5 -Role 'responsabile' -Reason 'I criteri misurano la durata della pr-validation: si vedono in CI, non in Test.'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains $global:FxConfig.States.tagNoTestDeploy }
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match '^\[responsabile\]' -and $Text -match 'Test' -and $Text -match 'pr-validation' }
        }
    }

    # D43: i parametri del deploy in Test li sceglie il responsabile, fra i booleani deploy* dello YAML della pipeline
    Context 'Set-CardDeploy' {
        BeforeEach {
            # la card 5 e nell'area di Stime: pipeline 115 nella mappa
            Mock Get-AdoCardBranch -ModuleName Card { 'feature/5-x' }
            Mock Get-AdoDeployParameters -ModuleName Card { @('deployStime', 'deployDatabases') }
        }

        It 'D59: su un componente con la voce collaudo non c e niente da scegliere: risponde senza errore e non scrive il commento' {
            $global:FxConfig.Map.areas[0] | Add-Member -NotePropertyName acceptance -NotePropertyValue ([pscustomobject]@{ compose = 'c.yaml'; ports = @('WEB') }) -Force
            try {
                $r = Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche"
                $r | Should -Match 'nell.ambiente Docker della card \(D59\)'
                $r | Should -Match 'non e un motivo per senza-test'
                Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
                Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 0 -Exactly
            }
            finally { $global:FxConfig.Map.areas[0].PSObject.Properties.Remove('acceptance') }
        }

        It 'rifiuta un ruolo che non e responsabile' {
            { Set-CardDeploy -Id 5 -Role 'dev' -Text "deployStime`nperche" } | Should -Throw '*solo responsabile*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'scrive il commento di deploy con i parametri e il perche, che lo smistatore rilegge' {
            $r = Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployDatabases, deployStime`nLa card cambia lo schema`ne il componente"
            $r | Should -Match 'deployDatabases, deployStime'
            $r | Should -Match 'feature/5-x'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match "^\[responsabile\] Parametri del deploy in Test: deployDatabases, deployStime`n" -and
                $Text -match "Perche: La card cambia lo schema`ne il componente" }
            $global:FxWritten = $null
            Mock Add-AdoComment -ModuleName Card { $global:FxWritten = $Text; 99 }
            Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployDatabases deployStime`nperche" | Out-Null
            @(Get-DeployChoice @([pscustomobject]@{ Id = 1; Text = $global:FxWritten })) | Should -Be @('deployDatabases', 'deployStime')
        }

        It 'legge l elenco sul ramo della card e, senza ramo, su develop' {
            Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche" | Out-Null
            Should -Invoke Get-AdoCardBranch -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Project -eq 'Acme.AI' -and $Repo -eq 'Acme.AI' -and $CardId -eq 5 }
            Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Project -eq 'Acme.AI' -and $PipelineId -eq 115 -and $Branch -eq 'feature/5-x' }
            Mock Get-AdoCardBranch -ModuleName Card { $null }
            Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche" | Out-Null
            Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Branch -eq 'develop' }
        }

        It 'rifiuta un nome che non e fra i booleani deploy* dello YAML, e dice quali ci sono' {
            { Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime, allowDatabaseDataLoss`nperche" } |
                Should -Throw '*parametro di deploy sconosciuto: allowDatabaseDataLoss*deployStime, deployDatabases*'
            { Set-CardDeploy -Id 5 -Role 'responsabile' -Text "DeployStime`nperche" } | Should -Throw '*sconosciuto: DeployStime*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'senza nomi o senza perche non scrive niente' -ForEach @(
            @{ Text = ''; Expected = '*parametri*' }
            @{ Text = "`n`nsolo il perche"; Expected = '*parametri*' }
            @{ Text = 'deployStime'; Expected = '*perche*' }
            @{ Text = "deployStime`n   "; Expected = '*perche*' }
        ) {
            { Set-CardDeploy -Id 5 -Role 'responsabile' -Text $Text } | Should -Throw $Expected
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'un nome ripetuto si scrive una volta' {
            Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime, deployStime`nperche" | Out-Null
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Text -match 'Parametri del deploy in Test: deployStime\r?\n' }
        }

        It 'un componente senza deploy in Test nella mappa: errore che rimanda a senza-test' {
            $global:FxCard.Area = 'DevOps.Agents\Workflow\Forms'
            $map = $global:FxConfig.Map | ConvertTo-Json -Depth 5 | ConvertFrom-Json
            foreach ($v in $map.areas) { $v.PSObject.Properties.Remove('pipelineDeploy') }
            $global:FxMapWithout = [pscustomobject]@{ States = $global:FxConfig.States; Roles = $global:FxConfig.Roles; Map = $map }
            Mock Get-Config -ModuleName Card { $global:FxMapWithout }
            { Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployForms`nperche" } | Should -Throw '*senza-test*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        Context 'la card di chiusura di una funzionalita (D52)' {
            BeforeEach {
                $global:FxCard | Add-Member ParentId 50
                Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 50; Type = 'Feature'; Title = 'F'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @(4, 5, 6) } }
                Mock Get-AdoFeatureChildren -ModuleName Card {
                    @([pscustomobject]@{ Id = 4; State = 'Active'; Tag = @(); Type = 'User Story' },
                      [pscustomobject]@{ Id = 5; State = 'Draft'; Tag = @('collaudo-funzionalita', 'agents'); Type = 'User Story' },
                      [pscustomobject]@{ Id = 6; State = 'Active'; Tag = @(); Type = 'Bug' }) }
                Mock Get-AdoCardBranch -ModuleName Card { 'feature/f50-funzionalita' }
            }

            It 'la card di chiusura legge i parametri sul ramo della funzionalita, cercato per id della Feature' {
                $r = Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche"
                Should -Invoke Get-AdoCardBranch -ModuleName Card -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 50 -and $Repo -eq 'Acme.AI' }
                Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/f50-funzionalita' }
                $r | Should -Match 'feature/f50-funzionalita'
            }

            It 'la chiusura con il ramo della funzionalita non ancora pubblicato ripiega su develop, come una card isolata' {
                Mock Get-AdoCardBranch -ModuleName Card { $null }
                $r = Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche"
                Should -Invoke Get-AdoCardBranch -ModuleName Card -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 50 }
                Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Branch -eq 'develop' }
                $r | Should -Match 'ramo develop'
            }

            It 'una sorella della funzionalita (non la chiusura) legge sul suo ramo, come una card isolata' {
                Mock Get-AdoFeatureChildren -ModuleName Card {
                    @([pscustomobject]@{ Id = 5; State = 'Active'; Tag = @(); Type = 'User Story' },
                      [pscustomobject]@{ Id = 6; State = 'Draft'; Tag = @('collaudo-funzionalita'); Type = 'User Story' }) }
                Mock Get-AdoCardBranch -ModuleName Card { 'feature/5-x' }
                Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche" | Out-Null
                Should -Invoke Get-AdoCardBranch -ModuleName Card -Times 1 -Exactly -ParameterFilter { $CardId -eq 5 }
                Should -Invoke Get-AdoDeployParameters -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' }
            }

            It 'una card isolata non legge la Feature: nessuna chiamata in piu' {
                $global:FxCard.ParentId = $null
                Set-CardDeploy -Id 5 -Role 'responsabile' -Text "deployStime`nperche" | Out-Null
                Should -Invoke Get-AdoFeature -ModuleName Card -Times 0 -Exactly
                Should -Invoke Get-AdoFeatureChildren -ModuleName Card -Times 0 -Exactly
            }
        }
    }

    Context 'Set-CardPrDescription' {
        BeforeEach {
            $script:file = Join-Path $TestDrive 'descrizione.md'
            [System.IO.File]::WriteAllText($script:file, "## Misure`nTempo: 12 minuti, perché più veloce`n", [System.Text.UTF8Encoding]::new($false))
            Mock Get-LinkedAdoPr -ModuleName Card { [pscustomobject]@{ Id = 1019; State = 'active'; Title = 'Base'; Project = 'P'; Repo = 'R'; Branch = 'feature/5-x' } }
            Mock Get-AdoPrDescription -ModuleName Card { "[Card 5](http://x/5): Titolo`n`n🤖 Generated with [Claude Code](https://claude.com/claude-code)" }
            Mock Set-AdoPrDescription -ModuleName Card { }
        }

        It 'scrive il file dopo il link alla card, con gli accenti' {
            $r = Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file
            Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 1019 -and $Project -eq 'P' -and $Repo -eq 'R' -and $Description -eq "[Card 5](http://x/5): Titolo`n`n## Misure`nTempo: 12 minuti, perché più veloce" }
            $r | Should -Match '1019'
        }

        It 'con una descrizione senza il link lo rifà dalla card' {
            Mock Get-AdoPrDescription -ModuleName Card { 'testo scritto a mano' }
            Mock Get-AdoUrlCard -ModuleName Card { "http://x/$Id" }
            Set-CardPrDescription -Id 5 -Role 'responsabile' -File $script:file | Out-Null
            Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Description.StartsWith("[Card 5](http://x/5)`n`n## Misure") }
        }

        It 'rifiuta un testo oltre il tetto e non scrive' {
            [System.IO.File]::WriteAllText($script:file, ('a' * 4000), [System.Text.UTF8Encoding]::new($false))
            { Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file } | Should -Throw '*al massimo*'
            Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 0 -Exactly
        }

        It 'il reviewer non puo' {
            { Set-CardPrDescription -Id 5 -Role 'reviewer' -File $script:file } | Should -Throw '*solo dev e responsabile*'
            Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 0 -Exactly
        }

        It 'file mancante o vuoto non scrive' {
            { Set-CardPrDescription -Id 5 -Role 'dev' -File (Join-Path $TestDrive 'no.md') } | Should -Throw '*non trovato*'
            Set-Content -LiteralPath $script:file -Value '  '
            { Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file } | Should -Throw '*vuoto*'
            Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 0 -Exactly
        }

        Context 'senza una PR attiva' {
            BeforeEach {
                Mock Get-LinkedAdoPr -ModuleName Card { $null }
                Mock Get-AdoUrlCard -ModuleName Card { "http://x/$Id" }
                Mock Add-CardComment -ModuleName Card { 1 }
            }

            It 'salva il testo in un commento marcato e non tocca la PR' {
                $r = Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file
                Should -Invoke Add-CardComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                    $Id -eq 5 -and $Role -eq 'dev' -and $Text -eq "Descrizione della PR:`n`n## Misure`nTempo: 12 minuti, perché più veloce" }
                Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 0 -Exactly
                $r | Should -Match 'non ha ancora una PR'
            }

            It 'una PR gia completata vale come nessuna PR' {
                Mock Get-LinkedAdoPr -ModuleName Card { [pscustomobject]@{ Id = 9; State = 'completed'; Project = 'P'; Repo = 'R'; Branch = 'x' } }
                Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file | Out-Null
                Should -Invoke Add-CardComment -ModuleName Card -Times 1 -Exactly
                Should -Invoke Set-AdoPrDescription -ModuleName Card -Times 0 -Exactly
            }

            It 'rifiuta un testo che nella PR non starebbe' {
                [System.IO.File]::WriteAllText($script:file, ('a' * 4000), [System.Text.UTF8Encoding]::new($false))
                { Set-CardPrDescription -Id 5 -Role 'dev' -File $script:file } | Should -Throw '*al massimo*'
                Should -Invoke Add-CardComment -ModuleName Card -Times 0 -Exactly
            }
        }
    }

    Context 'Set-CardPrTitle' {
        BeforeEach {
            Mock Get-LinkedAdoPr -ModuleName Card { [pscustomobject]@{ Id = 1019; State = 'active'; Title = 'Base'; Project = 'P'; Repo = 'R'; Branch = 'feature/5-x' } }
            Mock Set-AdoPrTitle -ModuleName Card { }
            Mock Start-AdoReevaluation -ModuleName Card { 2 }
        }

        It 'rinomina la PR della card e rilancia la validazione' {
            $r = Set-CardPrTitle -Id 5 -Role 'dev' -Title '  feat: Base  '
            Should -Invoke Get-LinkedAdoPr -ModuleName Card -Times 1 -Exactly -ParameterFilter { $CardId -eq 5 }
            Should -Invoke Set-AdoPrTitle -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Project -eq 'P' -and $Repo -eq 'R' -and $Id -eq 1019 -and $Title -eq 'feat: Base' }
            Should -Invoke Start-AdoReevaluation -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' }
            $r | Should -Match '1019'
        }

        It 'il collaudatore e il reviewer non possono' {
            { Set-CardPrTitle -Id 5 -Role 'reviewer' -Title 'feat: x' } | Should -Throw '*solo dev e responsabile*'
            Should -Invoke Set-AdoPrTitle -ModuleName Card -Times 0 -Exactly
        }

        It 'senza una PR attiva non tocca niente' {
            Mock Get-LinkedAdoPr -ModuleName Card { [pscustomobject]@{ Id = 1019; State = 'completed'; Project = 'P'; Repo = 'R'; Branch = 'feature/5-x' } }
            { Set-CardPrTitle -Id 5 -Role 'responsabile' -Title 'feat: x' } | Should -Throw '*PR attiva*'
            Should -Invoke Set-AdoPrTitle -ModuleName Card -Times 0 -Exactly
        }

        It 'senza titolo non fa niente' {
            { Set-CardPrTitle -Id 5 -Role 'dev' -Title '   ' } | Should -Throw '*titolo*'
            Should -Invoke Get-LinkedAdoPr -ModuleName Card -Times 0 -Exactly
        }
    }

    Context 'New-Card' {
        BeforeAll {
            $script:AreaOk = 'DevOps.Agents\AI\Stime'
            $script:Complete = "## Descrizione`nFare la cosa.`n`n## Criteri di accettazione`n- funziona`n`n## Recinto`nsolo src/`n`n## Riferimenti`nspec 3`n"
            function New-FileCard($Text) {
                $f = Join-Path $TestDrive ([guid]::NewGuid().ToString() + '.md')
                Set-Content -LiteralPath $f -Value $Text -Encoding UTF8
                $f
            }
        }
        BeforeEach {
            $script:OldRole = $env:ATTREZZI_RUOLO
            $env:ATTREZZI_RUOLO = $null
            Mock New-AdoCard -ModuleName Card {
                [pscustomobject]@{ Id = 77; State = $global:FxConfig.States.draft; Type = $Type; Title = $Title; Area = $Area; Tag = @() } }
            Mock Get-AdoCurrentUser -ModuleName Card { [pscustomobject]@{ Id = 'u-9'; Name = 'Titolare'; Email = 'titolare@example.invalid' } }
            # D60: ogni card sta in una Feature; questa raggruppa soltanto (nessuna card di chiusura), come la maggior parte
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 50; Type = 'Feature'; Title = 'F'; State = 'Active'; Tag = @(); Area = 'altra'; ChildrenIds = @() } }
            Mock Get-AdoFeatureChildren -ModuleName Card { @() }
        }
        AfterEach { $env:ATTREZZI_RUOLO = $script:OldRole }

        It 'D52, gruppo 5: New-Card non fa mai nascere in New: nessuna chiamata a Set-AdoCard con uno stato, per nessun tipo ne opzione' {
            foreach ($type in 'User Story', 'Bug') {
                New-Card -Type $type -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 -NoTest -HumanTest | Out-Null
            }
            Should -Invoke Set-AdoCard -ModuleName Card -Times 2 -Exactly -ParameterFilter { $AddTag }
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly -ParameterFilter { $PSBoundParameters.ContainsKey('State') }
            # e card.ps1 non ha un parametro per chiederlo
            (Get-Command New-Card).Parameters.Keys | Should -Not -Contain 'InNew'
            (Get-Command New-Card).Parameters.Keys | Should -Not -Contain 'State'
        }

        It 'crea la card, poi le da il tag agenti, criteri e descrizione composta' {
            $r = New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50
            $r.Id | Should -Be 77
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 77 -and $AddTag -contains $global:FxConfig.States.tagAgents }
            Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Type -eq 'User Story' -and $Title -eq 'T' -and $Area -eq 'DevOps.Agents\AI\Stime' -and
                -not $Tag -and $Criteria -like '*funziona*' -and
                $Description -like '*Fare la cosa*' -and $Description -like '*solo src/*' -and $Description -like '*spec 3*' -and
                $Description -notlike '*funziona*' }
        }

        It 'senza l indirizzo dell utente non crea la card: nascerebbe senza padrone e nessuno smistatore la prenderebbe' {
            Mock Get-AdoCurrentUser -ModuleName Card { [pscustomobject]@{ Id = 'u-9'; Name = 'Titolare'; Email = $null } }
            { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*indirizzo*'
            Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'con -SenzaTest la card nasce con il tag no-test-deploy accanto ad agents' {
            New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 -NoTest | Out-Null
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $AddTag -contains $global:FxConfig.States.tagAgents -and $AddTag -contains $global:FxConfig.States.tagNoTestDeploy }
        }

        It 'con -ProvaUmana la card nasce con il tag human-test: in Test la prova una persona' {
            New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 -HumanTest | Out-Null
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $AddTag -contains $global:FxConfig.States.tagHumanTest }
        }

        It 'assegna la card a chi la crea: il suo smistatore la fara avanzare' {
            New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 | Out-Null
            Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $AssignedTo -eq 'titolare@example.invalid' }
        }

        It 'con -Dopo passa le card precedenti a New-AdoCard' {
            New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 -Dopo 11, 12 | Out-Null
            Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { @($Dopo).Count -eq 2 -and $Dopo[0] -eq 11 -and $Dopo[1] -eq 12 }
        }

        It 'senza -Dopo non passa predecessori' {
            New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 | Out-Null
            Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { -not $Dopo }
        }

        It 'rifiuta una sezione mancante dicendo quale' {
            $t = $script:Complete -replace '(?s)## Recinto.*?(?=## Riferimenti)', ''
            { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $t) -Feature 50 } | Should -Throw '*Recinto*'
            Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'rifiuta una sezione vuota dicendo quale' {
            $t = $script:Complete -replace '(?s)## Riferimenti.*', "## Riferimenti`n   `n"
            { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $t) -Feature 50 } | Should -Throw '*Riferimenti*'
            Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'rifiuta un file che non esiste' {
            { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (Join-Path $TestDrive 'non-c-e.md') } | Should -Throw
        }

        It 'rifiuta un tipo diverso da User Story e Bug' {
            { New-Card -Type 'Task' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw
        }

        It 'rifiuta un area assente da mappa.json' {
            { New-Card -Type 'Bug' -Title 'T' -Area 'Altro\Area' -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*Altro*'
            Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'e vietato dentro una sessione di ruolo' {
            $env:ATTREZZI_RUOLO = 'dev'
            { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*ruolo*'
            $msg = try { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50; '' } catch { $_.Exception.Message }
            $msg | Should -Not -BeLike '*ATTREZZI*'
            Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'da errore se la card non nasce in bozza, senza spostarla' {
            Mock New-AdoCard -ModuleName Card { [pscustomobject]@{ Id = 78; State = $global:FxConfig.States.new; Tag = @() } }
            { New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw "*$($global:FxConfig.States.draft)*"
            # nessuna chiamata che dia il tag agenti alla card nata nello stato sbagliato
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
            Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { -not $Tag }
        }

        Context 'D52: Feature e card della funzionalita' {
            BeforeEach {
                $global:FxConfig.Limits.activeFeatureGroups = $true
                $global:FxCreate = [System.Collections.Generic.List[object]]::new()
                Mock New-AdoCard -ModuleName Card {
                    $id = 100 + $global:FxCreate.Count
                    $global:FxCreate.Add([pscustomobject]@{ Id = $id; Type = $Type; Title = $Title; Tag = $Tag; Parent = $Parent; Criteria = $Criteria; Area = $Area })
                    [pscustomobject]@{ Id = $id; State = $global:FxConfig.States.draft; Type = $Type; Title = $Title; Area = $Area; Tag = @() } }
                Mock Get-AdoFeature -ModuleName Card {
                    [pscustomobject]@{ Id = $Id; Type = $global:FxFeatureType; Title = 'F'; State = $global:FxFeatureState; Tag = @(); Area = $global:FxFeatureArea; ChildrenIds = @(4, 5) } }
                Mock Get-AdoFeatureChildren -ModuleName Card { @($global:FxChildren) }
                $global:FxFeatureType = 'Feature'; $global:FxFeatureState = 'Active'; $global:FxFeatureArea = $script:AreaOk
                $global:FxChildren = @([pscustomobject]@{ Id = 4; State = 'Active'; Tag = @(); Type = 'User Story' },
                                    [pscustomobject]@{ Id = 5; State = 'Draft'; Tag = @('collaudo-funzionalita', 'agents'); Type = 'User Story' })
            }
            AfterEach { $global:FxConfig.Limits.activeFeatureGroups = $false }
            AfterAll { Remove-Variable FxCreate, FxFeatureType, FxFeatureState, FxFeatureArea, FxChildren -Scope Global -ErrorAction SilentlyContinue }

            It 'con l interruttore spento -Tipo Feature si rifiuta e non crea niente' {
                $global:FxConfig.Limits.activeFeatureGroups = $false
                { New-Card -Type 'Feature' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*D52 non è ancora attiva*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It 'con l interruttore spento -Feature si rifiuta e non legge nemmeno la Feature' {
                $global:FxConfig.Limits.activeFeatureGroups = $false
                { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*D52 non è ancora attiva*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
                Should -Invoke Get-AdoFeature -ModuleName Card -Times 0 -Exactly
            }

            It '-Tipo Feature crea la Feature e la sua card di chiusura figlia, con tag e titolo' {
                $r = New-Card -Type 'Feature' -Title 'Il filtro' -Area $script:AreaOk -File (New-FileCard $script:Complete)
                $global:FxCreate.Count | Should -Be 2
                $f, $c = $global:FxCreate
                $f.Type | Should -Be 'Feature'
                $f.Title | Should -Be 'Il filtro'
                @($f.Tag) | Should -BeNullOrEmpty
                $f.Parent | Should -BeNullOrEmpty
                $c.Type | Should -Be 'User Story'
                $c.Title | Should -Be 'Collaudo funzionalità: Il filtro'
                $c.Parent | Should -Be $f.Id
                $c.Area | Should -Be $script:AreaOk
                $c.Criteria | Should -BeLike '*funziona*'
                $f.Criteria | Should -BeNullOrEmpty -Because 'il tipo Feature non ha il campo dei criteri'
                Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                    $Id -eq $c.Id -and $AddTag -contains 'agents' -and $AddTag -contains 'collaudo-funzionalita' }
                $r.Id | Should -Be $f.Id
                $r.Closing.Id | Should -Be $c.Id
            }

            It '-Tipo Feature -Bug da alla Feature il tag bug, alla chiusura no' {
                New-Card -Type 'Feature' -Bug -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) | Out-Null
                @($global:FxCreate[0].Tag) | Should -Be @('bug')
                @($global:FxCreate[1].Tag) | Should -BeNullOrEmpty
            }

            It '-Bug senza -Tipo Feature si rifiuta' {
                { New-Card -Type 'Bug' -Bug -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*-Bug*Feature*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It '-Tipo Feature con -Feature si rifiuta, e con -Dopo, -SenzaTest o -ProvaUmana (la Feature non li usa)' {
                { New-Card -Type 'Feature' -Feature 50 -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*Feature*'
                { New-Card -Type 'Feature' -Dopo 3 -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*-Dopo*'
                { New-Card -Type 'Feature' -NoTest -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*-NoTest*'
                { New-Card -Type 'Feature' -HumanTest -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*-HumanTest*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It 'se la chiusura non si crea l errore dice quale Feature e rimasta, e la chiusura non prende tag' {
                Mock New-AdoCard -ModuleName Card {
                    if ($Type -eq 'Feature') { [pscustomobject]@{ Id = 100; State = $global:FxConfig.States.draft; Tag = @() } } else { throw 'ADO non risponde' } }
                $msg = try { New-Card -Type 'Feature' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete); '' } catch { $_.Exception.Message }
                $msg | Should -BeLike '*Feature 100*'
                $msg | Should -BeLike '*ADO non risponde*'
                Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It 'se la chiusura nasce ma la marcatura fallisce l errore riporta l id della chiusura e quello della Feature' {
                Mock Set-AdoCard -ModuleName Card { throw 'tag rifiutati' }
                $msg = try { New-Card -Type 'Feature' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete); '' } catch { $_.Exception.Message }
                $msg | Should -BeLike '*Feature 100*'
                $msg | Should -BeLike '*card di chiusura 101*'
                $msg | Should -BeLike '*tag rifiutati*'
            }

            It 'se la chiusura non nasce l errore non inventa un id di chiusura' {
                Mock New-AdoCard -ModuleName Card {
                    if ($Type -eq 'Feature') { [pscustomobject]@{ Id = 100; State = $global:FxConfig.States.draft; Tag = @() } } else { throw 'ADO non risponde' } }
                $msg = try { New-Card -Type 'Feature' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete); '' } catch { $_.Exception.Message }
                $msg | Should -Not -BeLike '*card di chiusura 1*'
            }

            It 'la chiusura che non nasce in bozza non prende i tag' {
                Mock New-AdoCard -ModuleName Card { [pscustomobject]@{ Id = 100 + $Title.Length; State = $(if ($Type -eq 'Feature') { $global:FxConfig.States.draft } else { $global:FxConfig.States.new }); Tag = @() } }
                { New-Card -Type 'Feature' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw "*$($global:FxConfig.States.draft)*"
                Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It '-Feature crea una card figlia della Feature, con il tag agenti' {
                $r = New-Card -Type 'User Story' -Title 'Pezzo' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50
                $global:FxCreate.Count | Should -Be 1
                $global:FxCreate[0].Parent | Should -Be 50
                $global:FxCreate[0].Type | Should -Be 'User Story'
                Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                    $Id -eq 100 -and $AddTag -contains 'agents' -and $AddTag -notcontains 'collaudo-funzionalita' }
                Should -Invoke Get-AdoFeatureChildren -ModuleName Card -Times 1 -Exactly -ParameterFilter { @($ChildrenIds) -contains 5 }
                $r.Id | Should -Be 100
            }

            It '-Feature accetta anche un Bug, e -Dopo' {
                New-Card -Type 'Bug' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 -Dopo 4 | Out-Null
                Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Type -eq 'Bug' -and $Parent -eq 50 -and $Dopo -contains 4 }
            }

            It '-Feature rifiuta un area diversa da quella della Feature' {
                $global:FxFeatureArea = 'DevOps.Agents\AI\Altro'
                { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*area*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It '-Feature rifiuta una Feature <Stato>' -ForEach @(@{ State = 'Resolved' }, @{ State = 'Closed' }, @{ State = 'Removed' }) {
                $global:FxFeatureState = $State
                { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw "*$State*"
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It '-Feature rifiuta un work item che non e una Feature' {
                $global:FxFeatureType = 'Epic'
                { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 } | Should -Throw '*non e una Feature*'
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }

            It 'D60: -Feature accetta una Feature senza card di chiusura (raggruppa soltanto), anche in un area diversa' {
                $global:FxChildren = @([pscustomobject]@{ Id = 4; State = 'Active'; Tag = @(); Type = 'User Story' })
                New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 | Out-Null
                Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly
            }

            It 'D60: con la sola chiusura Removed la Feature raggruppa soltanto, e la card nasce' {
                $global:FxChildren = @([pscustomobject]@{ Id = 5; State = 'Removed'; Tag = @('collaudo-funzionalita'); Type = 'User Story' })
                New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) -Feature 50 | Out-Null
                Should -Invoke New-AdoCard -ModuleName Card -Times 1 -Exactly
            }

            It 'D60: una card senza -Feature si rifiuta, senza leggere Feature e senza creare niente' {
                { New-Card -Type 'User Story' -Title 'T' -Area $script:AreaOk -File (New-FileCard $script:Complete) } | Should -Throw '*-Feature*'
                Should -Invoke Get-AdoFeature -ModuleName Card -Times 0 -Exactly
                Should -Invoke New-AdoCard -ModuleName Card -Times 0 -Exactly
            }
        }
    }

    # D52, gruppo 5: la correzione che il responsabile della card di chiusura scrive, e le Bug che lo smistatore crea.
    Context 'Add-CardCorrezione (D52, gruppo 5)' {
        BeforeEach {
            Mock Get-Config -ModuleName Card { $global:FxConfig }
            # la card 5 e la card di chiusura della Feature 7; la 6 e una sorella
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'F'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @(5, 6) } }
            Mock Get-AdoFeatureChildren -ModuleName Card { @(
                    [pscustomobject]@{ Id = 5; State = 'Automated test'; Tag = @('agents', 'collaudo-funzionalita'); Type = 'User Story'; Title = 'Collaudo' }
                    [pscustomobject]@{ Id = 6; State = 'In feature branch'; Tag = @('agents'); Type = 'User Story'; Title = 'Pezzo' }) }
            $global:FxCard | Add-Member -NotePropertyName ParentId -NotePropertyValue 7 -Force
            $global:FxWritten = $null
            Mock Add-AdoComment -ModuleName Card { $global:FxWritten = $Text; 99 }
            $script:Text = "tecnico`n=== Il totale non somma`nIl totale ignora le righe scontate.`nAtteso: le somma."
        }
        AfterAll { Remove-Variable FxWritten -Scope Global -ErrorAction SilentlyContinue }

        It 'solo il responsabile: dev non scrive correzioni' {
            { Add-CardCorrection -Id 5 -Role 'dev' -Text $script:Text } | Should -Throw '*solo responsabile*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'solo sulla card di chiusura: una card isolata si rifiuta, senza leggere la Feature' {
            $global:FxCard.ParentId = $null
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text $script:Text } | Should -Throw '*card di chiusura*'
            Should -Invoke Get-AdoFeature -ModuleName Card -Times 0 -Exactly
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'solo sulla card di chiusura: una sorella della stessa Feature si rifiuta' {
            $global:FxCard.Id = 6
            { Add-CardCorrection -Id 6 -Role 'responsabile' -Text $script:Text } | Should -Throw '*card di chiusura*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'la prima riga deve essere tecnico o prodotto' {
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text "urgente`n=== T`nD" } | Should -Throw '*tecnico*prodotto*'
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text "=== T`nD" } | Should -Throw '*tecnico*prodotto*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'serve un titolo e una descrizione: senza uno dei due si rifiuta' {
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text "tecnico`nsolo testo senza titolo" } | Should -Throw '*===*'
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text "tecnico`n=== Solo il titolo" } | Should -Throw '*testo*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'una correzione per comando: due titoli si rifiutano' {
            { Add-CardCorrection -Id 5 -Role 'responsabile' -Text "tecnico`n=== Uno`nA`n=== Due`nB" } | Should -Throw '*una sola correzione*'
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }

        It 'scrive un solo commento firmato [responsabile] con la marca, che lo smistatore rilegge cosi come e' {
            Add-CardCorrection -Id 5 -Role 'responsabile' -Text $script:Text | Out-Null
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 5 }
            $global:FxWritten | Should -BeLike '[[]responsabile] Correzione: tecnico*'
            $c = @(Get-WrittenCorrections @([pscustomobject]@{ Id = 9; Text = $global:FxWritten }))
            $c.Count | Should -Be 1
            $c[0].Type | Should -Be 'tecnico'
            $c[0].Title | Should -Be 'Il totale non somma'
            $c[0].Description | Should -Be "Il totale ignora le righe scontate.`nAtteso: le somma."
        }

        It 'il tipo prodotto passa' {
            Add-CardCorrection -Id 5 -Role 'responsabile' -Text "prodotto`n=== Quale arrotondamento`nDue strade, serve una scelta." | Out-Null
            $global:FxWritten | Should -BeLike '[[]responsabile] Correzione: prodotto*'
        }
    }

    Context 'le Bug che lo smistatore crea (D52, gruppo 5)' {
        BeforeEach {
            $global:FxCreate = [System.Collections.Generic.List[object]]::new()
            Mock New-AdoCard -ModuleName Card {
                $global:FxCreate.Add([pscustomobject]@{ Type = $Type; Title = $Title; Area = $Area; Description = $Description; Criteria = $Criteria; Parent = $Parent; AssignedTo = $AssignedTo; Tag = $Tag })
                [pscustomobject]@{ Id = 300; State = $global:FxConfig.States.draft; Type = $Type; Title = $Title; Area = $Area; Tag = @() } }
            $script:Feat = [pscustomobject]@{ Id = 7; Title = 'La funzione'; Area = 'DevOps.Agents\AI\Stime'; State = 'Active'; Tag = @() }
        }
        AfterAll { Remove-Variable FxCreate, FxOrder -Scope Global -ErrorAction SilentlyContinue }

        It 'correzione tecnica: una Bug figlia della Feature, nell area della Feature, con il tag agenti, in New' {
            $correction = [pscustomobject]@{ Id = 41; Type = 'tecnico'; Title = 'Il totale non somma'; Description = 'Il totale ignora le righe scontate.' }
            $b = New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'titolare@example.invalid'
            $b.Id | Should -Be 300
            $global:FxCreate.Count | Should -Be 1
            $global:FxCreate[0].Type | Should -Be 'Bug'
            $global:FxCreate[0].Title | Should -Be 'Il totale non somma'
            $global:FxCreate[0].Parent | Should -Be 7
            $global:FxCreate[0].Area | Should -Be 'DevOps.Agents\AI\Stime'
            $global:FxCreate[0].AssignedTo | Should -Be 'titolare@example.invalid'
            $global:FxCreate[0].Description | Should -BeLike '*Il totale ignora le righe scontate.*'
            $global:FxCreate[0].Description | Should -BeLike '*#22*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 300 -and $AddTag -contains 'agents' -and $State -eq 'New' }
        }

        It 'la configurazione la da lo smistatore: i creatori non la rileggono' {
            Mock Get-Config -ModuleName Card { throw 'non si rilegge' }
            $correction = [pscustomobject]@{ Id = 41; Type = 'tecnico'; Title = 'T'; Description = 'D' }
            { New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'a@b.c' } | Should -Not -Throw
            { New-CardAlignDevelop -Config $global:FxConfig -Feature $script:Feat -Branch 'feature/f7-x' -AssignedTo 'a@b.c' } | Should -Not -Throw
        }

        It 'correzione di prodotto: resta in Draft con il tag agenti, e il via a New lo da una persona' {
            $correction = [pscustomobject]@{ Id = 42; Type = 'prodotto'; Title = 'Quale arrotondamento'; Description = 'Serve una scelta.' }
            New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'titolare@example.invalid' | Out-Null
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Id -eq 300 -and $AddTag -contains 'agents' }
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly -ParameterFilter { $State }
        }

        It 'la Bug che non nasce in Draft non prende ne tag ne stato' {
            Mock New-AdoCard -ModuleName Card { [pscustomobject]@{ Id = 301; State = $global:FxConfig.States.new; Tag = @() } }
            $correction = [pscustomobject]@{ Id = 41; Type = 'tecnico'; Title = 'T'; Description = 'D' }
            { New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'a@b.c' } | Should -Throw "*$($global:FxConfig.States.draft)*"
            Should -Invoke Set-AdoCard -ModuleName Card -Times 0 -Exactly
        }

        It 'allinea-develop: titolo, criteri, tag agents e allinea-develop, direttamente in Ready to develop (dev parte senza il responsabile), figlia della Feature' {
            $b = New-CardAlignDevelop -Config $global:FxConfig -Feature $script:Feat -Branch 'feature/f7-la-funzione' -AssignedTo 'titolare@example.invalid'
            $b.Id | Should -Be 300
            $global:FxCreate[0].Type | Should -Be 'Bug'
            $global:FxCreate[0].Title | Should -Be 'Allinea feature/f7-la-funzione a develop'
            $global:FxCreate[0].Criteria | Should -Be 'la PR feature/f7-la-funzione → develop non ha conflitti'
            $global:FxCreate[0].Parent | Should -Be 7
            $global:FxCreate[0].Area | Should -Be 'DevOps.Agents\AI\Stime'
            $global:FxCreate[0].Description | Should -BeLike '*origin/develop*'
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Id -eq 300 -and $AddTag -contains 'agents' -and $AddTag -contains 'allinea-develop' -and $State -eq 'Ready to develop' }
        }

        It 'DopoNascita gira appena la Bug esiste, prima di tag e stato' {
            $global:FxOrder = [System.Collections.Generic.List[string]]::new()
            Mock Set-AdoCard -ModuleName Card { $global:FxOrder.Add('tag'); 21 }
            $correction = [pscustomobject]@{ Id = 41; Type = 'tecnico'; Title = 'T'; Description = 'D' }
            New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'a@b.c' -AfterBirth { param($b) $global:FxOrder.Add("nata $($b.Id)") } | Out-Null
            @($global:FxOrder) | Should -Be @('nata 300', 'tag')
        }

        It 'se tag o stato falliscono dopo la nascita l errore dice quale Bug e nata e cosa completare a mano; DopoNascita e gia girata' {
            Mock Set-AdoCard -ModuleName Card { throw 'tag rifiutati' }
            $global:FxOrder = [System.Collections.Generic.List[string]]::new()
            $correction = [pscustomobject]@{ Id = 41; Type = 'tecnico'; Title = 'T'; Description = 'D' }
            $msg = try { New-FeatureGroupCorrectionCard -Config $global:FxConfig -Feature $script:Feat -Closing 22 -Correction $correction -AssignedTo 'a@b.c' -AfterBirth { param($b) $global:FxOrder.Add('marca') }; '' } catch { $_.Exception.Message }
            $msg | Should -BeLike '*Bug 300*'
            $msg | Should -BeLike '*a mano*'
            $msg | Should -BeLike '*agents*'
            $msg | Should -BeLike '*New*'
            $msg | Should -BeLike '*tag rifiutati*'
            @($global:FxOrder) | Should -Be @('marca')
            $msg2 = try { New-CardAlignDevelop -Config $global:FxConfig -Feature $script:Feat -Branch 'feature/f7-x' -AssignedTo 'a@b.c'; '' } catch { $_.Exception.Message }
            $msg2 | Should -BeLike '*Bug 300*'
            $msg2 | Should -BeLike '*allinea-develop*'
            $msg2 | Should -BeLike '*Ready to develop*'
        }
    }
}

Describe 'card.ps1' {
    BeforeAll {
        # card.ps1 di una radice di prova (src, config e ruoli copiati) con funzionalitaAttive spento: il test dichiara il valore,
        # non dipende da config/limiti.json, che e acceso. Ritorna il percorso del card.ps1 della radice.
        function New-CardPs1WithDisabledFunctionalities {
            . (Join-Path $PSScriptRoot 'finti/Radice.ps1')
            $root = New-TestRoot -Folder $TestDrive -Limits @{ activeFeatureGroups = $false }
            Copy-Item (Join-Path $script:Repo 'src') (Join-Path $root 'src') -Recurse
            Join-Path $root 'src/card.ps1'
        }
        # -Script: un altro card.ps1 (per esempio quello di una radice di prova con i limiti scelti dal test)
        function Invoke-CardPs1($Id, $Role, [string[]]$Arguments, [string]$Script = $script:CardPs1) {
            $old = @($env:ATTREZZI_CARD, $env:ATTREZZI_RUOLO)
            $env:ATTREZZI_CARD = $Id; $env:ATTREZZI_RUOLO = $Role
            try {
                $out = & pwsh -NoProfile -File $Script @Arguments 2>&1
                [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out | Out-String) }
            }
            finally { $env:ATTREZZI_CARD = $old[0]; $env:ATTREZZI_RUOLO = $old[1] }
        }
    }

    It 'esce con codice 1 e un messaggio se manca ATTREZZI_CARD' {
        $r = Invoke-CardPs1 $null 'dev' @('leggi')
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*ATTREZZI_CARD*'
    }

    It 'esce con codice 1 e un messaggio se manca ATTREZZI_RUOLO' {
        $r = Invoke-CardPs1 '5' $null @('leggi')
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*ATTREZZI_RUOLO*'
    }

    It 'esce con codice 1 su un comando sconosciuto, senza chiamare Azure DevOps' {
        $r = Invoke-CardPs1 '5' 'dev' @('boh')
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*sconosciuto*'
    }

    It 'crea esce con codice 1 dentro una sessione di ruolo' {
        $r = Invoke-CardPs1 '5' 'dev' @('crea', '-Type', 'Bug', '-Title', 'T', '-Area', 'x', '-File', 'y.md')
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*ruolo*'
        $r.Text | Should -Not -BeLike '*ATTREZZI*'
    }

    It 'crea non richiede ATTREZZI_CARD e ATTREZZI_RUOLO: l errore viene dal file, non dalle variabili' {
        $r = Invoke-CardPs1 $null $null @('crea', '-Type', 'Bug', '-Title', 'T', '-Area', 'x', '-File', 'non-esiste.md')
        $r.Code | Should -Be 1
        $r.Text | Should -Not -BeLike '*ATTREZZI_*'
        $r.Text | Should -BeLike '*non-esiste*'
    }

    It 'crea accetta -Dopo con una lista "11,12" (arriva come stringa sola): l errore successivo viene dal file' {
        $r = Invoke-CardPs1 $null $null @('crea', '-Type', 'Bug', '-Title', 'T', '-Area', 'x', '-File', 'non-esiste.md', '-Dopo', '11,12')
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*non-esiste*'
    }

    It 'D52: crea -Tipo Feature con la funzionalita spenta esce con 1 e lo dice, prima di guardare il file' {
        $r = Invoke-CardPs1 $null $null @('crea', '-Type', 'Feature', '-Bug', '-Title', 'T', '-Area', 'x', '-File', 'non-esiste.md') -Script (New-CardPs1WithDisabledFunctionalities)
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*D52 non è ancora attiva*'
        $r.Text | Should -Not -BeLike '*non-esiste*'
    }

    It 'D52: crea -Feature con la funzionalita spenta esce con 1 e lo dice' {
        $r = Invoke-CardPs1 $null $null @('crea', '-Type', 'User Story', '-Feature', '50', '-Title', 'T', '-Area', 'x', '-File', 'non-esiste.md') -Script (New-CardPs1WithDisabledFunctionalities)
        $r.Code | Should -Be 1
        $r.Text | Should -BeLike '*D52 non è ancora attiva*'
    }

    It 'crea rifiuta un -Dopo che non e fatto di numeri' {
        $r = Invoke-CardPs1 $null $null @('crea', '-Type', 'Bug', '-Title', 'T', '-Area', 'x', '-File', 'non-esiste.md', '-Dopo', 'abc')
        $r.Code | Should -Be 1
        $r.Text | Should -Not -BeLike '*non-esiste*'
    }

    Context 'testo da stdin' {
        BeforeAll {
            function Invoke-CardInProcess($Role, $Command, $Stdin, $Argument) {
                $old = @($env:ATTREZZI_CARD, $env:ATTREZZI_RUOLO, [Console]::In)
                $env:ATTREZZI_CARD = '5'; $env:ATTREZZI_RUOLO = $Role
                [Console]::SetIn([IO.StringReader]::new([string]$Stdin))
                try {
                    $global:LASTEXITCODE = 0
                    if ($Argument) { $null = & $script:CardPs1 $Command $Argument 2>&1 } else { $null = & $script:CardPs1 $Command 2>&1 }
                    $global:LASTEXITCODE
                }
                finally { $env:ATTREZZI_CARD = $old[0]; $env:ATTREZZI_RUOLO = $old[1]; [Console]::SetIn($old[2]) }
            }
        }
        BeforeEach {
            Mock Get-Config -ModuleName Card { $global:FxConfig }
            Mock Add-AdoComment -ModuleName Card { 99 }
            Mock Set-AdoCard -ModuleName Card { 21 }
        }

        It 'commenta arriva intatto da stdin: dollaro, backtick e trattino iniziale' {
            $global:FxText = '-Area non valida: $null e $x, vedi `src/Ado.psm1:224` e `regole`' + "`nseconda riga"
            Invoke-CardInProcess 'reviewer' 'commenta' ($global:FxText + "`r`n") | Should -Be 0
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter {
                $Text -eq ("[reviewer] " + $global:FxText + "`n`n— scritto da Claude (reviewer)") }
        }

        It 'criteri arriva intatto da stdin' {
            $global:FxText = 'dato $x il risultato e `y`'
            Invoke-CardInProcess 'responsabile' 'criteri' $global:FxText | Should -Be 0
            Should -Invoke Set-AdoCard -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Criteria -eq $global:FxText }
        }

        It 'un testo passato come argomento da errore e indica stdin, senza scrivere niente' {
            Invoke-CardInProcess 'dev' 'commenta' '' 'ciao' | Should -Be 1
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
            $r = Invoke-CardPs1 '5' 'dev' @('commenta', 'ciao')
            $r.Code | Should -Be 1
            $r.Text | Should -BeLike '*stdin*'
        }

        It 'deploy prende parametri e perche da stdin e scrive il commento' {
            Mock Get-AdoCard -ModuleName Card { [pscustomobject]@{ Id = 5; Area = 'DevOps.Agents\AI\Stime'; State = 'New'; Tag = @() } }
            Mock Get-AdoCardBranch -ModuleName Card { $null }
            Mock Get-AdoDeployParameters -ModuleName Card { @('deployStime') }
            Invoke-CardInProcess 'responsabile' 'deploy' "deployStime`r`nil `$perche`r`n" | Should -Be 0
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Text -match 'Parametri del deploy in Test: deployStime' -and $Text -match 'Perche: il \$perche' }
            Invoke-CardInProcess 'responsabile' 'deploy' '' 'deployStime' | Should -Be 1
        }

        It 'D52: correzione prende tipo, titolo e descrizione da stdin (dollaro e backtick compresi) e scrive il commento' {
            Mock Get-AdoCard -ModuleName Card { [pscustomobject]@{ Id = 5; Area = 'x'; State = 'Automated test'; Tag = @(); ParentId = 7 } }
            Mock Get-AdoFeature -ModuleName Card { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'F'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @(5) } }
            Mock Get-AdoFeatureChildren -ModuleName Card { @([pscustomobject]@{ Id = 5; State = 'Automated test'; Tag = @('collaudo-funzionalita'); Type = 'User Story'; Title = 'C' }) }
            $featureGroupEntry = "tecnico`r`n=== Il `$totale`r`n" + 'Atteso: la `somma' + "`r`n"
            Invoke-CardInProcess 'responsabile' 'correzione' $featureGroupEntry | Should -Be 0
            Should -Invoke Add-AdoComment -ModuleName Card -Times 1 -Exactly -ParameterFilter { $Text -match 'Correzione: tecnico' -and $Text -match 'Titolo: Il \$totale' -and $Text -match 'la `somma' }
            Invoke-CardInProcess 'responsabile' 'correzione' '' 'tecnico' | Should -Be 1
            Invoke-CardInProcess 'dev' 'correzione' "tecnico`n=== T`nD" | Should -Be 1
        }

        It 'uno stdin vuoto da errore' {
            Invoke-CardInProcess 'dev' 'commenta' '' | Should -Be 1
            Should -Invoke Add-AdoComment -ModuleName Card -Times 0 -Exactly
        }
    }

    It 'i moduli si caricano in qualunque ordine lasciando al chiamante le funzioni di entrambi' {
        $src = Join-Path $script:Repo 'src'
        $orders = @(
            @('Ado', 'Card'), @('Card', 'Ado'), @('Card'), @('Stato', 'Card', 'Ado', 'Config'), @('Ado', 'Card', 'Stato')
        )
        foreach ($o in $orders) {
            $imports = ($o | ForEach-Object { "Import-Module '$src/$_.psm1' -Force" }) -join '; '
            $cmd = "$imports; foreach (`$f in 'Read-Card','Move-Card','Get-AdoCard','Set-AdoCard','Add-OurReview','Get-Config') { if (-not (Get-Command `$f -ErrorAction SilentlyContinue)) { Write-Output ('MANCA ' + `$f) } }; 'FINE'"
            $out = (& pwsh -NoProfile -Command $cmd 2>&1 | Out-String).Trim()
            $out | Should -Be 'FINE' -Because ($o -join ' > ')
        }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
