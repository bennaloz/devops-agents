BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Comune.psm1') -Force
}

Describe 'Get-DataFolder' {
    BeforeEach { $script:Old = $env:ATTREZZI_DATI }
    AfterEach { $env:ATTREZZI_DATI = $script:Old }

    It 'usa la variabile ATTREZZI_DATI se c e' {
        $env:ATTREZZI_DATI = 'C:\dati\prova'
        Get-DataFolder | Should -Be 'C:\dati\prova'
    }
    It 'senza variabile e la cartella di DevOps.Agents sotto LOCALAPPDATA' {
        $env:ATTREZZI_DATI = $null
        Get-DataFolder | Should -Be (Join-Path $env:LOCALAPPDATA 'DevOps.Agents')
    }
}

Describe 'Get-Field' {
    It 'legge da un oggetto, da un dizionario e da null' {
        Get-Field ([pscustomobject]@{ to = 1 }) 'to' | Should -Be 1
        Get-Field @{ to = 2 } 'to' | Should -Be 2
        Get-Field ([ordered]@{ to = 3 }) 'to' | Should -Be 3
        Get-Field $null 'to' | Should -BeNullOrEmpty
    }
    It 'un campo che non c e e null, anche in StrictMode' {
        Set-StrictMode -Version Latest
        Get-Field ([pscustomobject]@{ to = 1 }) 'b' | Should -BeNullOrEmpty
        Get-Field @{ to = 1 } 'b' | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-DataUtc' {
    It 'legge stringhe senza fuso come UTC, DateTime e vuoti' {
        (ConvertTo-DataUtc '2026-11-01T10:00:00Z').Hour | Should -Be 10
        (ConvertTo-DataUtc '2026-11-01T10:00:00').Hour | Should -Be 10
        (ConvertTo-DataUtc ([datetime]::new(2026, 11, 1, 10, 0, 0, [DateTimeKind]::Utc))).Hour | Should -Be 10
        ConvertTo-DataUtc '' | Should -BeNullOrEmpty
        ConvertTo-DataUtc $null | Should -BeNullOrEmpty
        ConvertTo-DataUtc 'non una data' | Should -BeNullOrEmpty
    }
}

Describe 'Get-StateKey' {
    BeforeAll {
        $script:States = [pscustomobject]@{ new = 'New'; inDevelopment = 'In development'; tagAgents = 'agenti' }
    }
    It 'dal nome allo stato alla chiave, senza badare alle maiuscole' {
        Get-StateKey $script:States 'in DEVELOPMENT' | Should -Be 'inDevelopment'
        Get-StateKey @{ new = 'New' } 'new' | Should -Be 'new'
    }
    It 'nome sconosciuto o vuoto: null. I tag non sono stati' {
        Get-StateKey $script:States 'Boh' | Should -BeNullOrEmpty
        Get-StateKey $script:States '' | Should -BeNullOrEmpty
        Get-StateKey $script:States 'agenti' | Should -BeNullOrEmpty
    }
}

Describe 'Get-ChiaveStato: i task hanno chiavi proprie' {
    It 'le chiavi task* sono stati di task, non di card: Closed e Removed restano della card anche se un task li condivide' {
        $s = [pscustomobject]@{ taskClosed = 'Closed'; closed = 'Closed'; taskRemoved = 'Removed'; removed = 'Removed' }
        Get-StateKey $s 'Closed' | Should -Be 'closed'
        Get-StateKey $s 'Removed' | Should -Be 'removed'
        Get-StateKey ([pscustomobject]@{ new = 'New'; taskClosed = 'Closed' }) 'Closed' | Should -BeNullOrEmpty
    }
}

Describe 'Get-ScheduledTaskLocation' {
    It 'da il percorso e il nome dell operazione dello smistatore: gli stessi per registrarla, toglierla e leggerne il prossimo giro' {
        $o = Get-ScheduledTaskLocation
        $o.Path | Should -Be '\DevOps.Agents\'
        $o.Name | Should -Be 'Smistatore'
    }
}

Describe 'Get-FileLog' {
    It 'un file per giorno nella cartella log dei dati' {
        Get-FileLog 'C:\dati' ([datetime]'2026-11-18T10:02:03') | Should -Be (Join-Path (Join-Path 'C:\dati' 'log') 'smistatore-2026-11-18.log')
    }
}

Describe 'Read-FilePat e Write-FilePat' {
    BeforeEach { $script:F = Join-Path $TestDrive ('pat-' + [guid]::NewGuid().ToString('N') + '.txt') }

    It 'un file in chiaro (il pat.txt di prima) si legge com e, senza spazi attorno' {
        Set-Content -LiteralPath $script:F -Value "  abc123segreto`r`n" -NoNewline
        Read-FilePat $script:F | Should -Be 'abc123segreto'
    }

    It 'un file scritto da Write-FilePat e cifrato su disco e torna uguale in lettura' {
        Write-FilePat $script:F 'abc123segreto'
        (Get-Content -LiteralPath $script:F -Raw) | Should -Not -Match 'abc123segreto'
        Read-FilePat $script:F | Should -Be 'abc123segreto'
    }

    It 'un file che non c e o e vuoto da una stringa vuota' {
        Read-FilePat (Join-Path $TestDrive 'non-esiste.txt') | Should -Be ''
        Set-Content -LiteralPath $script:F -Value '' -NoNewline
        Read-FilePat $script:F | Should -Be ''
    }

    It 'Write-FilePat crea la cartella che manca' {
        $p = Join-Path $TestDrive 'new/sotto/pat.txt'
        Write-FilePat $p 'x1'
        Read-FilePat $p | Should -Be 'x1'
    }
}

Describe 'Read-FilePat con un file cifrato non decifrabile' {
    It 'con l intestazione DPAPI e una decifratura che fallisce da un errore chiaro, senza il valore' {
        $f = Join-Path $TestDrive 'cifrato-altrui.txt'
        $body = '01000000d08c9ddf0115d1118c7a00c04fc297eb01000000SEGRETO-DI-ALTRI'
        Set-Content -LiteralPath $f -Value $body -NoNewline
        $msg = try { Read-FilePat $f; '' } catch { $_.Exception.Message }
        $msg | Should -Match 'cifrato ma non decifrabile da questo utente Windows'
        $msg | Should -Match 'Install-Attrezzi\.ps1 -Pat'
        $msg | Should -Not -Match 'SEGRETO-DI-ALTRI|01000000d08c9ddf'
    }
}

Describe 'Get-FilePatPath' {
    BeforeEach { $script:C = Join-Path $TestDrive ('c-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:C | Out-Null }

    It 'smistatore: pat-smistatore.txt se c e, altrimenti pat.txt' {
        Get-FilePatPath 'smistatore' $script:C | Should -Be (Join-Path $script:C 'pat.txt')
        Set-Content (Join-Path $script:C 'pat-smistatore.txt') 'x'
        Get-FilePatPath 'smistatore' $script:C | Should -Be (Join-Path $script:C 'pat-smistatore.txt')
    }

    It 'lettura: pat-smistatore-lettura.txt se c e, altrimenti pat-read-only.txt' {
        Get-FilePatPath 'lettura' $script:C | Should -Be (Join-Path $script:C 'pat-read-only.txt')
        Set-Content (Join-Path $script:C 'pat-smistatore-lettura.txt') 'x'
        Get-FilePatPath 'lettura' $script:C | Should -Be (Join-Path $script:C 'pat-smistatore-lettura.txt')
    }
}

# D43: il commento con cui il responsabile sceglie i parametri del deploy in Test. Lo scrive card.ps1 deploy, lo legge lo
# smistatore: il formato sta in Comune.psm1, una volta sola.
Describe 'Il commento di deploy del responsabile' {
    BeforeAll {
        function New-Comment($Id, [string]$Text) { [pscustomobject]@{ Id = $Id; Author = 'x'; Text = $Text; When = 'd' } }
        # come lo scrive card.ps1 (prefisso e firma di Add-CardCommento)
        function New-DeployComment($Id, [string[]]$Parameters, [string]$Why = 'serve') {
            New-Comment $Id ("[responsabile] $(ConvertTo-DeployCommentText -Parameters $Parameters -Why $Why)`n`n— scritto da Claude (responsabile)")
        }
    }

    It 'il testo ha i parametri sulla prima riga e il perche sotto' {
        $t = ConvertTo-DeployCommentText -Parameters @('deployDatabases', 'deployForms') -Why "lo schema cambia`ne anche il form"
        ($t -split "`n")[0] | Should -Be 'Parametri del deploy in Test: deployDatabases, deployForms'
        $t | Should -Match "Perche: lo schema cambia`ne anche il form"
    }

    It 'si rilegge cosi come si scrive' {
        $s = Get-DeployChoice @(New-DeployComment 3 @('deployDatabases', 'deployForms'))
        @($s) | Should -Be @('deployDatabases', 'deployForms')
    }

    It 'vale l ultimo, nell ordine degli id' {
        $s = Get-DeployChoice @((New-DeployComment 9 @('deployForms')), (New-Comment 10 '[responsabile] altro'), (New-DeployComment 4 @('deployDatabases')))
        @($s) | Should -Be @('deployForms')
    }

    It 'nessun commento di deploy: null' {
        Get-DeployChoice @((New-Comment 1 '[responsabile] criteri scritti'), (New-Comment 2 'una persona')) | Should -BeNullOrEmpty
        Get-DeployChoice @() | Should -BeNullOrEmpty
    }

    It 'vale solo se lo scrive il responsabile: lo smistatore e le persone non scelgono' {
        Get-DeployChoice @((New-Comment 1 '[smistatore] Parametri del deploy in Test: deployForms'), (New-Comment 2 'Parametri del deploy in Test: deployForms')) | Should -BeNullOrEmpty
        Get-DeployChoice @(New-Comment 1 '[dev] Parametri del deploy in Test: deployForms') | Should -BeNullOrEmpty
    }

    It 'la riga deve aprire il commento: citata in mezzo a un testo non conta' {
        Get-DeployChoice @(New-Comment 1 "[responsabile] ho visto che`nParametri del deploy in Test: deployForms") | Should -BeNullOrEmpty
    }

    It 'si legge anche nel testo html che Azure DevOps puo restituire, con backtick e grassetto attorno ai nomi' {
        $html = '<div><p>[responsabile] Parametri del deploy in Test: `deployDatabases`, **deployForms**</p><p>Perche: x &amp; y</p></div>'
        @(Get-DeployChoice @(New-Comment 5 $html)) | Should -Be @('deployDatabases', 'deployForms')
    }

    It 'un commento di deploy senza nomi non sceglie niente, e copre quelli di prima' {
        @(Get-DeployChoice @((New-DeployComment 4 @('deployForms')), (New-Comment 5 '[responsabile] Parametri del deploy in Test:'))).Count | Should -Be 0
    }
}

Describe 'Get-SceltaDeploy racchiusa in @()' {
    It 'senza commenti di deploy da un elenco vuoto, non un elemento null' {
        @(Get-DeployChoice @([pscustomobject]@{ Id = 1; Text = 'una persona' })).Count | Should -Be 0
    }
}

Describe 'stati.json: le chiavi di D52' {
    It 'ha inFeatureBranch e i tag della funzionalita' {
        $st = Get-Content (Join-Path $PSScriptRoot '../config/stati.json') -Raw | ConvertFrom-Json
        $st.inFeatureBranch | Should -Be 'In feature branch'
        $st.tagClosing | Should -Be 'collaudo-funzionalita'
        $st.tagBug | Should -Be 'bug'
        $st.tagAlignDevelop | Should -Be 'allinea-develop'
    }
    It 'inFeatureBranch e fra gli stati con ramo, fra readyToMerge e readyToRelease (D52, gruppo 3)' {
        $s = @(Get-StatesWithBranch)
        $s | Should -Contain 'inFeatureBranch'
        $s.IndexOf('inFeatureBranch') | Should -Be ($s.IndexOf('readyToMerge') + 1)
        # D61: fra In feature branch e Ready to release c'e Ready to deploy (test)
        $s.IndexOf('readyToDeployTest') | Should -Be ($s.IndexOf('inFeatureBranch') + 1)
        $s.IndexOf('readyToRelease') | Should -Be ($s.IndexOf('readyToDeployTest') + 1)
    }
}
Describe 'Get-CardDestination' {
    It 'senza destinazione salvata (card isolata, o stato di prima di D52) e develop' {
        Get-CardDestination @{ branch = 'feature/5-x' } | Should -Be 'develop'
        Get-CardDestination @{ destination = $null } | Should -Be 'develop'
        Get-CardDestination $null | Should -Be 'develop'
    }
    It 'con la destinazione salvata e quella, il ramo della funzionalita' {
        Get-CardDestination @{ destination = 'feature/f7-la-funzione' } | Should -Be 'feature/f7-la-funzione'
    }
}
Describe 'D52: il nome dei rami della funzionalita' {
    It 'i prefissi e la forma f<id> stanno qui: feature e bugfix, f7' {
        @(Get-FeatureGroupBranchPrefixes) | Should -Be @('feature', 'bugfix')
        Get-FeatureGroupBranchPrefix | Should -Be 'feature'
        Get-FeatureGroupBranchPrefix -Correction | Should -Be 'bugfix'
        Get-FeatureGroupAbbreviation 7 | Should -Be 'f7'
    }
    It 'la regex riconosce il ramo della Feature, con o senza slug, e non quello di un altra Feature ne di una card' {
        $r = Get-FeatureGroupBranchRegex 7
        'feature/f7-il-filtro' | Should -Match $r
        'bugfix/f7' | Should -Match $r
        'feature/f70-altra' | Should -Not -Match $r
        'feature/7-card' | Should -Not -Match $r
        'fix/f7-x' | Should -Not -Match $r
        'origin/feature/f7-x' | Should -Not -Match $r
        'origin/feature/f7-x' | Should -Match (Get-FeatureGroupBranchRegex 7 -Root 'origin/')
    }
}

Describe 'Get-ChiaveStato: gli stati della Feature' {
    It 'le chiavi feature* non sono stati delle card: Resolved non si traduce, e New resta la card' {
        $s = [pscustomobject]@{ new = 'New'; featureNew = 'New'; featureResolved = 'Resolved' }
        Get-StateKey $s 'Resolved' | Should -BeNullOrEmpty
        Get-StateKey $s 'New' | Should -Be 'new'
    }
}

# D52, gruppo 5: il commento con cui il responsabile della card di chiusura scrive una correzione. Lo scrive card.ps1 correzione,
# lo legge lo smistatore: il formato sta in Comune.psm1, una volta sola (come il deploy).
Describe 'Il commento di correzione del responsabile' {
    BeforeAll {
        function New-Comment($Id, [string]$Text) { [pscustomobject]@{ Id = $Id; Author = 'x'; Text = $Text; When = 'd' } }
        # come lo scrive card.ps1 (prefisso e firma di Add-CardCommento)
        function New-CorrectionComment($Id, [string]$Type = 'tecnico', [string]$Title = 'Il totale non somma', [string]$Description = "Il totale ignora le righe scontate.`nAtteso: le somma.") {
            New-Comment $Id ("[responsabile] $(ConvertTo-CorrectionCommentText -Type $Type -Title $Title -Description $Description)`n`n— scritto da Claude (responsabile)")
        }
    }

    It 'il testo ha la marca e il tipo sulla prima riga, il titolo sulla seconda e la descrizione sotto' {
        $t = ConvertTo-CorrectionCommentText -Type 'prodotto' -Title 'Quale arrotondamento' -Description "Due strade.`nServe una scelta."
        $lines = $t -split "`n"
        $lines[0] | Should -Be 'Correzione: prodotto'
        $lines[1] | Should -Be 'Titolo: Quale arrotondamento'
        $t | Should -Match "Due strade\.`nServe una scelta\."
    }

    It 'si rilegge cosi come si scrive, con l id del commento, senza la firma' {
        $c = @(Get-WrittenCorrections @(New-CorrectionComment 12))
        $c.Count | Should -Be 1
        $c[0].Id | Should -Be 12
        $c[0].Type | Should -Be 'tecnico'
        $c[0].Title | Should -Be 'Il totale non somma'
        $c[0].Description | Should -Be "Il totale ignora le righe scontate.`nAtteso: le somma."
    }

    It 'le legge tutte, nell ordine degli id' {
        $c = @(Get-WrittenCorrections @((New-CorrectionComment 20 'prodotto' 'B'), (New-Comment 21 '[responsabile] altro'), (New-CorrectionComment 4 'tecnico' 'A')))
        @($c | ForEach-Object { $_.Title }) | Should -Be @('A', 'B')
        @($c | ForEach-Object { $_.Type }) | Should -Be @('tecnico', 'prodotto')
    }

    It 'nessuna correzione: elenco vuoto' {
        @(Get-WrittenCorrections @((New-Comment 1 '[responsabile] criteri scritti'), (New-Comment 2 'una persona'))).Count | Should -Be 0
        @(Get-WrittenCorrections @()).Count | Should -Be 0
    }

    It 'vale solo se la scrive il responsabile: lo smistatore, dev e le persone non correggono' {
        $body = ConvertTo-CorrectionCommentText -Type 'tecnico' -Title 'T' -Description 'D'
        @(Get-WrittenCorrections @((New-Comment 1 "[smistatore] $body"), (New-Comment 2 "[dev] $body"), (New-Comment 3 $body))).Count | Should -Be 0
    }

    It 'la riga deve aprire il commento: citata in mezzo a un testo non conta' {
        @(Get-WrittenCorrections @(New-Comment 1 "[responsabile] ho visto che`nCorrezione: tecnico`nTitolo: T`n`nD")).Count | Should -Be 0
    }

    It 'un tipo diverso da tecnico e prodotto, o senza titolo, non e una correzione' {
        @(Get-WrittenCorrections @(New-Comment 1 "[responsabile] Correzione: urgente`nTitolo: T`n`nD")).Count | Should -Be 0
        @(Get-WrittenCorrections @(New-Comment 2 "[responsabile] Correzione: tecnico`n`nD")).Count | Should -Be 0
    }

    It 'si legge anche nel testo html che Azure DevOps puo restituire' {
        $html = '<div><p>[responsabile] Correzione: tecnico</p><p>Titolo: Il totale &amp; lo sconto</p><p>Atteso: le somma.</p></div>'
        $c = @(Get-WrittenCorrections @(New-Comment 5 $html))
        $c.Count | Should -Be 1
        $c[0].Title | Should -Be 'Il totale & lo sconto'
        $c[0].Description | Should -Be 'Atteso: le somma.'
    }
}

# D52, gruppo 5: la firma dei commenti di agente e il commento con cui lo smistatore segna sulla card di chiusura che una Bug esiste.
Describe 'La firma dei commenti e la marca della Bug creata' {
    BeforeAll {
        function New-Comment($Id, [string]$Text) { [pscustomobject]@{ Id = $Id; Author = 'x'; Text = $Text; When = 'd' } }
    }

    It 'la firma ha un posto solo: Get-FirmaCommento, e la correzione la toglie dalla descrizione' {
        Get-CommentSignature 'responsabile' | Should -Be "$([char]0x2014) scritto da Claude (responsabile)"
        $body = ConvertTo-CorrectionCommentText -Type 'tecnico' -Title 'T' -Description 'D'
        $c = @(Get-WrittenCorrections @(New-Comment 1 "[responsabile] $body`n`n$(Get-CommentSignature 'responsabile')"))
        $c[0].Description | Should -Be 'D'
    }

    It 'il commento della Bug di una correzione si rilegge: la chiave e l id del commento' {
        $t = ConvertTo-CreatedBugCommentText -Type 'correzione' -Key '55' -Bug 300
        $t | Should -Be 'Correzione #55 -> Bug 300'
        @(Get-BugCreate @(New-Comment 9 "[smistatore] $t") 'correzione') | Should -Be @('55')
    }

    It 'la marca di allinea-develop porta il commit di testa' {
        $t = ConvertTo-CreatedBugCommentText -Type 'allinea' -Key 'c-testa' -Bug 400
        @(Get-BugCreate @(New-Comment 9 "[smistatore] $t") 'allinea') | Should -Be @('c-testa')
        @(Get-BugCreate @(New-Comment 9 "[smistatore] $t") 'correzione').Count | Should -Be 0
    }

    It 'vale solo se la scrive lo smistatore e si apre il commento, anche in html' {
        $t = ConvertTo-CreatedBugCommentText -Type 'correzione' -Key '55' -Bug 300
        @(Get-BugCreate @((New-Comment 1 "[responsabile] $t"), (New-Comment 2 $t), (New-Comment 3 "ho visto`n[smistatore] $t")) 'correzione').Count | Should -Be 0
        @(Get-BugCreate @(New-Comment 4 "<div>[smistatore] Correzione #7 -&gt; Bug 9</div>") 'correzione') | Should -Be @('7')
    }
}

Describe 'Get-RootDashboardProcesses' {
    BeforeAll {
        $script:Pwsh = {
            @(
                [pscustomobject]@{ ProcessId = 10; ParentProcessId = 1; CommandLine = '"C:\Program Files\PowerShell\pwsh.exe" -NoProfile -File C:/develop/GIT/DevOps.Agents/src/Vista.ps1 -Html -Segui -Apri' }
                [pscustomobject]@{ ProcessId = 11; ParentProcessId = 10; CommandLine = 'pwsh.exe -NoProfile -File C:\develop\GIT\DevOps.Agents\src\Vista.ps1 -Segui -Html' }
                [pscustomobject]@{ ProcessId = 20; ParentProcessId = 1; CommandLine = 'pwsh.exe -NoProfile -File C:\develop\GIT\_wt\DevOps.Agentsltro\src\Vista.ps1 -Html -Segui' }
                [pscustomobject]@{ ProcessId = 21; ParentProcessId = 1; CommandLine = 'pwsh.exe -File D:/C:/develop/GIT/DevOps.Agents/src/Vista.ps1 -Segui' }
                [pscustomobject]@{ ProcessId = 30; ParentProcessId = 1; CommandLine = 'pwsh.exe -File C:/develop/GIT/DevOps.Agents/src/Vista.ps1 -Html' }
                [pscustomobject]@{ ProcessId = 40; ParentProcessId = 1; CommandLine = 'pwsh.exe -File C:/develop/GIT/DevOps.Agents/src/Supervisore.ps1' }
            )
        }
    }
    It 'riconosce entrambe le forme di percorso (/ e \) ed esclude altre radici, la vista senza -Segui e gli altri script' {
        Mock Get-PwshProcesses $script:Pwsh -ModuleName Comune
        @(Get-RootDashboardProcesses 'C:\develop\GIT\DevOps.Agents' | ForEach-Object ProcessId) | Should -Be @(10, 11)
        @(Get-RootDashboardProcesses 'C:/develop/GIT/DevOps.Agents/' | ForEach-Object ProcessId) | Should -Be @(10, 11)
        @(Get-RootDashboardProcesses 'C:\develop\GIT\_wt\DevOps.Agentsltro' | ForEach-Object ProcessId) | Should -Be @(20)
    }
    It 'con -DiversiDa non conta ne il processo dato ne i suoi figli diretti' {
        Mock Get-PwshProcesses $script:Pwsh -ModuleName Comune
        @(Get-RootDashboardProcesses 'C:\develop\GIT\DevOps.Agents' -DifferentFrom 10) | Should -HaveCount 0
        @(Get-RootDashboardProcesses 'C:\develop\GIT\DevOps.Agents' -DifferentFrom 99 | ForEach-Object ProcessId) | Should -Be @(10, 11)
        @(Get-RootDashboardProcesses 'C:\develop\GIT\DevOps.Agents' -DifferentFrom 11 | ForEach-Object ProcessId) | Should -Be @(10)
    }
}

Describe 'Get-ProcessiSmistatoreRadice (D53): un giro dello smistatore di questa radice in corso' {
    BeforeAll {
        $script:Pwsh = {
            @(
                [pscustomobject]@{ ProcessId = 10; ParentProcessId = 1; CommandLine = 'conhost.exe --headless "C:\Program Files\PowerShell\pwsh.exe" -NoProfile -NonInteractive -File "C:/develop/GIT/DevOps.Agents/src/Smistatore.ps1"' }
                [pscustomobject]@{ ProcessId = 11; ParentProcessId = 1; CommandLine = 'pwsh.exe -NoProfile -File C:\develop\GIT\DevOps.Agents\src\Smistatore.ps1 -WhatIf' }
                [pscustomobject]@{ ProcessId = 20; ParentProcessId = 1; CommandLine = 'pwsh.exe -File C:\develop\GIT\_wt\DevOps.Agentsltro\src\Smistatore.ps1' }
                [pscustomobject]@{ ProcessId = 30; ParentProcessId = 1; CommandLine = 'pwsh.exe -File C:/develop/GIT/DevOps.Agents/src/Supervisore.ps1' }
                [pscustomobject]@{ ProcessId = 31; ParentProcessId = 1; CommandLine = 'pwsh.exe -File C:/develop/GIT/DevOps.Agents/src/Vista.ps1 -Segui' }
            )
        }
    }
    It 'riconosce lo smistatore di questa radice (in entrambe le forme di percorso) e non il supervisore, la vista o un altra radice' {
        Mock Get-PwshProcesses $script:Pwsh -ModuleName Comune
        @(Get-RootDispatcherProcesses 'C:\develop\GIT\DevOps.Agents' | ForEach-Object ProcessId) | Should -Be @(10, 11)
        @(Get-RootDispatcherProcesses 'C:/develop/GIT/DevOps.Agents/' | ForEach-Object ProcessId) | Should -Be @(10, 11)
        @(Get-RootDispatcherProcesses 'C:\develop\GIT\_wt\DevOps.Agentsltro' | ForEach-Object ProcessId) | Should -Be @(20)
    }
    It 'Get-ProcessiVistaRadice continua a trovare solo la vista con -Segui dopo la generalizzazione' {
        Mock Get-PwshProcesses $script:Pwsh -ModuleName Comune
        @(Get-RootDashboardProcesses 'C:\develop\GIT\DevOps.Agents' | ForEach-Object ProcessId) | Should -Be @(31)
    }
}

Describe 'La descrizione della PR salvata sulla card' {
    BeforeAll {
        function New-DescrComment($Id, [string]$Role, [string]$Text) {
            [pscustomobject]@{ Id = $Id; Author = 'x'; When = 'd'
                Text = "[$Role] $(ConvertTo-PrDescriptionCommentText $Text)`n`n$([char]0x2014) scritto da Claude ($Role)" }
        }
    }

    It 'si rilegge come si scrive, senza marca ne firma' {
        Get-SavedPrDescription @(New-DescrComment 3 'dev' "## Misure`nrighe  e perché") | Should -Be "## Misure`nrighe  e perché"
    }

    It 'vale l ultimo, nell ordine degli id, e solo di dev e responsabile' {
        $c = @((New-DescrComment 9 'dev' 'secondo'), (New-DescrComment 4 'responsabile' 'primo'), (New-DescrComment 12 'reviewer' 'intruso'),
            [pscustomobject]@{ Id = 13; Text = 'Descrizione della PR: di una persona' })
        Get-SavedPrDescription $c | Should -Be 'secondo'
    }

    It 'senza commenti marcati: niente' {
        Get-SavedPrDescription @([pscustomobject]@{ Id = 1; Text = '[dev] altro' }) | Should -BeNullOrEmpty
    }
}
