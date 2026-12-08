BeforeAll {
    # D53: Get-Config e Get-ConfigSupervisore leggono impostazioni.json dalla cartella dati: i test non devono vedere quella vera di chi li lancia.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    # I moduli si caricano prima, nello stesso modo dello script, cosi i Mock trovano i comandi da sostituire.
    foreach ($m in 'Comune', 'Config', 'Ado', 'Stato', 'Decisioni', 'Sessioni', 'Telegram', 'Worktree', 'Supervisione', 'Impostazioni', 'Aggiornamento') {
        Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Global
    }
    $script:Script = Join-Path $PSScriptRoot '../src/Supervisore.ps1'
    . (Join-Path $PSScriptRoot 'finti/Radice.ps1')

    # Un giro del supervisore sulla cartella dati di prova, con tutto l'I/O sostituito (vedi il BeforeEach). Restituisce l'uscita.
    function Invoke-SupervisorScript { param([hashtable]$Parameters = @{}) & $script:Script -DataFolder $script:Data -Root $script:Rad -ClaudeDir $script:Claude -PatInfoPath (Join-Path $script:Claude 'nessun-pat-info.json') @Parameters *>&1 | Out-String }
    function Get-SavedSupervisor { Get-SupervisorState -Path (Join-Path $script:Data 'supervisore.json') }
    function New-Run($Id, $Branch = 'develop') {
        [pscustomobject]@{ Id = $Id; Project = 'Acme.AI'; Pipeline = 'build-ci'; Branch = $Branch; State = 'concluso'; Phase = $null; Outcome = 'failed'; Type = 'ci'
            DefinitionId = 20; Start = $null; End = [datetime]::UtcNow.AddHours(-1); Url = "https://ado/run/$Id"; SourceVersion = 'abc123'; TemplateParameters = $null }
    }
    function Add-CardLogLines([int]$Card, [int]$Times) {
        $d = Join-Path $script:Data 'log'; New-Item -ItemType Directory $d -Force | Out-Null
        $lines = 1..$Times | ForEach-Object { '{0} ERRORE {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Format-LogLine 'LetturaNonRiuscita' @($Card, "The property 'result' cannot be found")) }
        [IO.File]::AppendAllText((Get-FileLog $script:Data (Get-Date)), (($lines -join "`n") + "`n"))
    }
}

Describe 'Supervisore.ps1: il giro, con tutto l I/O finto' {
    BeforeEach {
        $script:Data = Join-Path $TestDrive ('dati-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:Data | Out-Null
        $script:Claude = Join-Path $TestDrive ('claude-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:Claude | Out-Null
        Set-Content (Join-Path $script:Claude 'pat-smistatore.txt') 'finto'   # solo l esistenza conta: le chiamate ad ADO sono finte
        # una radice di prova con la pipeline di build-ci fra quelle rilanciabili (di default l elenco e vuoto)
        $script:Rad = New-TestRoot -Folder $TestDrive
        $c = Get-Content (Join-Path $script:Rad 'config/supervisore.json') -Raw | ConvertFrom-Json
        $c.retryablePipelines = @([pscustomobject]@{ project = 'Acme.AI'; definitionId = 20 })
        $c | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $script:Rad 'config/supervisore.json')
        $global:World = @{ Failed = @(); Dispatcher = 'Ready'; Dashboard = 'Ready'; DashboardResponds = $true; Session = $null; Card = @(); Orchestrators = @() }
        Mock Get-ScheduledTask { [pscustomobject]@{ State = $(if ($TaskName -eq 'Smistatore') { $global:World.Dispatcher } else { $global:World.Dashboard }) } }
        Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-1); LastTaskResult = 0 } }
        Mock Start-ScheduledTask { }
        Mock Stop-ScheduledTask { }
        Mock Get-RootDashboardProcesses { @([pscustomobject]@{ ProcessId = 111; ParentProcessId = 1; CommandLine = 'x' }, [pscustomobject]@{ ProcessId = 222; ParentProcessId = 111; CommandLine = 'x' }) }
        Mock Stop-Process { }
        Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = (Get-Date).AddHours(-6) } }
        Mock Invoke-WebRequest { if (-not $global:World.DashboardResponds) { throw 'timeout' }; [pscustomobject]@{ StatusCode = 200 } }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { @($global:World.Card) }; Mock Get-OpenAdoFeatures { @() }
        Mock Get-AdoBuildPipeline {
            [pscustomobject]@{ Active = @(); Orchestrators = @($global:World.Orchestrators); PoolAgents = @(); ReadAgents = $true; AgentsErrors = @(); Failed = @($global:World.Failed); Errors = @() } }
        Mock Get-AdoFailureReason { 'The agent lost communication with the server' }
        Mock Get-AdoLastRun { param($Project, $DefinitionId, $Branch) [pscustomobject]@{ Id = $global:World.Failed[0].Id; State = 'completed'; Outcome = 'failed' } }
        Mock Start-AdoRunRetry { 777 }
        Mock Read-FilePat { 'mai letto' }
        Mock Test-TelegramConfigured { $true }
        Mock Send-TelegramMessage { $true }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-diag'; Pid = 5151; Startup = '2026-11-23T09:00:00.0000000Z'; IsResumed = $false } }
        Mock Get-SessionOutcome { [pscustomobject]@{ Finished = $false; Error = $false; Outcome = $null; Text = $null; LastEvent = [datetime]::UtcNow; Quota = $null; Limit = $null } }
        Mock Test-AliveSession { $true }
        Mock Stop-Session { }
        Mock Get-WorktreeFingerprint { @{ branch = 'develop'; head = 'h1'; state = ''; diff = '' } }
    }

    It '-WhatIf non scrive niente: ne la cartella dati, ne Telegram, ne le attivita, ne ADO, ne le sessioni' {
        $global:World.Failed = @(New-Run 501)
        $global:World.Dispatcher = 'Disabled'
        $global:World.DashboardResponds = $false
        Set-Content (Join-Path $script:Claude 'pat-info.json') '{}'
        Add-CardLogLines 9 5
        $prima = @(Get-ChildItem $script:Data -Recurse -File | ForEach-Object { $_.Name })
        $out = Invoke-SupervisorScript @{ WhatIf = $true }
        # lo stesso scenario fuori da -WhatIf agirebbe: lo si vede dall'uscita
        $out | Should -Match '\[WhatIf\] problema'
        $out | Should -Match '\[WhatIf\] gesto: rilancio il run 501'
        $out | Should -Match '\[WhatIf\] diagnosi: lancerei'
        @(Get-ChildItem $script:Data -Recurse -File | ForEach-Object { $_.Name }) | Should -Be $prima
        Test-Path (Join-Path $script:Data 'supervisore.json') | Should -BeFalse
        Should -Invoke Start-AdoRunRetry -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Start-ScheduledTask -Times 0 -Exactly
        Should -Invoke Send-TelegramMessage -Times 0 -Exactly
    }

    It 'fuori da -WhatIf lo stesso scenario agisce, e lo ricorda in supervisore.json' {
        $global:World.Failed = @(New-Run 501)
        $out = Invoke-SupervisorScript
        $out | Should -Not -Match 'interrotto'
        Should -Invoke Start-AdoRunRetry -Times 1 -Exactly -ParameterFilter { $DefinitionId -eq 20 -and $Branch -eq 'develop' -and $SourceVersion -eq 'abc123' }
        (Get-SavedSupervisor).remedies.retried['501'].fresh | Should -Be 777
        (Get-SavedSupervisor).runs.Count | Should -Be 1
    }

    It 'un rilancio si registra una volta sola: se il giro dopo va in errore il run non si rilancia di nuovo' {
        $global:World.Failed = @(New-Run 501)
        Mock Test-TelegramConfigured { throw 'guasto dopo il gesto' }
        (Invoke-SupervisorScript) | Should -Match 'interrotto'
        Should -Invoke Start-AdoRunRetry -Times 1 -Exactly
        (Get-SavedSupervisor).remedies.retried['501'].fresh | Should -Be 777
        # il giro dopo: lo stesso run risulta ancora fallito, ma non si rilancia
        Mock Test-TelegramConfigured { $true }
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-AdoRunRetry -Times 1 -Exactly
    }

    It 'se supervisore.json non si salva il giro si ferma prima del rilancio: nessun gesto non ricordato' {
        $global:World.Failed = @(New-Run 501)
        Mock Save-SupervisorState { throw 'disco pieno' }
        (Invoke-SupervisorScript) | Should -Match 'supervisore.json non si salva'
        Should -Invoke Start-AdoRunRetry -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'se il rilancio fallisce si ricorda lo stesso (una volta per run) e diventa una voce rilancio-fallito' {
        $global:World.Failed = @(New-Run 501)
        Mock Start-AdoRunRetry { throw 'HTTP 500' }
        Invoke-SupervisorScript | Out-Null
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-AdoRunRetry -Times 1 -Exactly
        $s = Get-SavedSupervisor
        $s.remedies.retried['501'].fresh | Should -BeNullOrEmpty
        $s.problems.Keys | Should -Contain 'rilancio-fallito-501'
    }

    It 'una diagnosi lanciata conta nel tetto del giorno anche se il giro poi va in errore, e una per volta' {
        Add-CardLogLines 9 5
        Mock Test-TelegramConfigured { throw 'guasto dopo la diagnosi' }
        (Invoke-SupervisorScript) | Should -Match 'interrotto'
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'supervisore' -and $Card -eq 0 -and $Folder -like '*diagnosi*' }
        $s = Get-SavedSupervisor
        $s.dayDiagnosis.n | Should -Be 1
        @($s.diagnosisSessions).Count | Should -Be 1
        $s.diagnosisSessions[0].key | Should -Be 'errore-card-9'
        # il giro dopo: la sessione e ancora in corso, nessun altro lancio
        Mock Test-TelegramConfigured { $true }
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly
        (Get-SavedSupervisor).dayDiagnosis.n | Should -Be 1
    }

    It 'la diagnosi finita con ESITO=diagnosi va nel problema e la sessione esce dall elenco; la quota la scrive la stessa funzione dello smistatore' {
        Add-CardLogLines 9 5
        Invoke-SupervisorScript | Out-Null
        Mock Get-SessionOutcome {
            [pscustomobject]@{ Finished = $true; Error = $false; Outcome = 'diagnosi'; Text = "Causa: la proprieta result manca.`nESITO=diagnosi"; LastEvent = [datetime]::UtcNow
                Quota = @{ five_hour = @{ Utilization = 0.4; ResetsAt = [datetime]::UtcNow.AddHours(2) } }; Limit = $null; Turns = 3; TokenIn = 1; TokenOut = 2; CacheReads = 3; CacheWrites = 4 } }
        Mock Test-AliveSession { $false }
        Invoke-SupervisorScript | Out-Null
        $s = Get-SavedSupervisor
        @($s.diagnosisSessions).Count | Should -Be 0
        $s.problems['errore-card-9'].diagnosi | Should -Match 'proprieta result manca'
        $s.problems['errore-card-9'].diagnosi | Should -Not -Match 'ESITO'
        (Get-Quota -Path (Join-Path $script:Data 'quota.json')).fiveHour.utilization | Should -Be 0.4
        # registrata come le altre sessioni: card 0, ruolo supervisore
        $r = Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json
        $r.card | Should -Be 0; $r.role | Should -Be 'supervisore'; $r.outcome | Should -Be 'diagnosi'
    }

    It 'una diagnosi che finisce sul limite di token scrive la pausa in quota.json' {
        Add-CardLogLines 9 5
        Invoke-SupervisorScript | Out-Null
        $reset = [datetime]::UtcNow.AddHours(3)
        Mock Get-SessionOutcome {
            [pscustomobject]@{ Finished = $true; Error = $true; Outcome = $null; Text = "You've hit your limit"; LastEvent = [datetime]::UtcNow
                Quota = @{ five_hour = @{ Utilization = 1.0; ResetsAt = $reset } }; Limit = @{ Window = 'five_hour'; Reset = $reset }; Turns = 1; TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0 } }
        Mock Test-AliveSession { $false }
        Invoke-SupervisorScript | Out-Null
        (Get-SavedSupervisor).problems['errore-card-9'].diagnosi | Should -Be 'diagnosi non riuscita'
        (ConvertTo-DataUtc (Get-Quota -Path (Join-Path $script:Data 'quota.json')).pauseUntil) | Should -BeGreaterThan ([datetime]::UtcNow.AddHours(2))
    }

    It 'la riserva ferma la diagnosi; con il bypass della vista (soglia-quota.json) la diagnosi parte, perche il cancello e lo stesso dello smistatore' {
        Add-CardLogLines 9 5
        $reset = [datetime]::UtcNow.AddDays(2).ToString('o')
        Save-Quota -Quota @{ sevenDay = @{ utilization = 0.95; resetsAt = $reset } } -Path (Join-Path $script:Data 'quota.json')
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Save-QuotaThreshold -Override @{ threshold = $null; ignoreReserve = $true; fino = $reset; set = [datetime]::UtcNow.ToString('o') } -Path (Join-Path $script:Data 'soglia-quota.json')
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'supervisore' }
    }
    It 'una diagnosi che ha scritto qualcosa (la copia principale e cambiata) e scartata e diventa un urgente' {
        Add-CardLogLines 9 5
        Invoke-SupervisorScript | Out-Null
        Mock Get-WorktreeFingerprint { @{ branch = 'develop'; head = 'h2'; state = ' M src/Smistatore.ps1'; diff = '' } }
        Mock Get-SessionOutcome { [pscustomobject]@{ Finished = $true; Error = $false; Outcome = 'diagnosi'; Text = "Causa x.`nESITO=diagnosi"; LastEvent = [datetime]::UtcNow; Quota = $null; Limit = $null; Turns = 1; TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0 } }
        Mock Test-AliveSession { $false }
        Invoke-SupervisorScript | Out-Null
        $s = Get-SavedSupervisor
        $s.problems['errore-card-9'].diagnosi | Should -Be 'diagnosi scartata'
        @($s.problems.Keys | Where-Object { $_ -like 'diagnosi-ha-scritto-*' }).Count | Should -Be 1
        Should -Invoke Send-TelegramMessage -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'La diagnosi ha scritto: .*copia principale' }
    }

    It 'senza pat-smistatore.txt (anche con un pat.txt) nessuna chiamata ad ADO: un urgente con il comando -Pat, e pat.txt non si legge' {
        Remove-Item (Join-Path $script:Claude 'pat-smistatore.txt')
        Set-Content (Join-Path $script:Claude 'pat.txt') 'di una persona'
        Invoke-SupervisorScript | Out-Null
        foreach ($f in 'Get-AdoCurrentUser', 'Get-ActiveAdoCards', 'Get-AdoBuildPipeline', 'Get-AdoFailureReason', 'Get-AdoLastRun', 'Start-AdoRunRetry', 'Read-FilePat') {
            Should -Invoke $f -Times 0 -Exactly
        }
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'PAT' -and $Text -match 'Install-Attrezzi\.ps1 -Pat' }
        (Get-SavedSupervisor).problems.Keys | Should -Contain 'pat-mancante'
    }

    It 'uno smistatore fermo e un urgente solo se il supervisore girava: una volta sola, anche se i giri dopo lo ritrovano' {
        Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime = (Get-Date).AddHours(-3); LastTaskResult = 0 } }
        # il PC si e appena risvegliato: il supervisore non girava da ore, non e un problema
        $s = Get-SupervisorState -Path (Join-Path $script:Data 'supervisore.json')
        $s.runs = @([datetime]::UtcNow.AddHours(-3).ToString('o')); $s.lastExecution = [datetime]::UtcNow.AddHours(-3).ToString('o')
        Save-SupervisorState -State $s -Path (Join-Path $script:Data 'supervisore.json')
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Send-TelegramMessage -Times 0 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'non gira' }
        # il supervisore ha girato ai due giri prima di questo: adesso si
        $s = Get-SavedSupervisor
        $s.runs = @([datetime]::UtcNow.AddMinutes(-7).ToString('o'), [datetime]::UtcNow.AddMinutes(-2).ToString('o')); $s.lastExecution = $s.runs[-1]
        Save-SupervisorState -State $s -Path (Join-Path $script:Data 'supervisore.json')
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'non gira' }
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'non gira' }
    }

    It 'il giro del supervisore che muore manda un urgente una volta sola finche non torna a funzionare' {
        Mock Save-SupervisorState { throw 'disco pieno' }
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'si è fermato' }
        Test-Path (Join-Path $script:Data 'supervisore-morto') | Should -BeTrue
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'si è fermato' }
        # torna a funzionare: il segno sparisce, e un nuovo guasto si dice di nuovo
        Mock Save-SupervisorState { Save-State -State $State -Path $Path }
        Invoke-SupervisorScript | Out-Null
        Test-Path (Join-Path $script:Data 'supervisore-morto') | Should -BeFalse
    }

    It 'se anche Telegram fallisce il guasto resta nel log e il segno non si scrive (si riprova al giro dopo)' {
        Mock Save-SupervisorState { throw 'disco pieno' }
        Mock Send-TelegramMessage { throw 'Invio a Telegram fallito' }
        (Invoke-SupervisorScript) | Should -Match 'interrotto'
        Test-Path (Join-Path $script:Data 'supervisore-morto') | Should -BeFalse
    }

    It 'la vista: una mancata risposta non basta; alla seconda si riavvia l attivita, ricordato in supervisore.json' {
        $global:World.DashboardResponds = $false
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-ScheduledTask -Times 0 -Exactly
        (Get-SavedSupervisor).dashboardMissed | Should -Be 1
        Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Vista' }
        Invoke-SupervisorScript | Out-Null   # entro l ora: niente altro riavvio
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly
        $global:World.DashboardResponds = $true
        Invoke-SupervisorScript | Out-Null
        (Get-SavedSupervisor).dashboardMissed | Should -Be 0
    }

    It 'la vista in esecuzione ma che non risponde: si ferma e si riavvia; disabilitata: non si tocca' {
        $global:World.DashboardResponds = $false; $global:World.Dashboard = 'Running'
        Invoke-SupervisorScript | Out-Null; Invoke-SupervisorScript | Out-Null
        Should -Invoke Stop-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Vista' }
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly
        $global:World.Dashboard = 'Disabled'
        Remove-Item (Join-Path $script:Data 'supervisore.json')
        Invoke-SupervisorScript | Out-Null; Invoke-SupervisorScript | Out-Null
        Should -Invoke Start-ScheduledTask -Times 1 -Exactly
    }

    It 'riavviare la vista chiude prima le pwsh della vista vecchia, poi avvia l attivita; con -WhatIf non chiude niente' {
        $global:Order = [System.Collections.Generic.List[string]]::new()
        Mock Stop-Process { $global:Order.Add("stop-$Id") }
        Mock Start-ScheduledTask { $global:Order.Add('start') }
        $global:World.DashboardResponds = $false; $global:World.Dashboard = 'Running'
        Invoke-SupervisorScript | Out-Null; Invoke-SupervisorScript | Out-Null
        ($global:Order -join ',') | Should -Be 'stop-111,stop-222,start'
        Remove-Item (Join-Path $script:Data 'supervisore.json')
        Invoke-SupervisorScript @{ WhatIf = [switch]$true } | Out-Null; Invoke-SupervisorScript @{ WhatIf = [switch]$true } | Out-Null
        Should -Invoke Stop-Process -Times 2 -Exactly
    }

    It 'il timeout con cui il supervisore interroga la vista e 60 secondi (la vista non risponde mentre ridisegna)' {
        (Get-SupervisorConfig).dashboardTimeoutSeconds | Should -Be 60
    }

    It 'un on-hold nato da un bloccato del responsabile: dalla card letta al riepilogo, con il suo resoconto e non "togli il tag"' {
        $global:World.Card = @([pscustomobject]@{ Id = 56; Type = 'User Story'; Title = 'Titolo della card 56'; State = 'Automated test'; Tag = @('agents', 'on-hold')
                Area = 'DevOps.Agents\AI\Stime'; AssignedTo = [pscustomobject]@{ Id = 'u-ric' } })
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        $now = [datetime]::UtcNow
        $state = @{ '56' = @{ onHoldFor = 'sessione'; lastRole = 'collaudatore'; folder = $null; lastSession = @{
                    collaudatore = @{ role = 'collaudatore'; start = $now.AddHours(-2).ToString('o'); end = $now.AddHours(-2).AddMinutes(5).ToString('o'); outcome = 'bloccato'; error = $false; text = 'non trovo la versione' }
                    responsabile = @{ role = 'responsabile'; reason = 'attesa'; start = $now.AddHours(-1).ToString('o'); end = $now.AddHours(-1).AddMinutes(2).ToString('o'); outcome = 'bloccato'; error = $false
                        text = "In Test c'e ancora la build della card 55.`n1. Accodare ``release-orchestrator`` con forceRedeploy.`n2. Togliere l'on-hold solo dopo.`nESITO=bloccato" } } } }
        Save-State -State $state -Path (Join-Path $script:Data 'stato.json')
        Invoke-SupervisorScript | Out-Null
        $areaEntry = (Get-SavedSupervisor).problems['card-56-bloccato']
        $areaEntry | Should -Not -BeNullOrEmpty
        (Get-SavedSupervisor).problems.ContainsKey('card-56-sblocca') | Should -BeFalse
        Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter {
            $Topic -eq 'riepilogo' -and $Text -match 'responsabile ha chiuso bloccato' -and $Text -match 'Accodare release-orchestrator con forceRedeploy' -and $Text -match 'solo dopo' -and $Text -notmatch 'ESITO' }
    }

    # ---- i topic (D51): a ogni tipo di avviso il suo ----
    Context 'instradamento nei topic' {
        BeforeEach {
            $global:World.Card = @(
                [pscustomobject]@{ Id = 6; Type = 'User Story'; Title = 'Titolo della card 6 <script>x</script> & Co'; State = 'Ready to release'; Tag = @('agents'); Area = 'DevOps.Agents\AI\Stime'; AssignedTo = [pscustomobject]@{ Id = 'u-ric' } }
                [pscustomobject]@{ Id = 9; Type = 'User Story'; Title = 'Titolo della card 9'; State = 'Ready to release'; Tag = @('agents'); Area = 'DevOps.Agents\AI\Stime'; AssignedTo = [pscustomobject]@{ Id = 'u-ric' } })
            $global:World.Orchestrators = @([pscustomobject]@{ Project = 'Acme.AI'; Pipeline = 'release-orchestrator'; DefinitionId = 33; Type = 'rilascio'; State = 'concluso'; Outcome = 'succeeded'; Phase = $null; Start = $null; End = [datetime]::UtcNow.AddHours(-30); Branch = 'main'; Url = 'https://ado/run/1' })
            # le card pronte da rilasciare: la card 6 da 6 giorni (la storia lo dice), la 9 da 2
            Mock Get-AdoComments { @() }
            Mock Get-AdoStateHistory { @([pscustomobject]@{ Revision = 1; From = 'In review'; To = 'Ready to release'; Who = 'u'; WhoName = 'u'; When = [datetime]::UtcNow.AddDays().ToString('o') }) }
            # le card pronte da rilasciare: la 6 da 6 giorni (lo dice la storia), la 9 da 2
            Mock Get-AdoComments { @() }
            Mock Get-AdoStateHistory { @([pscustomobject]@{ Revision = 1; From = 'In review'; To = 'Ready to release'; Who = 'u'; WhoName = 'u'; When = [datetime]::UtcNow.AddDays($(if ($Id -eq 6) { -6 } else { -2 })).ToString('o') }) }
            $state = @{ '6' = @{ prId = 61; folder = $null }; '9' = @{ prId = 91; folder = $null } }
            Save-State -State $state -Path (Join-Path $script:Data 'stato.json')
        }
        It 'urgenti negli Urgenti, riepilogo nel Riepilogo, rilasci in un messaggio a parte nel topic Rilasci, diagnosi nel topic Diagnosi' {
            # un giro dello smistatore finito con errore: un urgente
            Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime = (Get-Date).AddMinutes(-1); LastTaskResult = 1 } }
            Add-CardLogLines 9 5
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match '^Supervisore · ' -and $Text -match '🔴' }
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'riepilogo' -and $Text -match '<b>\d+ cos[ae] per te</b>' -and $Text -notmatch 'Rilasci in attesa|Da rilasciare' }
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'rilasci' -and $Text -match 'Da rilasciare in produzione: 2 card' -and $Text -match 'AI · Stime' -and $Text -match 'Acme\.AI/_build\?definitionId=33' -and $Text -notmatch '<script' -and $Text -match 'Co\b' }
            # la diagnosi parte appena e pronta: un messaggio nel topic Diagnosi, e il riepilogo la rimanda li
            Mock Get-SessionOutcome {
                [pscustomobject]@{ Finished = $true; Error = $false; Outcome = 'diagnosi'; Text = "Causa: la proprieta result manca.`nESITO=diagnosi"; LastEvent = [datetime]::UtcNow
                    Quota = $null; Limit = $null; Turns = 3; TokenIn = 1; TokenOut = 2; CacheReads = 3; CacheWrites = 4 } }
            Mock Test-AliveSession { $false }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'diagnosi' -and $Text -match '🔎' -and $Text -match 'proprieta result manca' -and $Text -notmatch 'ESITO' }
        }
        It 'i rilasci seguono il ritmo di prima: una volta, poi non ricompaiono nello stesso giorno senza una card nuova' {
            Invoke-SupervisorScript | Out-Null
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'rilasci' }
            Should -Invoke Send-TelegramMessage -Times 0 -Exactly -ParameterFilter { $Topic -eq 'riepilogo' }
            (Get-SavedSupervisor).problems['rilasci'].notified | Should -Contain '6'
        }
        It 'senza pipeline orchestrator nel progetto la riga lo dice' {
            $global:World.Orchestrators = @()
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'rilasci' -and $Text -match 'rilascio: nessuna pipeline orchestrator nel progetto Acme\.AI' }
        }
        It 'D52: le card di una funzionalita sono una voce nei rilasci, con il link alla Feature (UrlFeature della riga) e le card vere nel totale' {
            $global:World.Card = @($global:World.Card | ForEach-Object { $_ | Add-Member ParentId 7 -PassThru -Force })
            $global:World.F7 = [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'Esportare in PDF'; State = 'Active'; Tag = @(); Area = 'DevOps.Agents\AI\Stime'; ChildrenIds = @(6, 9, 10) }
            $global:World.F7Children = @(
                [pscustomobject]@{ Id = 6; State = 'Ready to release'; Tag = @('agents'); Type = 'User Story'; Title = 'Titolo della card 6' }
                [pscustomobject]@{ Id = 9; State = 'Ready to release'; Tag = @('agents'); Type = 'User Story'; Title = 'Titolo della card 9' }
                [pscustomobject]@{ Id = 10; State = 'Ready to release'; Tag = @('collaudo-funzionalita', 'agents'); Type = 'User Story'; Title = 'Collaudo' })
            Mock Get-AdoFeature { $global:World.F7 }
            Mock Get-AdoFeatureChildren { @($global:World.F7Children) }
            Mock Get-AdoCardBranch { 'feature/f7-esportare-in-pdf' }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'rilasci' -and $Text -match 'Da rilasciare in produzione: 2 card' -and $Text -match 'edit/7"' -and $Text -match 'Esportare in PDF \(2 card\)' -and $Text -notmatch 'edit/6"' }
        }
        It '-WhatIf stampa i messaggi con il topic di destinazione e non manda niente' {
            $out = Invoke-SupervisorScript @{ WhatIf = $true }
            $out | Should -Match '\[WhatIf\] Telegram \[topic rilasci\]'
            $out | Should -Match 'Da rilasciare in produzione: 2 card'
            Should -Invoke Send-TelegramMessage -Times 0 -Exactly
        }
        It 'se i topic non si creano una voce nel riepilogo dice di dare il permesso al bot, una volta sola' {
            Set-Content (Join-Path $script:Data 'telegram-topic.json') ('{"topic":{},"failed":{"when":"' + [datetime]::UtcNow.ToString('o') + '","error":"Bad Request: not enough rights"},"notifiedPermission":false}')
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'riepilogo' -and $Text -match 'Gestisci topic' }
            (Get-TelegramTopicProblem -DataFolder $script:Data).Notified | Should -BeTrue
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Text -match 'Gestisci topic' }
        }
    }

    Context 'l aggiornamento della suite (D53, punto 4)' {
        BeforeEach { New-Item -ItemType Directory (Join-Path $script:Rad '.git') -Force | Out-Null }
        It 'a ogni giro chiama l aggiornamento con la radice, la cartella dati e la config del supervisore, senza -DryRun' {
            Mock Invoke-SuiteUpdate { }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Invoke-SuiteUpdate -Times 1 -Exactly -ParameterFilter { $Root -eq $script:Rad -and $DataFolder -eq $script:Data -and $SupervisorConfig.updatesCheckMinutes -eq 30 -and $SupervisorConfig.updateHoldHours -eq 6 -and -not $DryRun }
        }
        It 'con -WhatIf lo chiama con -DryRun: e il modulo a non scrivere' {
            Mock Invoke-SuiteUpdate { }
            Invoke-SupervisorScript @{ WhatIf = $true } | Out-Null
            Should -Invoke Invoke-SuiteUpdate -Times 1 -Exactly -ParameterFilter { $DryRun }
        }
        It 'una copia senza git non si aggiorna: non lo chiama' {
            Remove-Item (Join-Path $script:Rad '.git') -Recurse -Force
            Mock Invoke-SuiteUpdate { }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Invoke-SuiteUpdate -Times 0 -Exactly
        }
        It 'viene dopo i controlli del giro: l ultima esecuzione e gia salvata quando parte' {
            $global:RunsAtDeparture = -1
            Mock Invoke-SuiteUpdate { $global:RunsAtDeparture = @((Get-SupervisorState -Path (Join-Path $global:TestData 'supervisore.json')).runs).Count }
            $global:TestData = $script:Data
            Invoke-SupervisorScript | Out-Null
            $global:RunsAtDeparture | Should -Be 1
        }
        It 'un errore dell aggiornamento non ferma il giro: va nel log e il supervisore non risulta fermo' {
            Mock Invoke-SuiteUpdate { throw 'git rotto' }
            $out = Invoke-SupervisorScript
            $out | Should -Match 'aggiornamento della suite non riuscito: git rotto'
            $out | Should -Not -Match 'giro del supervisore interrotto'
            Test-Path (Join-Path $script:Data 'supervisore-morto') | Should -BeFalse
            (Get-SavedSupervisor).runs.Count | Should -Be 1
        }
        It 'con la funzione vera su una cartella .git che non e un repo: l errore e nel log, il giro finisce' {
            $out = Invoke-SupervisorScript
            $out | Should -Match 'aggiornamento della suite non riuscito'
            $out | Should -Not -Match 'giro del supervisore interrotto'
        }
        It 'i tre messaggi (aggiornato, fallito, attesa) vanno nel topic aggiornamenti, con le PR e i link' {
            Mock Invoke-SuiteUpdate {
                & $Send 'aggiornato' @{ From = 'main aaa1111 (20/11/2026)'; To = 'main bbb2222 (25/11/2026)'; Pr = @([pscustomobject]@{ Numero = 1202; Title = 'Una PR'; Url = 'https://ado/pullrequest/1202' }) }
                & $Send 'fallito' @{ To = 'bbb2222'; Error = 'esce con codice 1' }
                & $Send 'attesa' @{ To = 'main bbb2222 (25/11/2026)'; Hours = 6 }
            }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 3 -Exactly -ParameterFilter { $Topic -eq 'aggiornamenti' }
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'aggiornamenti' -and $Text -match 'Suite aggiornata' -and $Text -match 'href="https://ado/pullrequest/1202">PR 1202' }
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'aggiornamenti' -and $Text -match 'tornato alla versione di prima' -and $Text -match 'codice 1' }
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'aggiornamenti' -and $Text -match 'da oltre 6 ore' }
        }
        It 'C5: la copia lasciata a meta e urgente: va nel topic urgenti, non in Aggiornamenti' {
            Mock Invoke-SuiteUpdate { & $Send 'copiaRotta' @{ Hash = 'abc1234'; Prima = 'def5678'; Error = 'git ha detto di no' } }
            Invoke-SupervisorScript | Out-Null
            Should -Invoke Send-TelegramMessage -Times 1 -Exactly -ParameterFilter { $Topic -eq 'urgenti' -and $Text -match 'la copia e rimasta a meta' -and $Text -match 'abc1234' }
            Should -Invoke Send-TelegramMessage -Times 0 -Exactly -ParameterFilter { $Topic -eq 'aggiornamenti' }
        }
        It 'un invio che non riesce lo sa il modulo (che non da per detto l avviso): l eccezione risale a lui, non al giro' {
            Mock Send-TelegramMessage { throw 'telegram giu' }
            $global:SendError = $null
            Mock Invoke-SuiteUpdate { try { & $Send 'fallito' @{ To = 'x'; Error = 'e' } } catch { $global:SendError = $_.Exception.Message } }
            $out = Invoke-SupervisorScript
            $global:SendError | Should -Match 'invio su Telegram non riuscito'
            $out | Should -Not -Match 'giro del supervisore interrotto'
        }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
