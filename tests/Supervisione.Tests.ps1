BeforeAll {
    # D53: Get-Config e Get-ConfigSupervisore leggono impostazioni.json dalla cartella dati: i test non devono vedere quella vera di chi li lancia.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Supervisione.psm1') -Force -Global
    Import-Module (Join-Path $PSScriptRoot '../src/Telegram.psm1') -Global
    Import-Module (Join-Path $PSScriptRoot '../src/Sessioni.psm1') -Global
    $script:Cfg = Get-SupervisorConfig
    $script:TrueLimits = Get-Content (Join-Path $PSScriptRoot '../config/limiti.json') -Raw | ConvertFrom-Json

    # Un'ora locale (i riepiloghi hanno orari locali) come istante UTC. Il 23/11/2026 e un lunedi, il 28 un sabato.
    function New-Time([int]$Day, [int]$Hours, [int]$Minutes = 0) {
        [datetime]::new(2026, 11, $Day, $Hours, $Minutes, 0, [DateTimeKind]::Local).ToUniversalTime()
    }
    $script:Now = New-Time 23 10 0

    # Un'osservazione in cui va tutto bene: ogni test cambia solo la sezione che prova.
    function New-Observation {
        $now = $script:Now
        @{
            Now = $now; PcStartup = $now.AddHours(-5); UrlBaseCard = 'https://ado/board/_workitems/edit/'; OrganizationUrl = 'https://ado'
            DashboardUrl = 'http://localhost:18799/vista.html'; TagOnHold = 'on-hold'; Limits = $script:TrueLimits
            MapProjects = @('Acme.AI'); DeployDefinitions = @(115); SenzaPat = $false; DashboardMissed = 0
            PreviousRuns = @($now.AddMinutes(-7), $now.AddMinutes(-2))
            Dispatcher = @{ Read = $true; Error = $null; Enabled = $true; State = 'Ready'; LastCycle = $now.AddMinutes(-2); Outcome = 0 }
            DashboardActivity = @{ Read = $true; Error = $null; Enabled = $true; State = 'Running'; LastCycle = $now.AddHours(-3); Outcome = 267009 }
            DashboardResponds = $true; DashboardError = $null
            Log = @{ Read = $true; Error = $null; Lines = @() }
            Quota = @{ Read = $true; Error = $null; Dati = @{} }
            Pat = @{ Read = $true; Error = $null; Expiry = $now.AddDays(60) }
            Card = @{ Read = $true; Error = $null; Lines = @(); StopsForHours = @{} }
            Pipeline = @{ Read = $true; Error = $null; Active = @(); Orchestrators = @(); PoolAgents = @(); ReadAgents = $true; AgentsErrors = @(); Failed = @(); Errors = @(); Reasons = @{}; Last = @{} }
        }
    }
    # una riga di log di N minuti fa, come la scrive lo smistatore (data locale), con il testo di un modello di Comune.psm1
    function New-RecentLine([double]$MinutesAgo, [string]$Level, [string]$Text) {
        '{0} {1} {2}' -f $script:Now.AddMinutes(-$MinutesAgo).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Text
    }
    function New-Supervisor { Get-SupervisorState -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')) }
    function Get-Line([string]$Time, [string]$Level, [string]$Text) { "2026-11-23 $Time $Level $Text" }
    function New-CardLine($Id, $Activity = $null, $Reason = $null, $Actions = 0, $ManualAction = $null, $Failure = $null, $State = 'In review') {
        [pscustomobject]@{ Id = $Id; Title = "Titolo $Id"; State = $State; Actions = $Actions; Role = $null; Reason = $Reason; ManualAction = $ManualAction; Activity = $Activity
            Question = $null; Error = $Failure; Pr = $null; Url = "https://ado/board/_workitems/edit/$Id"; Signature = 'f' }
    }
    function New-Run($Id, $Type = 'ci', $Branch = 'develop', $Pipeline = 'build-ci', $Project = 'Acme.AI', $Def = 20, $Outcome = 'failed', $State = 'concluso', $Start = $null) {
        [pscustomobject]@{ SourceVersion = 'abc123'; TemplateParameters = $null; Id = $Id; Project = $Project; Pipeline = $Pipeline; Branch = $Branch; State = $State; Phase = $null; Outcome = $Outcome; Type = $Type
            DefinitionId = $Def; Start = $Start; End = $script:Now.AddHours(-1); Url = "https://ado/run/$Id" }
    }
    function Get-NormalPlan($Now, $Startup) {
        $script:S.lastExecution = $Now.AddMinutes(-5).ToString('o')
        Get-NoticePlan -Supervisor $script:S -Now $Now -Config $script:Cfg -PcStartup $Startup
    }
    function Get-Keys($Problems) { @($Problems | ForEach-Object { $_.Key }) }
}

Describe 'Get-SupervisorConfig' {
    It 'legge config/supervisore.json del repo' {
        $c = Get-SupervisorConfig
        $c.noCycleMinutes | Should -BeGreaterThan 0
        @($c.summarySchedules).Count | Should -BeGreaterThan 0
    }
    It 'retryablePipelines: vuoto di default, e una voce senza progetto o definitionId e un errore' {
        @(Get-Field $script:Cfg 'retryablePipelines').Count | Should -Be 0
        $r = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory "$r/config" | Out-Null
        $c = Get-Content (Join-Path $PSScriptRoot '../config/supervisore.json') -Raw | ConvertFrom-Json
        $c.retryablePipelines = @([pscustomobject]@{ project = 'P' })
        $c | ConvertTo-Json -Depth 5 | Set-Content "$r/config/supervisore.json"
        { Get-SupervisorConfig -Root $r } | Should -Throw '*definitionId*'
        $c.retryablePipelines = @([pscustomobject]@{ project = 'P'; definitionId = 7 })
        $c | ConvertTo-Json -Depth 5 | Set-Content "$r/config/supervisore.json"
        @((Get-SupervisorConfig -Root $r).retryablePipelines).Count | Should -Be 1
    }
    It 'rifiuta un valore mancante, un orario sbagliato, un testo che non e un espressione' {
        $r = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory "$r/config" | Out-Null
        $base = Get-Content (Join-Path $PSScriptRoot '../config/supervisore.json') -Raw | ConvertFrom-Json
        $write = { param($o) $o | ConvertTo-Json -Depth 5 | Set-Content "$r/config/supervisore.json" }
        $c = $base | ConvertTo-Json -Depth 5 | ConvertFrom-Json; $c.PSObject.Properties.Remove('noCycleMinutes'); & $write $c
        { Get-SupervisorConfig -Root $r } | Should -Throw "*'noCycleMinutes'*"
        $c = $base | ConvertTo-Json -Depth 5 | ConvertFrom-Json; $c.summarySchedules = @('8:30'); & $write $c
        { Get-SupervisorConfig -Root $r } | Should -Throw '*HH:mm*'
        $c = $base | ConvertTo-Json -Depth 5 | ConvertFrom-Json; $c.infrastructureTexts = @('(non chiusa'); & $write $c
        { Get-SupervisorConfig -Root $r } | Should -Throw '*espressione*'
        { Get-SupervisorConfig -Root (Join-Path $TestDrive 'non-c-e') } | Should -Throw '*mancante*'
    }
}

Describe 'Controllo 1: lo smistatore' {
    It 'tutto bene: nessun problema' {
        @(Get-DispatcherProblems (New-Observation) $script:Cfg).Count | Should -Be 0
    }
    It 'fermo da piu di noCycleMinutes con il PC acceso da piu di cosi: urgente' {
        $o = New-Observation; $o.Dispatcher.LastCycle = $script:Now.AddMinutes(-($script:Cfg.noCycleMinutes + 1))
        $p = @(Get-DispatcherProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'smistatore-fermo'; $p[0].Urgent | Should -BeTrue; $p[0].FromDiagnosis | Should -BeFalse
        $p[0].Action | Should -Match 'Utilita di pianificazione'
    }
    It 'il supervisore non girava (PC sospeso o spento): lo smistatore al risveglio non e fermo, nemmeno con il PC acceso da ore' {
        $o = New-Observation; $o.Dispatcher.LastCycle = $script:Now.AddHours(-3)
        $o.PreviousRuns = @($script:Now.AddHours(-3))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
        $o.PreviousRuns = @()
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'il supervisore girava ma con un buco piu grande di due intervalli: non e uno smistatore fermo' {
        $small = [pscustomobject]@{ noCycleMinutes = 10; intervalMinutes = 2 }
        $o = New-Observation; $o.Dispatcher.LastCycle = $script:Now.AddHours(-3)
        $o.PreviousRuns = @($script:Now.AddMinutes(-9))
        @(Get-DispatcherProblems $o $small).Count | Should -Be 0
        $o.PreviousRuns = @($script:Now.AddMinutes(-9), $script:Now.AddMinutes(-6), $script:Now.AddMinutes(-3))
        (Get-Keys (Get-DispatcherProblems $o $small)) | Should -Contain 'smistatore-fermo'
    }
    It 'Test-SupervisoreContinuo: serve un esecuzione nella finestra e nessun buco oltre due intervalli, l attuale compresa' {
        $a = $script:Now
        Test-ContinuousSupervisor @($a.AddMinutes(-7), $a.AddMinutes(-2)) $a $script:Cfg | Should -BeTrue
        Test-ContinuousSupervisor @($a.AddMinutes(-2)) $a $script:Cfg | Should -BeTrue
        Test-ContinuousSupervisor @($a.AddMinutes(-9)) $a $script:Cfg | Should -BeTrue
        Test-ContinuousSupervisor @() $a $script:Cfg | Should -BeFalse
        Test-ContinuousSupervisor $null $a $script:Cfg | Should -BeFalse
        Test-ContinuousSupervisor @($a.AddMinutes(-30)) $a $script:Cfg | Should -BeFalse
        $small = [pscustomobject]@{ noCycleMinutes = 10; intervalMinutes = 2 }
        Test-ContinuousSupervisor @($a.AddMinutes(-9)) $a $small | Should -BeFalse
    }
    It 'appena sotto la soglia: niente' {
        $o = New-Observation; $o.Dispatcher.LastCycle = $script:Now.AddMinutes(-($script:Cfg.noCycleMinutes - 1))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'PC acceso da poco: uno smistatore che non ha girato a PC spento non e un problema' {
        $o = New-Observation; $o.Dispatcher.LastCycle = $script:Now.AddHours(-20); $o.PcStartup = $script:Now.AddMinutes(-3)
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'mai girato e PC acceso da tempo: urgente' {
        $o = New-Observation; $o.Dispatcher.LastCycle = $null
        (Get-Keys (Get-DispatcherProblems $o $script:Cfg)) | Should -Contain 'smistatore-fermo'
    }
    It 'disabilitato: una voce del riepilogo, non urgente, e nessun controllo di giro fermo' {
        $o = New-Observation; $o.Dispatcher.Enabled = $false; $o.Dispatcher.LastCycle = $script:Now.AddDays(-2)
        $p = @(Get-DispatcherProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'smistatore-disabilitato'; $p[0].Urgent | Should -BeFalse
        $p[0].Action | Should -Match 'riabilitalo da Utilita di pianificazione'
    }
    It 'giro interrotto a ogni giro (righe vere dello smistatore, con codice 0): urgente e da diagnosi' {
        $o = New-Observation
        $o.Log.Lines = @((New-RecentLine 6 'ERRORE' (Format-LogLine 'GiroInterrotto' @('rete assente'))), (New-RecentLine 4 'ERRORE' (Format-LogLine 'GiroInterrotto' @('rete assente'))), (New-RecentLine 2 'ERRORE' (Format-LogLine 'GiroInterrotto' @('rete assente'))))
        $p = @(Get-DispatcherProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'smistatore-giro-interrotto'; $p[0].Urgent | Should -BeTrue; $p[0].FromDiagnosis | Should -BeTrue
        $p[0].Text | Should -Match 'rete assente'
    }
    It 'una riga sola, o righe vecchie, o il giro fermato per il PAT (ha il suo problema): niente' {
        $o = New-Observation
        $o.Log.Lines = @((New-RecentLine 2 'ERRORE' (Format-LogLine 'GiroInterrotto' @('rete assente'))))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
        $o.Log.Lines = @((New-RecentLine 40 'ERRORE' (Format-LogLine 'GiroInterrotto' @('x'))), (New-RecentLine 30 'ERRORE' (Format-LogLine 'GiroInterrotto' @('x'))), (New-RecentLine 20 'ERRORE' (Format-LogLine 'GiroInterrotto' @('x'))))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
        $o.Log.Lines = @((New-RecentLine 4 'ERRORE' (Format-LogLine 'GiroFermato' @((Get-ExpiredPatText)))), (New-RecentLine 2 'ERRORE' (Format-LogLine 'GiroFermato' @((Get-ExpiredPatText)))))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'un giro in corso non e un giro fermo, a meno che non duri da piu di silenceMinutes' {
        $o = New-Observation; $o.Dispatcher.State = 'Running'
        $o.Dispatcher.LastCycle = $script:Now.AddMinutes(-($script:Cfg.noCycleMinutes + 5))
        @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
        $o.Dispatcher.LastCycle = $script:Now.AddMinutes(-($script:TrueLimits.silenceMinutes + 5))
        (Get-Keys (Get-DispatcherProblems $o $script:Cfg)) | Should -Contain 'smistatore-fermo'
    }
    It 'esito diverso da zero: urgente, con le ultime righe ERRORE del log' {
        $o = New-Observation; $o.Dispatcher.Outcome = 1
        $o.Log.Lines = @((Get-Line '09:50:00' 'ERRORE' 'giro interrotto: rete assente'), (Get-Line '09:51:00' 'INFO' 'altro'))
        $p = @(Get-DispatcherProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'smistatore-errore'; $p[0].Urgent | Should -BeTrue
        $p[0].Text | Should -Match 'giro interrotto: rete assente'
    }
    It 'in esecuzione (267009) o mai partita (267011) non sono errori' {
        foreach ($code in 267009, 267011) {
            $o = New-Observation; $o.Dispatcher.Outcome = $code
            @(Get-DispatcherProblems $o $script:Cfg).Count | Should -Be 0
        }
    }
    It 'attivita che non si legge: un problema che lo dice, non urgente' {
        $o = New-Observation; $o.Dispatcher = @{ Read = $false; Error = 'non trovata' }
        $p = @(Get-DispatcherProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'lettura-smistatore'; $p[0].Urgent | Should -BeFalse; $p[0].Text | Should -Match 'non trovata'
    }
}

Describe 'Controllo 2: errore ripetuto su una card' {
    It 'la stessa card saltata consecutiveErrorsByCard volte di fila: voce da diagnosi (il caso della card 9)' {
        $o = New-Observation
        $o.Log.Lines = @(1..$script:Cfg.consecutiveErrorsByCard | ForEach-Object { Get-Line "09:0$_`:00" 'ERRORE' "card 9: lettura non riuscita, la salto in questo giro: The property 'result' cannot be found" })
        $p = @(Get-CardErrorProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'errore-card-9'; $p[0].FromDiagnosis | Should -BeTrue; $p[0].Urgent | Should -BeFalse
        $p[0].Text | Should -Match "'result' cannot be found"
        $p[0].Link | Should -Be 'https://ado/board/_workitems/edit/9'
    }
    It 'una volta in meno: niente' {
        $o = New-Observation
        $o.Log.Lines = @(1..($script:Cfg.consecutiveErrorsByCard - 1) | ForEach-Object { Get-Line "09:0$_`:00" 'ERRORE' 'card 9: lettura non riuscita, la salto in questo giro: x' })
        @(Get-CardErrorProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'un altra riga della stessa card in mezzo spezza la serie; le righe di altre card e dell on-hold no' {
        $o = New-Observation
        $r = @(); $n = $script:Cfg.consecutiveErrorsByCard
        foreach ($i in 1..$n) {
            $r += Get-Line "09:0$i`:00" 'ERRORE' "card 9: l'azione CreaWorktree e fallita: x"
            $r += Get-Line "09:0$i`:10" 'INFO' 'card 12: lanciata la sessione s'
            $r += Get-Line "09:0$i`:20" 'INFO' 'card 9: on-hold: L''azione CreaWorktree e fallita (per x)'
        }
        $o.Log.Lines = $r
        (Get-Keys (Get-CardErrorProblems $o $script:Cfg)) | Should -Contain 'errore-card-9'
        $o.Log.Lines = @($r[0..($r.Count - 4)]) + @(Get-Line '09:30:00' 'INFO' 'card 9: lanciata la sessione s') + @(Get-Line '09:31:00' 'ERRORE' 'card 9: lettura non riuscita: x')
        @(Get-CardErrorProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'due card diverse non si sommano' {
        $o = New-Observation
        $o.Log.Lines = @(1..$script:Cfg.consecutiveErrorsByCard | ForEach-Object { Get-Line "09:0$_`:00" 'ERRORE' "card $(7 + ($_ % 2)): lettura non riuscita: x" })
        @(Get-CardErrorProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'il log che non si legge e un problema, non un errore del controllo' {
        $o = New-Observation; $o.Log = @{ Read = $false; Error = 'bloccato'; Lines = @() }
        (Get-CardErrorProblems $o $script:Cfg)[0].Key | Should -Be 'lettura-log'
    }
}

Describe 'Le righe di log: chi scrive e chi legge usano gli stessi modelli' {
    It 'ogni modello, riempito con dei valori, e riconosciuto dalla sua espressione regolare (e dai valori si risale)' -ForEach @(
        @{ Name = 'OnHold'; Values = @('5', 'motivo', 'limite') }, @{ Name = 'OnHoldFallito'; Values = @('5', 'boom') },
        @{ Name = 'LetturaNonRiuscita'; Values = @('9', "The property 'result' cannot be found") }, @{ Name = 'AzioneFallita'; Values = @('5', 'CreaWorktree', 'git rifiutato') },
        @{ Name = 'GiroInterrotto'; Values = @('rete assente') }, @{ Name = 'GiroFermato'; Values = @('PAT scaduto') }, @{ Name = 'PatInScadenza'; Values = @('20/12/2026') }) {
        $text = Format-LogLine $Name $Values
        $m = [regex]::Match($text, (Get-LogLineRegex $Name))
        $m.Success | Should -BeTrue
        for ($i = 0; $i -lt $Values.Count; $i++) { $m.Groups[$i + 1].Value | Should -Be $Values[$i] }
    }
    It 'sono tutti i modelli che esistono: un modello nuovo va provato qui' {
        @(Get-LogLineModelNames | Sort-Object) | Should -Be @('AzioneFallita', 'GiroFermato', 'GiroInterrotto', 'LetturaNonRiuscita', 'OnHold', 'OnHoldFallito', 'PatInScadenza')
    }
    It 'il messaggio del 401 che scrive Ado.psm1 e riconosciuto come PAT rifiutato' {
        (Get-ExpiredPatText) | Should -Match (Get-RejectedPatRegex)
        'Response status code does not indicate success: 401 (Unauthorized).' | Should -Match (Get-RejectedPatRegex)
    }
    It 'un nome di modello che non c e e un errore' {
        { Format-LogLine 'Inesistente' @('x') } | Should -Throw '*sconosciuto*'
    }
}

Describe 'Controllo 3: la vista' {
    It 'risponde, o ha mancato una volta sola: niente' {
        @(Get-DashboardProblems (New-Observation) (New-Supervisor) $script:Cfg).Count | Should -Be 0
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 1; $o.DashboardError = 'timeout'
        @(Get-DashboardProblems $o (New-Supervisor) $script:Cfg).Count | Should -Be 0
    }
    It 'giu dopo due mancate risposte di fila: una voce del riepilogo, la stessa a ogni riavvio (non si chiude e riapre)' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 2; $o.DashboardError = 'timeout'
        $p = @(Get-DashboardProblems $o (New-Supervisor) $script:Cfg)
        $p[0].Key | Should -Be 'vista-giu'; $p[0].Urgent | Should -BeFalse
        $o.DashboardMissed = 7
        (Get-DashboardProblems $o (New-Supervisor) $script:Cfg)[0].Key | Should -Be 'vista-giu'
    }
    It 'con l attivita disabilitata lo dice' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 3; $o.DashboardActivity.Enabled = $false
        (Get-DashboardProblems $o (New-Supervisor) $script:Cfg)[0].Text | Should -Match 'disabilitata'
    }
}

Describe 'I gesti' {
    It 'la vista non risponde da due controlli: avvia l attivita (non una volta sola)' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 1; $o.DashboardActivity.State = 'Ready'
        @(Get-SupervisorRemedies $o (New-Supervisor) $script:Cfg).Count | Should -Be 0
        $o.DashboardMissed = 2
        $g = @(Get-SupervisorRemedies $o (New-Supervisor) $script:Cfg)
        $g.Count | Should -Be 1; $g[0].Type | Should -Be 'RiavviaVista'; $g[0].Stops | Should -BeFalse
    }
    It 'se l attivita risulta in esecuzione ma non risponde: la ferma e la riavvia' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 2; $o.DashboardActivity.State = 'Running'
        (Get-SupervisorRemedies $o (New-Supervisor) $script:Cfg)[0].Stops | Should -BeTrue
    }
    It 'se l attivita e disabilitata non si tocca' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 5; $o.DashboardActivity.Enabled = $false
        @(Get-SupervisorRemedies $o (New-Supervisor) $script:Cfg).Count | Should -Be 0
    }
    It 'al piu una volta ogni dashboardRestartIntervalMinutes' {
        $o = New-Observation; $o.DashboardResponds = $false; $o.DashboardMissed = 4
        $s = New-Supervisor; $s.remedies.dashboardRestarts = @($script:Now.AddMinutes(-($script:Cfg.dashboardRestartIntervalMinutes - 1)).ToString('o'))
        @(Get-SupervisorRemedies $o $s $script:Cfg).Count | Should -Be 0
        $s.remedies.dashboardRestarts = @($script:Now.AddMinutes(-($script:Cfg.dashboardRestartIntervalMinutes + 1)).ToString('o'))
        @((Get-SupervisorRemedies $o $s $script:Cfg) | ForEach-Object Type) | Should -Be @('RiavviaVista')
    }
    It 'la vista risponde: nessun gesto' {
        @(Get-SupervisorRemedies (New-Observation) (New-Supervisor) $script:Cfg).Count | Should -Be 0
    }
    Context 'il rilancio dei run' {
        BeforeEach {
            $script:RetryableCfg = [pscustomobject]@{ queueMinutes = 60; infrastructureTexts = $script:Cfg.infrastructureTexts
                retryablePipelines = @([pscustomobject]@{ project = 'Acme.AI'; definitionId = 20 }) }
            $script:O = New-Observation
            $script:O.Pipeline.Failed = @(New-Run 501)
            $script:O.Pipeline.Reasons = @{ '501' = 'The agent lost communication with the server' }
            $script:O.Pipeline.Last = @{ 'Acme.AI|20|develop' = @{ Id = 501; State = 'completed'; Outcome = 'failed' } }
        }
        It 'con l elenco vuoto (il default) non rilancia mai: una voce "si potrebbe rilanciare", senza diagnosi' {
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:Cfg).Count | Should -Be 0
            $p = @(Get-PipelineProblems $script:O (New-Supervisor) $script:Cfg)
            $p[0].Key | Should -Be 'run-fallito-501'; $p[0].FromDiagnosis | Should -BeFalse
            $p[0].Action | Should -Match 'retryablePipelines'; $p[0].Action | Should -Match 'si potrebbe rilanciare'
        }
        It 'definizione in elenco, develop, ultimo run, fallito per infrastruttura: rilancia, con sorgente e parametri del run' {
            $g = @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:RetryableCfg)
            $g.Count | Should -Be 1; $g[0].Type | Should -Be 'RilanciaRun'; $g[0].Run.Id | Should -Be 501; $g[0].Run.SourceVersion | Should -Be 'abc123'
            @(Get-PipelineProblems $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
        }
        It 'mai main, nemmeno se la definizione e in elenco' {
            $script:O.Pipeline.Failed = @(New-Run 501 -Branch 'main')
            $script:O.Pipeline.Last = @{ 'Acme.AI|20|main' = @{ Id = 501; State = 'completed'; Outcome = 'failed' } }
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
            (Get-PipelineProblems $script:O (New-Supervisor) $script:RetryableCfg)[0].Action | Should -Match 'a mano'
        }
        It 'una definizione che non e in elenco non si rilancia' {
            $c = [pscustomobject]@{ queueMinutes = 60; infrastructureTexts = $script:Cfg.infrastructureTexts; retryablePipelines = @([pscustomobject]@{ project = 'Acme.AI'; definitionId = 99 }) }
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $c).Count | Should -Be 0
        }
        It 'se non e l ultimo run di quella definizione e ramo non si rilancia; se uno piu recente e riuscito la voce si chiude' {
            $script:O.Pipeline.Last = @{ 'Acme.AI|20|develop' = @{ Id = 505; State = 'inProgress'; Outcome = '' } }
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
            $script:O.Pipeline.Last = @{ 'Acme.AI|20|develop' = @{ Id = 505; State = 'completed'; Outcome = 'succeeded' } }
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
            @(Get-PipelineProblems $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
            # vale anche per un run fallito per un errore del codice
            $script:O.Pipeline.Reasons = @{ '501' = 'Assert.True() Failure' }
            @(Get-PipelineProblems $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
        }
        It 'senza sapere qual e l ultimo run (lettura fallita) non rilancia' {
            $script:O.Pipeline.Last = @{}
            @(Get-SupervisorRemedies $script:O (New-Supervisor) $script:RetryableCfg).Count | Should -Be 0
        }
        It 'una volta per run: gia rilanciato, niente gesto e niente voce' {
            $s = New-Supervisor; $s.remedies.retried['501'] = @{ when = $script:Now.ToString('o'); fresh = 600 }
            @(Get-SupervisorRemedies $script:O $s $script:RetryableCfg).Count | Should -Be 0
            @(Get-PipelineProblems $script:O $s $script:RetryableCfg).Count | Should -Be 0
        }
        It 'un run che e gia un nostro rilancio e fallisce di nuovo non si rilancia all infinito: diventa una voce' {
            $script:O.Pipeline.Failed = @(New-Run 600)
            $script:O.Pipeline.Reasons = @{ '600' = 'Timeout expired' }
            $script:O.Pipeline.Last = @{ 'Acme.AI|20|develop' = @{ Id = 600; State = 'completed'; Outcome = 'failed' } }
            $s = New-Supervisor; $s.remedies.retried['501'] = @{ when = $script:Now.ToString('o'); fresh = 600 }
            @(Get-SupervisorRemedies $script:O $s $script:RetryableCfg).Count | Should -Be 0
            $p = @(Get-PipelineProblems $script:O $s $script:RetryableCfg)
            $p[0].Key | Should -Be 'run-fallito-600'; $p[0].FromDiagnosis | Should -BeFalse
        }
        It 'un rilancio non riuscito (nuovo nullo) e una voce per run, per un giorno' {
            $s = New-Supervisor; $s.remedies.retried['501'] = @{ when = $script:Now.AddHours(-1).ToString('o'); fresh = $null }
            $s.remedies.retried['502'] = @{ when = $script:Now.AddHours(-30).ToString('o'); fresh = $null }
            $s.remedies.retried['503'] = @{ when = $script:Now.ToString('o'); fresh = 700 }
            $o = New-Observation
            (Get-Keys (Get-PipelineProblems $o $s $script:Cfg)) | Should -Be @('rilancio-fallito-501')
        }
        It 'Remove-RilanciatiVecchi toglie i rilanci di piu di tre giorni' {
            $s = New-Supervisor; $s.remedies.retried['1'] = @{ when = $script:Now.AddDays(-4).ToString('o'); fresh = 5 }; $s.remedies.retried['2'] = @{ when = $script:Now.AddDays(-1).ToString('o'); fresh = 6 }
            Remove-OldRetried -Supervisor $s -Now $script:Now
            @($s.remedies.retried.Keys) | Should -Be @('2')
        }
    }
    It 'mai su un deploy, un orchestrator, una validazione di PR o un ramo di una card, nemmeno con la pipeline in elenco' {
        $c = [pscustomobject]@{ queueMinutes = 60; infrastructureTexts = $script:Cfg.infrastructureTexts
            retryablePipelines = @([pscustomobject]@{ project = 'Acme.AI'; definitionId = 20 }, [pscustomobject]@{ project = 'Acme.AI'; definitionId = 115 }) }
        $o = New-Observation
        $o.Pipeline.Failed = @(
            (New-Run 1 -Type 'rilascio' -Pipeline 'deploy-test'), (New-Run 2 -Pipeline 'release-orchestrator'), (New-Run 3 -Def 115),
            (New-Run 4 -Type 'pr' -Branch 'PR #12' -Pipeline 'pr-validation'), (New-Run 5 -Branch 'feature/9-x'), (New-Run 6 -Branch 'fix/9-y'),
            (New-Run 7 -Project 'Altro.Progetto'), (New-Run 8 -Outcome 'canceled'))
        $o.Pipeline.Reasons = @{ '1' = 'LocalDB'; '2' = 'LocalDB'; '3' = 'LocalDB'; '4' = 'LocalDB'; '5' = 'LocalDB'; '6' = 'LocalDB'; '7' = 'LocalDB'; '8' = 'LocalDB' }
        @(Get-SupervisorRemedies $o (New-Supervisor) $c).Count | Should -Be 0
        @(Get-PipelineProblems $o (New-Supervisor) $c).Count | Should -Be 0
    }
    It 'un fallimento che non e infrastruttura non si rilancia: voce da diagnosi' {
        $o = New-Observation; $o.Pipeline.Failed = @(New-Run 502)
        $o.Pipeline.Reasons = @{ '502' = 'Failed A.Test_due [39 s] Assert.True() Failure' }
        @(Get-SupervisorRemedies $o (New-Supervisor) $script:Cfg).Count | Should -Be 0
        $p = @(Get-PipelineProblems $o (New-Supervisor) $script:Cfg)
        $p[0].Key | Should -Be 'run-fallito-502'; $p[0].FromDiagnosis | Should -BeTrue; $p[0].Link | Should -Be 'https://ado/run/502'
    }
    It 'tutti i testi di infrastructureTexts riconoscono un guasto, anche in maiuscole diverse' {
        Test-InfrastructureFailure 'LOST COMMUNICATION with the server' $script:Cfg | Should -BeTrue
        Test-InfrastructureFailure 'cannot open LocalDB instance' $script:Cfg | Should -BeTrue
        Test-InfrastructureFailure 'Timeout expired. The timeout period elapsed' $script:Cfg | Should -BeTrue
        Test-InfrastructureFailure 'The agent SRV-BUILD-3 was not found' $script:Cfg | Should -BeTrue
        Test-InfrastructureFailure 'Assert.Equal() Failure' $script:Cfg | Should -BeFalse
        Test-InfrastructureFailure '' $script:Cfg | Should -BeFalse
    }
}

Describe 'Controllo 4: le card' {
    It 'una card che aspetta Titolare e una voce del riepilogo con testo, azione e link della card' {
        $o = New-Observation
        $o.Card.Lines = @(
            (New-CardLine 11 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold, togliendo il tag si rilancia il deploy in Test' }),
            (New-CardLine 12 @{ Activity = 'prova'; Stops = $true; Text = 'La card aspetta la tua verifica.' }),
            (New-CardLine 13 @{ Activity = 'rispondi'; Stops = $true; Text = 'responsabile aspetta una tua risposta sulla card' }),
            (New-CardLine 14 @{ Activity = 'rilascia'; Stops = $false; Text = 'unita in develop: aspetta il rilascio in produzione' }))
        $p = @(Get-CardProblems $o $script:Cfg)
        (Get-Keys $p) | Should -Be @('card-11-sblocca', 'card-12-prova', 'card-13-rispondi', 'rilasci')
        $p | ForEach-Object { $_.Urgent | Should -BeFalse; $_.FromDiagnosis | Should -BeFalse }
        $p[0].Text | Should -Match 'Card #11'; $p[0].Text | Should -Match 'deploy in Test'
        $p[0].Action | Should -Match 'togli il tag on-hold'
        $p[0].Link | Should -Be 'https://ado/board/_workitems/edit/11'
    }
    It 'un on-hold che lo smistatore sta per togliere da solo non e una voce' {
        $o = New-Observation
        $r = New-CardLine 15 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }; $r | Add-Member TogliAttesa $true
        $o.Card.Lines = @($r, (New-CardLine 16 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }))
        (Get-Keys (Get-CardProblems $o $script:Cfg)) | Should -Be @('card-16-sblocca')
    }
    It 'D57: on-hold con Cosa fare: il gesto e l azione, le righe il resto, con le card che la aspettano' {
        $o = New-Observation
        $r = New-CardLine 86 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }
        $r | Add-Member Directions @{ ManualAction = 'rilancia la validazione del gateway sulla PR 1146'; Source = 'agente' }
        $r | Add-Member WhatToDo @('1. rilancia la validazione del gateway sulla PR 1146', "2. Togli l'on-hold: x.", 'Perche: y', 'Non riportarla in Draft o in New: z')
        $r | Add-Member Blocked @{ Role = 'responsabile'; Lines = @('diagnosi lunga') }
        $d = New-CardLine 74 $null; $d | Add-Member Reason @{ Type = 'predecessori'; Predecessors = @(@{ Id = 86; State = 'In development' }) } -Force
        $o.Card.Lines = @($r, $d)
        $p = @(Get-CardProblems $o $script:Cfg | Where-Object { $_.Key -like 'card-86-*' })
        (Get-Keys $p) | Should -Be @('card-86-sblocca')
        $p[0].Text | Should -Match 'Card #86 .*: in on-hold$'
        $p[0].Action | Should -Be 'rilancia la validazione del gateway sulla PR 1146'
        $p[0].Lines | Should -Be @("2. Togli l'on-hold: x.", 'Perche: y', 'Non riportarla in Draft o in New: z', 'Tiene ferme anche: #74')
    }
    It 'D57: un bloccato con resoconto e solo il Cosa fare predefinito resta al resoconto' {
        $o = New-Observation
        $r = New-CardLine 56 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }
        $r | Add-Member Directions @{ ManualAction = 'generico'; Source = 'predefinita' }
        $r | Add-Member WhatToDo @('1. generico', '2. x')
        $r | Add-Member Blocked @{ Role = 'responsabile'; Lines = @('passo 1') }
        $o.Card.Lines = @($r)
        (Get-Keys (Get-CardProblems $o $script:Cfg)) | Should -Be @('card-56-bloccato')
    }
    It 'on-hold nato da un bloccato con resoconto: voce sua con le righe del resoconto, niente diagnosi, il tag solo dopo' {
        $o = New-Observation
        $r = New-CardLine 56 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold, togliendo il tag si riprende la sessione' }
        $r | Add-Member Blocked @{ Role = 'responsabile'; Lines = @('In Test non c e il codice della card.', '1. Accodare release-orchestrator') }
        $o.Card.Lines = @($r)
        $p = @(Get-CardProblems $o $script:Cfg)
        (Get-Keys $p) | Should -Be @('card-56-bloccato')
        $p[0].FromDiagnosis | Should -BeFalse; $p[0].Urgent | Should -BeFalse
        $p[0].Text | Should -Match 'Card #56'; $p[0].Text | Should -Match 'responsabile ha chiuso bloccato'
        $p[0].Text | Should -Not -Match 'si riprende la sessione'
        $p[0].Action | Should -Match 'passi del responsabile'; $p[0].Action | Should -Match 'togli il tag on-hold solo dopo'
        $p[0].Lines | Should -Be @('In Test non c e il codice della card.', '1. Accodare release-orchestrator')
        $p[0].Link | Should -Be 'https://ado/board/_workitems/edit/56'
    }
    It 'on-hold nato da un bloccato senza resoconto: va alla diagnosi del modello' {
        $o = New-Observation
        $r = New-CardLine 57 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }
        $r | Add-Member Blocked @{ Role = 'collaudatore'; Lines = @() }
        $o.Card.Lines = @($r)
        $p = @(Get-CardProblems $o $script:Cfg)
        (Get-Keys $p) | Should -Be @('card-57-bloccato-senza-resoconto')
        $p[0].FromDiagnosis | Should -BeTrue; $p[0].Text | Should -Match 'collaudatore ha chiuso bloccato senza resoconto'
        @($p[0].Lines).Count | Should -Be 0
    }
    It 'un on-hold nato da un bloccato che lo smistatore sta per togliere non e una voce' {
        $o = New-Observation
        $r = New-CardLine 58 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }
        $r | Add-Member Blocked @{ Role = 'responsabile'; Lines = @('x') }; $r | Add-Member TogliAttesa $true
        $o.Card.Lines = @($r)
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
    }
    Context 'Get-BlockedReport' {
        BeforeAll {
            function New-Session($Role, $End, $Outcome, $Text = 'resoconto') { @{ role = $Role; end = $End; outcome = $Outcome; text = $Text; reason = 'attesa' } }
        }
        It 'la sessione finita per ultima e del responsabile con esito bloccato: il suo resoconto, ripulito, in righe' {
            $text = "La card 56 resta **bloccata**.`n`n- **Cosa c'e in Test:** la build della 55.`n1. Accodare ``release-orchestrator`` con ``forceRedeploy`` a ``true``.`n`nESITO=bloccato"
            $sc = @{ lastRole = 'collaudatore'; lastSession = @{
                    collaudatore = (New-Session 'collaudatore' '2026-11-24T16:20:00Z' 'bloccato' 'il collaudatore')
                    responsabile = (New-Session 'responsabile' '2026-11-24T16:33:09Z' 'bloccato' $text)
                    dev = (New-Session 'dev' '2026-11-24T13:57:11Z' 'fatto') } }
            $b = Get-BlockedReport $sc
            $b.Role | Should -Be 'responsabile'
            $b.Lines | Should -Be @('La card 56 resta bloccata.', "Cosa c'e in Test: la build della 55.", '1. Accodare release-orchestrator con forceRedeploy a true.')
        }
        It 'vale anche per il collaudatore, e per lo stato letto da JSON' {
            $sc = '{"lastSession":{"collaudatore":{"end":"2026-11-24T16:40:00Z","outcome":"bloccato","text":"manca urlTest\nESITO=bloccato"},"dev":{"end":"2026-11-24T10:00:00Z","outcome":"fatto","text":"x"}}}' | ConvertFrom-Json
            $b = Get-BlockedReport $sc
            $b.Role | Should -Be 'collaudatore'; $b.Lines | Should -Be @('manca urlTest')
        }
        It 'al piu Max righe; un resoconto vuoto da righe vuote' {
            $sc = @{ lastSession = @{ responsabile = (New-Session 'responsabile' '2026-11-24T16:00:00Z' 'bloccato' "a`nb`nc`nd") } }
            (Get-BlockedReport $sc -Max 2).Lines | Should -Be @('a', 'b')
            $sc.lastSession.responsabile.text = "`nESITO=bloccato`n"
            $b = Get-BlockedReport $sc
            $b.Role | Should -Be 'responsabile'; @($b.Lines).Count | Should -Be 0
        }
        It 'null se l ultima sessione non e un bloccato del collaudatore o del responsabile' {
            $sc = @{ lastSession = @{
                    responsabile = (New-Session 'responsabile' '2026-11-24T10:00:00Z' 'bloccato')
                    dev = (New-Session 'dev' '2026-11-24T12:00:00Z' 'bloccato') } }
            Get-BlockedReport $sc | Should -BeNullOrEmpty
            $sc = @{ lastSession = @{ collaudatore = (New-Session 'collaudatore' '2026-11-24T12:00:00Z' 'respinto') } }
            Get-BlockedReport $sc | Should -BeNullOrEmpty
            Get-BlockedReport @{ lastSession = $null } | Should -BeNullOrEmpty
            Get-BlockedReport $null | Should -BeNullOrEmpty
        }
        It 'un on-hold messo da Close-Sessione (holdCause) non e nato dal bloccato, anche con ESITO=bloccato' {
            $sc = @{ holdCause = 'scritture'; lastSession = @{ collaudatore = (New-Session 'collaudatore' '2026-11-24T12:00:00Z' 'bloccato') } }
            Get-BlockedReport $sc | Should -BeNullOrEmpty
        }
        It 'una sessione senza fine conta dal suo inizio: un silenzio dopo il bloccato non ripropone il resoconto vecchio' {
            $sc = @{ lastSession = @{
                    responsabile = (New-Session 'responsabile' '2026-11-24T10:00:00Z' 'bloccato')
                    collaudatore = @{ role = 'collaudatore'; start = '2026-11-24T11:00:00Z'; end = $null; outcome = $null; text = $null } } }
            Get-BlockedReport $sc | Should -BeNullOrEmpty
        }
        It 'i blocchi recintati spariscono, il markdown di riga e il grassetto pure, il codice in linea resta intero con i suoi asterischi' {
            $text = "## Causa`n> citata`n+ voce`n``````text`nstack riga 1`nstack riga 2`n```````nFiltro ``**/*.csproj`` e [la build](https://ado/b/1).`nESITO=bloccato"
            $sc = @{ lastSession = @{ responsabile = (New-Session 'responsabile' '2026-11-24T16:00:00Z' 'bloccato' $text) } }
            (Get-BlockedReport $sc).Lines | Should -Be @('Causa', 'citata', 'voce', 'Filtro **/*.csproj e la build (https://ado/b/1).')
        }
        It 'un lastSession vuota letta da JSON non e un errore' {
            Get-BlockedReport ('{"lastSession":{}}' | ConvertFrom-Json) | Should -BeNullOrEmpty
        }
    }
    It 'validazione della PR in corso da piu di validationMinutes dalla fine di dev: una voce del riepilogo con il link al log' {
        $o = New-Observation
        $r = New-CardLine 17; $r.Pr = [pscustomobject]@{ Id = 4; Validation = 'inCorso'; UrlLog = 'https://log/4' }
        $r | Add-Member EndValidation $script:Now.AddMinutes(-($script:TrueLimits.validationMinutes + 5))
        $o.Card.Lines = @($r)
        $p = @(Get-CardProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'validazione-lunga-17'; $p[0].Urgent | Should -BeFalse; $p[0].Link | Should -Be 'https://log/4'
        $r.EndValidation = $script:Now.AddMinutes(-($script:TrueLimits.validationMinutes - 5))
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
        $r.EndValidation = $script:Now.AddHours(-5); $r.Pr.Validation = 'verde'
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'senza il PAT dello smistatore non si leggono card ne pipeline: il problema e il PAT, non loro' {
        $o = New-Observation; $o.SenzaPat = $true
        $o.Card = @{ Read = $false; Error = 'manca'; Lines = @(); StopsForHours = @{} }
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
        $o.Pipeline.Read = $false
        @(Get-PipelineProblems $o (New-Supervisor) $script:Cfg).Count | Should -Be 0
        $p = @(Get-PatProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'pat-mancante'; $p[0].Urgent | Should -BeTrue; $p[0].Action | Should -Match 'Install-Attrezzi.ps1 -Pat'
    }
    It 'ferma da noMovementHours senza on-hold, sessione, azioni ne motivo: voce da diagnosi' {
        $o = New-Observation; $o.Card.Lines = @(New-CardLine 20)
        $o.Card.StopsForHours = @{ '20' = $script:Cfg.noMovementHours + 0.5 }
        $p = @(Get-CardProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'ferma-20'; $p[0].FromDiagnosis | Should -BeTrue
    }
    It 'ferma da meno della soglia: niente' {
        $o = New-Observation; $o.Card.Lines = @(New-CardLine 20)
        $o.Card.StopsForHours = @{ '20' = $script:Cfg.noMovementHours - 0.5 }
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'le card ferme per un motivo noto non sono problemi, nemmeno da molto' -ForEach @(
        @{ Type = 'predecessori' }, @{ Type = 'limiteRepo' }, @{ Type = 'limiteTest' }, @{ Type = 'limiteSessioni' }, @{ Type = 'quota' }) {
        $o = New-Observation; $o.Card.Lines = @(New-CardLine 21 -Reason @{ Type = $Type })
        $o.Card.StopsForHours = @{ '21' = 500 }
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'D52: una card In feature branch (AspettaFunzionalita) non e "ferma senza on-hold", nemmeno da molto' {
        $o = New-Observation
        $inFeature = New-CardLine 25 -State 'In feature branch'; $inFeature | Add-Member WaitForFeatureGroup $true
        $o.Card.Lines = @($inFeature)
        $o.Card.StopsForHours = @{ '25' = 500 }
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
        # la stessa riga senza il segno e ferma come sempre: la regola non e allentata per le altre
        $isolated = New-CardLine 27 -State 'In feature branch'
        $o.Card.Lines = @($isolated); $o.Card.StopsForHours = @{ '27' = 500 }
        (Get-Keys (Get-CardProblems $o $script:Cfg)) | Should -Be @('ferma-27')
    }
    It 'D52: la card di chiusura in Draft e una voce di una persona, una sola anche se la dicono due sorelle, con il gesto e il link della chiusura' {
        $o = New-Observation
        $m = @{ Type = 'chiusuraInBozza'; Role = $null; Closing = 32; ManualAction = 'sposta la card #32 in New' }
        $o.Card.Lines = @((New-CardLine 30 -Reason $m -State 'In feature branch'), (New-CardLine 31 -Reason $m -State 'In feature branch'))
        $o.Card.StopsForHours = @{ '30' = 500; '31' = 500 }
        $p = @(Get-CardProblems $o $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'chiusura-32-bozza'
        $p[0].Urgent | Should -BeFalse; $p[0].FromDiagnosis | Should -BeFalse
        $p[0].Text | Should -Match '#32'
        $p[0].Action | Should -Be 'sposta la card #32 in New'
        $p[0].Link | Should -Be 'https://ado/board/_workitems/edit/32'
    }
    It 'una card con azioni pronte, un gesto atteso o un errore di lettura non e "ferma senza motivo"' {
        $o = New-Observation
        $o.Card.Lines = @((New-CardLine 22 -Actions 1), (New-CardLine 23 -ManualAction @{ Type = 'x' }), (New-CardLine 24 -Failure 'boom'))
        $o.Card.StopsForHours = @{ '22' = 500; '23' = 500; '24' = 500 }
        @(Get-CardProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'le card che non si leggono sono un problema, non un errore' {
        $o = New-Observation; $o.Card = @{ Read = $false; Error = 'rete'; Lines = @(); StopsForHours = @{} }
        (Get-CardProblems $o $script:Cfg)[0].Key | Should -Be 'lettura-card'
    }
    It 'Update-FirmeCard: la stessa firma conserva il "dal", una firma cambiata riparte, una card sparita esce' {
        $t0 = $script:Now.AddHours(-8)
        $r = [pscustomobject]@{ Id = 30; Signature = 'a' }
        $f1 = Update-CardSignatures $null @($r) $t0
        $f1.StopsForHours['30'] | Should -Be 0
        $f2 = Update-CardSignatures $f1.Signatures @($r) $script:Now
        [math]::Round($f2.StopsForHours['30']) | Should -Be 8
        $f3 = Update-CardSignatures $f2.Signatures @([pscustomobject]@{ Id = 30; Signature = 'b' }) $script:Now
        $f3.StopsForHours['30'] | Should -Be 0
        (Update-CardSignatures $f2.Signatures @() $script:Now).Signatures.Count | Should -Be 0
    }
    It 'Get-FirmaCard cambia con stato, ultima sessione, motivo dell attesa e PR' {
        $r = [pscustomobject]@{ State = 'In review'; Pr = $null }
        $base = Get-CardSignature $r @{ lastSession = @{}; onHoldFor = $null }
        (Get-CardSignature $r @{ lastSession = @{}; onHoldFor = $null }) | Should -Be $base
        (Get-CardSignature ([pscustomobject]@{ State = 'Ready'; Pr = $null }) @{ lastSession = @{}; onHoldFor = $null }) | Should -Not -Be $base
        (Get-CardSignature $r @{ lastSession = @{ dev = @{ id = 's1' } }; onHoldFor = $null }) | Should -Not -Be $base
        (Get-CardSignature $r @{ lastSession = @{}; onHoldFor = 'limite' }) | Should -Not -Be $base
        (Get-CardSignature ([pscustomobject]@{ State = 'In review'; Pr = [pscustomobject]@{ Id = 4; Validation = 'rossa' } }) @{ lastSession = @{}; onHoldFor = $null }) | Should -Not -Be $base
    }
}

Describe 'Controllo 5: le pipeline' {
    It 'gli agenti che non si leggono sono un problema a parte, non un elenco vuoto' {
        $o = New-Observation; $o.Pipeline.ReadAgents = $false; $o.Pipeline.AgentsErrors = @('pool degli agenti: 401')
        (Get-PipelineProblems $o (New-Supervisor) $script:Cfg)[0].Key | Should -Be 'lettura-agenti'
    }
    It 'un run in attesa di approvazione e urgente, con il link al run' {
        $o = New-Observation
        $o.Pipeline.Active = @([pscustomobject]@{ Id = 900; Pipeline = 'deploy'; Branch = 'develop'; State = 'inAttesa'; Phase = 'Test'; Start = $script:Now.AddMinutes(-5); Url = 'https://ado/run/900' })
        $p = @(Get-PipelineProblems $o (New-Supervisor) $script:Cfg)
        $p[0].Key | Should -Be 'approvazione-900'; $p[0].Urgent | Should -BeTrue; $p[0].Link | Should -Be 'https://ado/run/900'
    }
    It 'anche un orchestrator in attesa' {
        $o = New-Observation
        $o.Pipeline.Orchestrators = @([pscustomobject]@{ Id = 901; Pipeline = 'release-orchestrator'; Branch = 'main'; State = 'inAttesa'; Phase = $null; Start = $script:Now; Url = 'https://ado/run/901' })
        (Get-Keys (Get-PipelineProblems $o (New-Supervisor) $script:Cfg)) | Should -Be @('approvazione-901')
    }
    It 'un agente abilitato e offline e urgente; uno disabilitato o online no' {
        $o = New-Observation
        $o.Pipeline.PoolAgents = @([pscustomobject]@{ Pool = 'Interno'; Agents = @(
            [pscustomobject]@{ Name = 'a1'; Online = $false; Enabled = $true; Work = $null },
            [pscustomobject]@{ Name = 'a2'; Online = $false; Enabled = $false; Work = $null },
            [pscustomobject]@{ Name = 'a3'; Online = $true; Enabled = $true; Work = $null }) })
        $p = @(Get-PipelineProblems $o (New-Supervisor) $script:Cfg)
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'agente-offline-Interno-a1'; $p[0].Urgent | Should -BeTrue
    }
    It 'un run in coda da piu di queueMinutes e una voce del riepilogo; sotto soglia no' {
        $o = New-Observation
        $o.Pipeline.Active = @(
            [pscustomobject]@{ Id = 910; Pipeline = 'build-ci'; Branch = 'develop'; State = 'inCoda'; Phase = $null; Start = $script:Now.AddMinutes(-($script:Cfg.queueMinutes + 5)); Url = 'https://ado/run/910' },
            [pscustomobject]@{ Id = 911; Pipeline = 'build-ci'; Branch = 'develop'; State = 'inCoda'; Phase = $null; Start = $script:Now.AddMinutes(-($script:Cfg.queueMinutes - 5)); Url = 'https://ado/run/911' })
        $p = @(Get-PipelineProblems $o (New-Supervisor) $script:Cfg)
        (Get-Keys $p) | Should -Be @('coda-910')
        $p[0].Urgent | Should -BeFalse
    }
    It 'la lettura che fallisce e un problema; un progetto che non risponde e un altro' {
        $o = New-Observation; $o.Pipeline = @{ Read = $false; Error = 'rete'; Active = @(); Orchestrators = @(); PoolAgents = @(); Failed = @(); Errors = @(); Reasons = @{} }
        (Get-PipelineProblems $o (New-Supervisor) $script:Cfg)[0].Key | Should -Be 'lettura-pipeline'
        $o = New-Observation; $o.Pipeline.Errors = @('Acme.AI: 500')
        (Get-PipelineProblems $o (New-Supervisor) $script:Cfg)[0].Key | Should -Be 'lettura-pipeline-progetti'
    }
    It 'Select-FallitiDaEsaminare tiene solo i falliti dei progetti della mappa, fuori da PR, rilasci e rami delle card' {
        $f = @((New-Run 1), (New-Run 2 -Type 'pr'), (New-Run 3 -Branch 'feature/x'), (New-Run 4 -Project 'Altro'), (New-Run 5 -Def 115), (New-Run 6 -Outcome 'canceled'), (New-Run 7 -Branch 'main'))
        @(Select-FailuresToExamine $f @('Acme.AI') @(115) | ForEach-Object Id) | Should -Be @(1, 7)
    }
}

Describe 'Controllo 6: la quota' {
    It 'nessuna pausa e riserva non raggiunta: niente' {
        $o = New-Observation
        $o.Quota.Dati = @{ sevenDay = @{ utilization = 0.1; resetsAt = $script:Now.AddDays(3).ToString('o') } }
        @(Get-QuotaProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'pausa in corso: una voce del riepilogo con l ora della ripresa' {
        $o = New-Observation; $o.Quota.Dati = @{ pauseUntil = $script:Now.AddHours(2).ToString('o') }
        $p = @(Get-QuotaProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'quota-pausa'; $p[0].Urgent | Should -BeFalse; $p[0].Text | Should -Match 'fermi per il limite di token fino al'
    }
    It 'pausa gia finita: niente' {
        $o = New-Observation; $o.Quota.Dati = @{ pauseUntil = $script:Now.AddMinutes(-1).ToString('o') }
        @(Get-QuotaProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'una pausa lunga (giorni) non e mai urgente: D51 non mette la quota fra gli urgenti' {
        $o = New-Observation; $o.Quota.Dati = @{ pauseUntil = $script:Now.AddDays(3).ToString('o') }
        (Get-QuotaProblems $o $script:Cfg)[0].Urgent | Should -BeFalse
    }
    It 'riserva settimanale raggiunta: una voce del riepilogo' {
        $o = New-Observation
        $o.Quota.Dati = @{ sevenDay = @{ utilization = ($script:TrueLimits.weeklyQuotaThreshold + 0.05); resetsAt = $script:Now.AddDays(2).ToString('o') } }
        $p = @(Get-QuotaProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'quota-riserva'; $p[0].Urgent | Should -BeFalse; $p[0].Text | Should -Match 'Riserva settimanale raggiunta'
    }
    It 'quota.json che non si legge e un problema' {
        $o = New-Observation; $o.Quota = @{ Read = $false; Error = 'bloccato'; Dati = @{} }
        (Get-QuotaProblems $o $script:Cfg)[0].Key | Should -Be 'lettura-quota'
    }
}

Describe 'Controllo 7: il PAT' {
    It 'scadenza lontana, log pulito: niente' {
        @(Get-PatProblems (New-Observation) $script:Cfg).Count | Should -Be 0
    }
    It 'scade entro patWarningDays: voce con il comando per rinnovarlo' {
        $o = New-Observation; $o.Pat.Expiry = $script:Now.AddDays($script:Cfg.patWarningDays - 1)
        $p = @(Get-PatProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'pat-scadenza'; $p[0].Urgent | Should -BeFalse
        $p[0].Action | Should -Be 'pwsh -NoProfile -File setup/Install-Attrezzi.ps1 -Pat'
        $p[0].Text | Should -Match 'scade il'
    }
    It 'appena oltre il preavviso: niente; gia scaduto: lo dice' {
        $o = New-Observation; $o.Pat.Expiry = $script:Now.AddDays($script:Cfg.patWarningDays + 1)
        @(Get-PatProblems $o $script:Cfg).Count | Should -Be 0
        $o.Pat.Expiry = $script:Now.AddDays(-1)
        (Get-PatProblems $o $script:Cfg)[0].Text | Should -Match 'e scaduto il'
    }
    It 'il log recente dice PAT scaduto o revocato: urgente con lo stesso comando' {
        $o = New-Observation
        $o.Log.Lines = @((Get-Line ($script:Now.AddMinutes(-2).ToLocalTime().ToString('HH:mm:ss')) 'ERRORE' 'giro fermato: Chiamata fallita: PAT scaduto o revocato: rilancia setup/Install-Attrezzi.ps1 -Pat'))
        $p = @(Get-PatProblems $o $script:Cfg)
        $p[0].Key | Should -Be 'pat-rifiutato'; $p[0].Urgent | Should -BeTrue
        $p[0].Action | Should -Be 'pwsh -NoProfile -File setup/Install-Attrezzi.ps1 -Pat'
    }
    It 'un 401 nel log recente conta; la stessa riga di ore fa (PAT gia rinnovato) no' {
        $o = New-Observation
        $o.Log.Lines = @((Get-Line ($script:Now.AddMinutes(-1).ToLocalTime().ToString('HH:mm:ss')) 'ERRORE' 'card 5: lettura non riuscita: Response status code does not indicate success: 401 (Unauthorized).'))
        (Get-Keys (Get-PatProblems $o $script:Cfg)) | Should -Contain 'pat-rifiutato'
        $o.Log.Lines = @((Get-Line ($script:Now.AddHours(-3).ToLocalTime().ToString('HH:mm:ss')) 'ERRORE' 'giro fermato: PAT scaduto o revocato'))
        @(Get-PatProblems $o $script:Cfg).Count | Should -Be 0
    }
    It 'anche una nostra lettura rifiutata (card o pipeline) e un PAT rifiutato' {
        $o = New-Observation; $o.Pipeline.Error = 'boh'; $o.Card = @{ Read = $false; Error = 'x - PAT scaduto o revocato: rilancia'; Lines = @(); StopsForHours = @{} }
        (Get-Keys (Get-PatProblems $o $script:Cfg)) | Should -Contain 'pat-rifiutato'
    }
    It 'pat-info.json che non si legge e un problema' {
        $o = New-Observation; $o.Pat = @{ Read = $false; Error = 'json rotto'; Expiry = $null }
        (Get-Keys (Get-PatProblems $o $script:Cfg)) | Should -Contain 'lettura-pat'
    }
}

Describe 'Get-SupervisorProblems' {
    It 'osservazione in ordine: nessun problema' {
        @(Get-SupervisorProblems (New-Observation) (New-Supervisor) $script:Cfg).Count | Should -Be 0
    }
    It 'un controllo che lancia non ferma gli altri: diventa un problema' {
        $o = New-Observation; $o.Quota = $null; $o.Dispatcher.Enabled = $false
        $k = Get-Keys (Get-SupervisorProblems $o (New-Supervisor) $script:Cfg)
        $k | Should -Contain 'controllo-quota'
        $k | Should -Contain 'smistatore-disabilitato'
    }
    It 'mette insieme i problemi di tutti i controlli' {
        $o = New-Observation
        $o.Dispatcher.LastCycle = $script:Now.AddHours(-1); $o.Pat.Expiry = $script:Now.AddDays(2); $o.Quota.Dati = @{ pauseUntil = $script:Now.AddHours(1).ToString('o') }
        (Get-Keys (Get-SupervisorProblems $o (New-Supervisor) $script:Cfg)) | Should -Be @('smistatore-fermo', 'quota-pausa', 'pat-scadenza')
    }
}

Describe 'Problemi aperti: apertura, aggiornamento, chiusura' {
    It 'un problema nuovo comincia adesso, senza ultimo avviso' {
        $p = New-Problem 'k' 'testo' 'azione' 'https://l'
        $a = Update-OpenProblems @{} @($p) $script:Now
        $a['k'].firstSeen | Should -Be $script:Now.ToString('o')
        $a['k'].lastNotice | Should -BeNullOrEmpty
        $a['k'].text | Should -Be 'testo'; $a['k'].urgent | Should -BeFalse
    }
    It 'uno gia aperto conserva primo visto, ultimo avviso e diagnosi, e aggiorna il resto' {
        $prima = @{ k = @{ firstSeen = $script:Now.AddHours(-9).ToString('o'); lastNotice = $script:Now.AddHours(-2).ToString('o'); diagnosi = 'causa x'; text = 'vecchio' } }
        $a = Update-OpenProblems $prima @(New-Problem 'k' 'nuovo' 'a') $script:Now
        (ConvertTo-DataUtc $a['k'].firstSeen) | Should -Be $script:Now.AddHours(-9)
        (ConvertTo-DataUtc $a['k'].lastNotice) | Should -Be $script:Now.AddHours(-2)
        $a['k'].diagnosi | Should -Be 'causa x'; $a['k'].text | Should -Be 'nuovo'
    }
    It 'un problema che non si vede si chiude solo dopo due assenze di fila; tornato, l assenza si azzera' {
        $a = Update-OpenProblems @{} @(New-Problem 'k' 't' 'a') $script:Now
        $a = Update-OpenProblems $a @() $script:Now.AddMinutes(5)
        $a.ContainsKey('k') | Should -BeTrue; $a['k'].absences | Should -Be 1
        $a = Update-OpenProblems $a @(New-Problem 'k' 't' 'a') $script:Now.AddMinutes(10)
        $a['k'].absences | Should -Be 0
        $a = Update-OpenProblems $a @() $script:Now.AddMinutes(15)
        $a = Update-OpenProblems $a @() $script:Now.AddMinutes(20)
        $a.ContainsKey('k') | Should -BeFalse
    }
    It 'un problema in assenza non si dice: ne urgenti ne riepilogo' {
        $s = New-Supervisor; $s.lastExecution = $script:Now.AddMinutes(-5).ToString('o')
        $a = Update-OpenProblems @{} @(New-Problem 'u' 't' 'a' -Urgent $true) $script:Now.AddHours(-1)
        $s.problems = Update-OpenProblems $a @() $script:Now
        @((Get-NoticePlan -Supervisor $s -Now $script:Now -Config $script:Cfg).Urgent).Count | Should -Be 0
    }
    It 'una sezione che non si e letta non chiude i suoi problemi e non li aggiorna' {
        $a = Update-OpenProblems @{} @((New-Problem 'approvazione-9' 't' 'a' -Urgent $true), (New-Problem 'agente-offline-P-a1' 't' 'a'), (New-Problem 'pat-scadenza' 't' 'a')) $script:Now
        foreach ($i in 1..4) { $a = Update-OpenProblems $a @() $script:Now.AddMinutes(5 * $i) -SectionsNotRead @('pipeline', 'agenti') }
        $a.ContainsKey('approvazione-9') | Should -BeTrue; $a['approvazione-9'].absences | Should -Be 0
        $a.ContainsKey('agente-offline-P-a1') | Should -BeTrue
        $a.ContainsKey('pat-scadenza') | Should -BeFalse
    }
    It 'Get-SezioniNonLette: card, pipeline (anche con un progetto che non risponde) e agenti' {
        $o = New-Observation
        @(Get-UnreadSections $o).Count | Should -Be 0
        $o.Card.Read = $false; (Get-UnreadSections $o) | Should -Contain 'card'
        $o = New-Observation; $o.Pipeline.Errors = @('P: 500'); (Get-UnreadSections $o) | Should -Contain 'pipeline'
        $o = New-Observation; $o.Pipeline.ReadAgents = $false; $s = @(Get-UnreadSections $o); $s | Should -Contain 'agenti'; $s | Should -Not -Contain 'pipeline'
    }
    It 'Get-SezioneDelProblema assegna le chiavi alla sezione che le genera' {
        Get-ProblemSection 'card-9-sblocca' | Should -Be 'card'
        Get-ProblemSection 'run-fallito-3' | Should -Be 'pipeline'
        Get-ProblemSection 'agente-offline-P-a' | Should -Be 'agenti'
        Get-ProblemSection 'vista-giu' | Should -BeNullOrEmpty
    }
    It 'un problema sparito per due giri si chiude, senza messaggi (sparisce e basta)' {
        $prima = @{ k = @{ firstSeen = $script:Now.ToString('o'); lastNotice = $null; text = 't' }; h = @{ firstSeen = $script:Now.ToString('o'); lastNotice = $null; text = 't' } }
        $a = Update-OpenProblems $prima @(New-Problem 'h' 't' 'a') $script:Now
        $a.ContainsKey('k') | Should -BeTrue
        $a = Update-OpenProblems $a @(New-Problem 'h' 't' 'a') $script:Now
        @($a.Keys) | Should -Be @('h')
        $s = New-Supervisor; $s.problems = $a
        (Get-NoticePlan -Supervisor $s -Now $script:Now -Config $script:Cfg).Urgent.Count | Should -Be 0
    }
}

Describe 'Avvisi urgenti: subito, poi ogni urgentReminderHours' {
    BeforeEach {
        $script:S = New-Supervisor
        $script:S.lastExecution = $script:Now.AddMinutes(-5).ToString('o')
        $script:S.problems = Update-OpenProblems @{} @(New-Problem 'u1' 'Smistatore fermo' 'riavvialo' 'https://l' -Urgent $true) $script:Now.AddHours(-10)
    }
    It 'appena compare: un messaggio; una volta mandato non si ripete al giro dopo' {
        $p = Get-NoticePlan -Supervisor $script:S -Now $script:Now -Config $script:Cfg
        @($p.Urgent).Count | Should -Be 1
        $p.Urgent[0].Remembered | Should -BeFalse
        Register-SentNotices -Supervisor $script:S -Keys @('u1') -Now $script:Now
        $script:S.problems = Update-OpenProblems $script:S.problems @(New-Problem 'u1' 'Smistatore fermo' 'riavvialo' 'https://l' -Urgent $true) $script:Now.AddMinutes(5)
        @((Get-NoticePlan -Supervisor $script:S -Now $script:Now.AddMinutes(5) -Config $script:Cfg).Urgent).Count | Should -Be 0
    }
    It 'ancora aperto dopo urgentReminderHours: si ricorda, dicendo da quanto' {
        Register-SentNotices -Supervisor $script:S -Keys @('u1') -Now $script:Now
        $dopo = $script:Now.AddHours($script:Cfg.urgentReminderHours - 0.1)
        @((Get-NoticePlan -Supervisor $script:S -Now $dopo -Config $script:Cfg).Urgent).Count | Should -Be 0
        $dopo = $script:Now.AddHours($script:Cfg.urgentReminderHours + 0.1)
        $u = @((Get-NoticePlan -Supervisor $script:S -Now $dopo -Config $script:Cfg).Urgent)
        $u.Count | Should -Be 1
        $u[0].Remembered | Should -BeTrue
        $u[0].Hold | Should -Match '^da \d+ ore$'
    }
    It 'gli urgenti non finiscono nel riepilogo' {
        $p = Get-NoticePlan -Supervisor $script:S -Now (New-Time 23 9 0) -Config $script:Cfg
        @($p.Summary).Count | Should -Be 0
    }
}

Describe 'Il riepilogo: orari, feriali, voci nuove e ricordi' {
    BeforeEach {
        $script:S = New-Supervisor
        $script:S.lastExecution = (New-Time 23 7 0).ToString('o')   # ultima esecuzione dopo l'avvio del PC
        $script:Startup = (New-Time 23 6 0)
        $script:AreaEntry = New-Problem 'r1' 'Card #1 ferma' 'guardala' 'https://l/1'
    }
    It 'prima dell orario: niente' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 8 0)
        $p = Get-NormalPlan (New-Time 23 8 29) $script:Startup
        $p.SendSummary | Should -BeFalse
        $p.Pending | Should -Be 1
    }
    It 'alla prima esecuzione dopo le 8:30 di un feriale: parte, una volta sola per quella fascia' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 8 0)
        $now = New-Time 23 8 35
        $p = Get-NormalPlan $now $script:Startup
        $p.SendSummary | Should -BeTrue
        @($p.Summary).Count | Should -Be 1
        $p.Bands | Should -Be @('2026-11-23 08:30')
        Register-SentNotices -Supervisor $script:S -Keys @('r1') -Bands $p.Bands -Now $now
        $p2 = Get-NormalPlan (New-Time 23 9 0) $script:Startup
        $p2.SendSummary | Should -BeFalse
        # alle 14:00 un altra fascia, ma la voce e gia stata detta oggi: non c'e niente da ricordare
        $p3 = Get-NormalPlan (New-Time 23 14 5) $script:Startup
        $p3.Bands | Should -Be @('2026-11-23 14:00')
        $p3.SendSummary | Should -BeFalse
    }
    It 'una voce gia segnalata ieri si ricorda una volta al giorno, con da quanto tempo aspetta' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 20 8 0)
        Register-SentNotices -Supervisor $script:S -Keys @('r1') -Now (New-Time 20 9 0)
        $script:S.problems = Update-OpenProblems $script:S.problems @($script:AreaEntry) (New-Time 23 8 0)
        $p = Get-NormalPlan (New-Time 23 8 35) $script:Startup
        $p.SendSummary | Should -BeTrue
        $p.Summary[0].Remembered | Should -BeTrue
        $p.Summary[0].Hold | Should -Be 'da 3 giorni'
    }
    It 'riepilogo vuoto: non parte, ma la fascia si consuma (una voce che arriva alle 9 aspetta le 14)' {
        $now = New-Time 23 8 35
        $p = Get-NormalPlan $now $script:Startup
        $p.SendSummary | Should -BeFalse
        $p.Bands | Should -Be @('2026-11-23 08:30')
        Register-SentNotices -Supervisor $script:S -Keys @() -Bands $p.Bands -Now $now
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 9 0)
        (Get-NormalPlan (New-Time 23 9 5) $script:Startup).SendSummary | Should -BeFalse
        (Get-NormalPlan (New-Time 23 14 5) $script:Startup).SendSummary | Should -BeTrue
    }
    It 'dopo le 14:00 con tutte e due le fasce arretrate: un messaggio solo, e le fasce si consumano tutte e due' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 8 0)
        $p = Get-NormalPlan (New-Time 23 15 0) $script:Startup
        $p.SendSummary | Should -BeTrue
        @($p.Summary).Count | Should -Be 1
        $p.Bands | Should -Be @('2026-11-23 08:30', '2026-11-23 14:00')
    }
    It 'sabato e domenica: nessuna fascia, nessun riepilogo' {
        foreach ($g in 28, 29) {
            $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time $g 7 0)
            $p = Get-NormalPlan (New-Time $g 15 0) (New-Time $g 6 0)
            $p.SendSummary | Should -BeFalse
            @($p.Bands).Count | Should -Be 0
        }
    }
    It 'PC appena acceso (ultima esecuzione prima dell avvio): il riepilogo parte subito, anche fuori orario e nel weekend' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 28 7 0)
        $script:S.lastExecution = (New-Time 27 17 0).ToString('o')
        $p = Get-NoticePlan -Supervisor $script:S -Now (New-Time 28 7 30) -Config $script:Cfg -PcStartup (New-Time 28 7 25)
        $p.PcJustTurnedOn | Should -BeTrue
        $p.SendSummary | Should -BeTrue
        @($p.Bands).Count | Should -Be 0
    }
    It 'PC appena acceso: solo le voci non ancora avvisate oggi (nuove o da ricordare), non quelle gia dette oggi' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 8 0)
        Register-SentNotices -Supervisor $script:S -Keys @('r1') -Now (New-Time 23 8 30)
        $script:S.lastExecution = (New-Time 22 18 0).ToString('o')
        $p = Get-NoticePlan -Supervisor $script:S -Now (New-Time 23 9 0) -Config $script:Cfg -PcStartup (New-Time 23 8 55)
        @($p.Summary).Count | Should -Be 0
        $p.SendSummary | Should -BeFalse
    }
    It 'PC appena acceso con niente in sospeso: nessun messaggio' {
        $script:S.lastExecution = (New-Time 22 18 0).ToString('o')
        (Get-NoticePlan -Supervisor $script:S -Now (New-Time 28 9 0) -Config $script:Cfg -PcStartup (New-Time 28 8 55)).SendSummary | Should -BeFalse
    }
    It 'PC acceso da prima dell ultima esecuzione: non e appena acceso' {
        $script:S.lastExecution = (New-Time 28 8 55).ToString('o')
        $p = Get-NoticePlan -Supervisor $script:S -Now (New-Time 28 9 0) -Config $script:Cfg -PcStartup (New-Time 28 3 0)
        $p.PcJustTurnedOn | Should -BeFalse
    }
    It 'prima esecuzione in assoluto (nessuna ultima esecuzione) dopo un avvio noto: conta come appena acceso' {
        $script:S.lastExecution = $null
        (Get-NoticePlan -Supervisor $script:S -Now (New-Time 23 7 0) -Config $script:Cfg -PcStartup (New-Time 23 6 0)).PcJustTurnedOn | Should -BeTrue
    }
    It 'Register-AvvisiMandati segna le voci e tiene solo le ultime fasce' {
        $script:S.problems = Update-OpenProblems @{} @($script:AreaEntry) (New-Time 23 8 0)
        Register-SentNotices -Supervisor $script:S -Keys @('r1') -Bands @(1..30 | ForEach-Object { "f$_" }) -Now (New-Time 23 9 0)
        (ConvertTo-DataUtc $script:S.problems['r1'].lastNotice) | Should -Be (New-Time 23 9 0)
        @($script:S.summaries).Count | Should -Be 20
        $script:S.summaries[-1] | Should -Be 'f30'
    }
}

Describe 'supervisore.json' {
    It 'un file che manca e uno stato vuoto con i campi attesi' {
        $s = Get-SupervisorState -Path (Join-Path $TestDrive 'non-c-e.json')
        $s.problems.Count | Should -Be 0
        @($s.remedies.dashboardRestarts).Count | Should -Be 0
        $s.remedies.retried.Count | Should -Be 0
        $s.lastExecution | Should -BeNullOrEmpty
    }
    It 'si salva e si rilegge uguale, con le date che restano date' {
        $f = Join-Path $TestDrive 'sup.json'
        $s = Get-SupervisorState -Path $f
        $s.problems = Update-OpenProblems @{} @(New-Problem 'k' 'testo' 'azione' 'https://l' -Urgent $true -FromDiagnosis $true) $script:Now
        $s.remedies.dashboardRestarts = @($script:Now.ToString('o'))
        $s.remedies.retried['501'] = @{ when = $script:Now.ToString('o'); fresh = 600 }
        $s.lastExecution = $script:Now.ToString('o')
        Save-SupervisorState -State $s -Path $f
        $r = Get-SupervisorState -Path $f
        $r.problems['k'].urgent | Should -BeTrue
        $r.problems['k'].fromDiagnosis | Should -BeTrue
        $r.problems['k'].diagnosi | Should -Be ''
        (ConvertTo-DataUtc $r.problems['k'].firstSeen) | Should -Be $script:Now
        $r.remedies.retried['501'].fresh | Should -Be 600
        (ConvertTo-DataUtc $r.lastExecution) | Should -Be $script:Now
    }
    It 'un file vecchio senza alcuni campi si completa' {
        $f = Join-Path $TestDrive 'vecchio.json'
        '{ "problems": {} }' | Set-Content $f
        $s = Get-SupervisorState -Path $f
        $s.Contains('firme') | Should -BeTrue
        $s.Contains('summaries') | Should -BeTrue
        $s.remedies.Contains('retried') | Should -BeTrue
    }
}

Describe 'src/Supervisore.ps1' {
    It 'si legge senza errori di sintassi' {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../src/Supervisore.ps1'), [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
    }
}

Describe 'PC appena acceso dopo una sospensione' {
    BeforeEach {
        $script:S = New-Supervisor
        $script:S.problems = Update-OpenProblems @{} @(New-Problem 'r1' 'Card #1 ferma' 'guardala' 'https://l/1') (New-Time 23 8 0)
    }
    It 'l ultima esecuzione piu vecchia di tre intervalli: il riepilogo parte, anche se l avvio del PC e di giorni fa' {
        $now = New-Time 28 12 0
        $script:S.lastExecution = $now.AddMinutes(-(3 * $script:Cfg.intervalMinutes + 1)).ToString('o')
        $p = Get-NoticePlan -Supervisor $script:S -Now $now -Config $script:Cfg -PcStartup (New-Time 25 8 0)
        $p.PcJustTurnedOn | Should -BeTrue
        $p.SendSummary | Should -BeTrue
    }
    It 'fino a tre intervalli e un giro normale: niente' {
        $now = New-Time 28 12 0
        $script:S.lastExecution = $now.AddMinutes(-(3 * $script:Cfg.intervalMinutes - 1)).ToString('o')
        (Get-NoticePlan -Supervisor $script:S -Now $now -Config $script:Cfg -PcStartup (New-Time 25 8 0)).PcJustTurnedOn | Should -BeFalse
    }
}

Describe 'La diagnosi con il modello: quando si lancia' {
    BeforeEach {
        $script:S = New-Supervisor
        $script:S.problems = Update-OpenProblems @{} @(
            (New-Problem 'errore-card-9' 'Card 9 saltata' 'guarda' 'https://l/9' -FromDiagnosis $true),
            (New-Problem 'ferma-20' 'Card 20 ferma' 'guarda' 'https://l/20' -FromDiagnosis $true),
            (New-Problem 'card-1-sblocca' 'Card 1 on-hold' 'sblocca' 'https://l/1')) $script:Now
    }
    It 'sceglie un problema da diagnosi senza diagnosi, uno solo, nell ordine delle chiavi' {
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg | Should -Be 'errore-card-9'
    }
    It 'mai per un problema che non e da diagnosi' {
        $s = New-Supervisor; $s.problems = Update-OpenProblems @{} @(New-Problem 'k' 't' 'a') $script:Now
        Get-DiagnosisToLaunch -Supervisor $s -Now $script:Now -Config $script:Cfg | Should -BeNullOrEmpty
    }
    It 'una volta sola per problema: con la diagnosi gia scritta (anche non riuscita) passa al successivo' {
        $script:S.problems['errore-card-9']['diagnosi'] = 'diagnosi non riuscita'
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg | Should -Be 'ferma-20'
        $script:S.problems['ferma-20']['diagnosi'] = 'causa x'
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg | Should -BeNullOrEmpty
    }
    It 'al piu una sessione di diagnosi in corso per volta' {
        Register-LaunchedDiagnosis -Supervisor $script:S -Key 'errore-card-9' -Session ([pscustomobject]@{ Id = 's1'; Pid = 1; Startup = 'x'; Folder = 'c' }) -Now $script:Now
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg | Should -BeNullOrEmpty
        $script:S.diagnosisSessions.Count | Should -Be 1
        $script:S.diagnosisSessions[0].key | Should -Be 'errore-card-9'
    }
    It 'mai con le sessioni dello smistatore gia al limite' {
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg -ActiveSessions 3 -SessionsLimit 3 | Should -BeNullOrEmpty
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg -ActiveSessions 2 -SessionsLimit 3 | Should -Be 'errore-card-9'
    }
    It 'mai con la quota che blocca' {
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $script:Cfg -BlockedQuota $true | Should -BeNullOrEmpty
    }
    It 'al piu diagnosesPerDay al giorno, il contatore riparte il giorno dopo' {
        $cfg = [pscustomobject]@{ diagnosesPerDay = 2 }
        foreach ($i in 1, 2) {
            Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now -Config $cfg | Should -Not -BeNullOrEmpty
            Register-LaunchedDiagnosis -Supervisor $script:S -Key "k$i" -Session ([pscustomobject]@{ Id = "s$i"; Pid = 1; Startup = 'x'; Folder = 'c' }) -Now $script:Now
            $script:S.diagnosisSessions = @()
        }
        $script:S.dayDiagnosis.n | Should -Be 2
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now.AddHours(1) -Config $cfg | Should -BeNullOrEmpty
        Get-DiagnosisToLaunch -Supervisor $script:S -Now $script:Now.AddDays(1) -Config $cfg | Should -Not -BeNullOrEmpty
        Register-LaunchedDiagnosis -Supervisor $script:S -Key 'k3' -Session ([pscustomobject]@{ Id = 's3'; Pid = 1; Startup = 'x'; Folder = 'c' }) -Now $script:Now.AddDays(1)
        $script:S.dayDiagnosis.n | Should -Be 1
    }
    It 'il tetto del giorno sta in supervisore.json: si salva e si rilegge' {
        $f = Join-Path $TestDrive 'diag.json'
        Register-LaunchedDiagnosis -Supervisor $script:S -Key 'errore-card-9' -Session ([pscustomobject]@{ Id = 's1'; Pid = 7; Startup = '2026-11-23T09:00:00Z'; Folder = 'c' }) -Now $script:Now
        Save-SupervisorState -State $script:S -Path $f
        $r = Get-SupervisorState -Path $f
        $r.dayDiagnosis.n | Should -Be 1
        $r.diagnosisSessions[0].id | Should -Be 's1'
        $r.diagnosisSessions[0].pid | Should -Be 7
    }
}

Describe 'La diagnosi con il modello: l esito' {
    BeforeAll {
        function New-DiagOutcome($Finished = $true, $Outcome = 'diagnosi', $Text = 'Causa: x. Prova: f riga 1. Azione: y.', $Failure = $false, $Last = $null) {
            [pscustomobject]@{ Finished = $Finished; Error = $Failure; Outcome = $Outcome; Text = $Text; LastEvent = $Last }
        }
        # la fase come la calcola lo smistatore (Get-FaseSessione), con il processo vivo o no
        function Get-DiagPhase($Outcome, [bool]$Alive) {
            $cfg = [pscustomobject]@{ Limits = [pscustomobject]@{ silenceMinutes = 45 } }
            $sess = @{ pid = 1; startup = 'x'; start = $script:Now.AddMinutes(-10).ToString('o') }
            Get-SessionPhase $cfg $sess $Outcome ({ param($p, $a) $Alive }.GetNewClosure()) $script:Now
        }
        function Get-Outcome($Outcome, [bool]$Alive = $false) { ConvertTo-DiagnosisOutcome -Phase (Get-DiagPhase $Outcome $Alive) -Outcome $Outcome }
    }
    It 'finita con ESITO=diagnosi: il testo senza la riga ESITO' {
        $r = Get-Outcome (New-DiagOutcome -Text "Causa: la proprieta result manca.`nAzione: correggi Smistatore.ps1.`nESITO=diagnosi")
        $r.State | Should -Be 'finita'
        $r.Text | Should -Match 'proprieta result manca'
        $r.Text | Should -Not -Match 'ESITO'
    }
    It 'il testo passa dalle regole di Telegram: niente codice recintato ne tag, tagliato' {
        $r = Get-Outcome (New-DiagOutcome -Text ("Causa <b>x</b>:`n" + '```' + "`nSecret-Code`n" + '```' + "`n" + ('y' * 2000) + "`nESITO=diagnosi"))
        $r.Text | Should -Not -Match 'Secret-Code'
        $r.Text | Should -Not -Match '<b>'
        $r.Text.Length | Should -BeLessOrEqual 600
    }
    It 'finita senza ESITO=diagnosi, con un altro esito o con errore: diagnosi non riuscita' {
        foreach ($e in (New-DiagOutcome -Outcome $null), (New-DiagOutcome -Outcome 'altro'), (New-DiagOutcome -Failure $true)) {
            $r = Get-Outcome $e
            $r.State | Should -Be 'fallita'; $r.Text | Should -Be 'diagnosi non riuscita'
        }
    }
    It 'esito con ESITO=diagnosi ma testo vuoto: non riuscita' {
        (Get-Outcome (New-DiagOutcome -Text 'ESITO=diagnosi')).State | Should -Be 'fallita'
    }
    It 'processo sparito senza risultato: non riuscita' {
        (Get-Outcome (New-DiagOutcome -Finished $false)).State | Should -Be 'fallita'
        (Get-Outcome $null).State | Should -Be 'fallita'
    }
    It 'viva e con eventi recenti: si aspetta' {
        (Get-Outcome (New-DiagOutcome -Finished $false -Outcome $null -Text $null -Last $script:Now.AddMinutes(-3)) $true).State | Should -Be 'inCorso'
        (Get-Outcome $null $true).State | Should -Be 'inCorso'
    }
    It 'viva ma in silenzio oltre silenceMinutes: non riuscita, e la fase dice che e viva (va fermata)' {
        $e = New-DiagOutcome -Finished $false -Outcome $null -Text $null -Last $script:Now.AddMinutes(-46)
        $f = Get-DiagPhase $e $true
        $f.Phase | Should -Be 'senzaRisultato'; $f.Cause | Should -Be 'silenzio'; $f.Alive | Should -BeTrue
        (ConvertTo-DiagnosisOutcome -Phase $f -Outcome $e).Text | Should -Be 'diagnosi non riuscita'
    }
    It 'un result senza riga ESITO con il processo ancora vivo e una pausa, non la fine' {
        (Get-Outcome (New-DiagOutcome -Outcome $null -Last $script:Now.AddMinutes(-1)) $true).State | Should -Be 'inCorso'
    }
}

Describe 'La diagnosi con il modello: nel problema e nel riepilogo' {
    BeforeEach {
        $script:S = New-Supervisor
        $script:S.lastExecution = (New-Time 23 8 30).ToString('o')
        $script:S.problems = Update-OpenProblems @{} @(New-Problem 'errore-card-9' 'Card 9 saltata' 'guarda' 'https://l/9' -FromDiagnosis $true) (New-Time 23 8 0)
        Register-LaunchedDiagnosis -Supervisor $script:S -Key 'errore-card-9' -Session ([pscustomobject]@{ Id = 's1'; Pid = 1; Startup = 'x'; Folder = 'c' }) -Now (New-Time 23 8 10)
        $script:Sess = $script:S.diagnosisSessions[0]
    }
    It 'la diagnosi va nel problema, la sessione esce dall elenco' {
        Complete-Diagnosis -Supervisor $script:S -Session $script:Sess -Text 'Causa: x' | Should -BeTrue
        $script:S.problems['errore-card-9'].diagnosi | Should -Be 'Causa: x'
        @($script:S.diagnosisSessions).Count | Should -Be 0
    }
    It 'il problema chiuso prima della fine: il risultato si scarta, la sessione esce dall elenco' {
        $script:S.problems = Update-OpenProblems $script:S.problems @() (New-Time 23 8 20)
        $script:S.problems = Update-OpenProblems $script:S.problems @() (New-Time 23 8 25)
        Complete-Diagnosis -Supervisor $script:S -Session $script:Sess -Text 'Causa: x' | Should -BeFalse
        $script:S.problems.Count | Should -Be 0
        @($script:S.diagnosisSessions).Count | Should -Be 0
        # e se lo stesso problema si riapre e un altro, senza la diagnosi vecchia
        $script:S.problems = Update-OpenProblems $script:S.problems @(New-Problem 'errore-card-9' 't' 'a' -FromDiagnosis $true) (New-Time 23 9 0)
        $script:S.problems['errore-card-9'].diagnosi | Should -Be ''
    }
    It 'un problema che resta aperto conserva la diagnosi quando si aggiorna' {
        [void](Complete-Diagnosis -Supervisor $script:S -Session $script:Sess -Text 'Causa: x')
        $script:S.problems = Update-OpenProblems $script:S.problems @(New-Problem 'errore-card-9' 'Card 9 saltata di nuovo' 'guarda' 'https://l/9' -FromDiagnosis $true) (New-Time 23 8 40)
        $script:S.problems['errore-card-9'].diagnosi | Should -Be 'Causa: x'
    }
    It 'la diagnosi sta sotto la voce del riepilogo, e arriva alla prossima fascia anche se la voce era gia stata detta' {
        Register-SentNotices -Supervisor $script:S -Keys @('errore-card-9') -Now (New-Time 23 8 35)
        [void](Complete-Diagnosis -Supervisor $script:S -Session $script:Sess -Text 'Causa: x. Azione: y.')
        $p = Get-NormalPlan (New-Time 23 14 5) (New-Time 23 6 0)
        $p.SendSummary | Should -BeTrue
        $p.Summary[0].Diagnosis | Should -Be 'Causa: x. Azione: y.'
        $t = Format-TelegramSummary -Entries $p.Summary -Now (New-Time 23 14 5)
        # il testo della diagnosi ha il suo messaggio nel topic Diagnosi: qui solo il rimando
        $t | Should -Match "(?m)^1\. Card 9 saltata.*\n→ .*\ndiagnosi nel topic Diagnosi$"
        $t | Should -Not -Match 'Causa: x'
    }
    It 'la diagnosi si ricorda una volta al giorno come le altre voci' {
        [void](Complete-Diagnosis -Supervisor $script:S -Session $script:Sess -Text 'Causa: x')
        Register-SentNotices -Supervisor $script:S -Keys @('errore-card-9') -Now (New-Time 23 8 35)
        (Get-NormalPlan (New-Time 23 14 5) (New-Time 23 6 0)).SendSummary | Should -BeFalse
        (Get-NormalPlan (New-Time 24 8 35) (New-Time 24 6 0)).Summary[0].Diagnosis | Should -Be 'Causa: x'
    }
}

Describe 'Esecuzioni del supervisore e quota delle sessioni' {
    It 'Add-EsecuzioneSupervisore tiene solo l ultima ora' {
        $s = New-Supervisor
        foreach ($m in 90, 70, 30, 10) { $s.runs = @($s.runs) + $script:Now.AddMinutes(-$m).ToString('o') }
        Add-SupervisorExecution -Supervisor $s -Now $script:Now
        @($s.runs).Count | Should -Be 3
        (ConvertTo-DataUtc $s.runs[-1]) | Should -Be $script:Now
    }
    It 'Update-QuotaDaEsito: una sessione finita sul limite scrive la pausa nella quota (la quota e una sola)' {
        $f = Join-Path $TestDrive 'quota.json'
        $reset = $script:Now.AddHours(3)
        $outcome = [pscustomobject]@{ Quota = @{ five_hour = @{ Utilization = 1.0; ResetsAt = $reset } }; Limit = @{ Window = 'five_hour'; Reset = $reset } }
        Update-QuotaFromOutcome -Outcome $outcome -Now $script:Now -Limit $outcome.Limit -Margin 5 -Path $f
        $q = Get-Quota -Path $f
        (ConvertTo-DataUtc $q.pauseUntil) | Should -Be $reset.AddMinutes(5)
        $q.pauseWindow | Should -Be 'five_hour'
        # e il cancello dello smistatore la vede
        $o = New-Observation; $o.Quota.Dati = $q
        (Get-QuotaProblems $o $script:Cfg)[0].Key | Should -Be 'quota-pausa'
    }
}

Describe 'La diagnosi con il modello: sola lettura, conservazione, eventi' {
    It 'Compare-ImprontaDiagnosi: git sempre; stato.json e quota.json solo se nessun giro dello smistatore e passato in mezzo' {
        $p = @{ state = 'a'; quota = 'b'; head = 'h1'; gitState = '' }
        @(Compare-DiagnosisFingerprint $p $p $false).Count | Should -Be 0
        (Compare-DiagnosisFingerprint $p @{ state = 'x'; quota = 'b'; head = 'h1'; gitState = '' } $false) | Should -Be @('stato.json')
        (Compare-DiagnosisFingerprint $p @{ state = 'a'; quota = 'y'; head = 'h1'; gitState = '' } $false) | Should -Be @('quota.json')
        @(Compare-DiagnosisFingerprint $p @{ state = 'x'; quota = 'y'; head = 'h1'; gitState = '' } $true).Count | Should -Be 0
        @(Compare-DiagnosisFingerprint $p @{ state = 'a'; quota = 'b'; head = 'h2'; gitState = '' } $true).Count | Should -Be 1
        @(Compare-DiagnosisFingerprint $p @{ state = 'a'; quota = 'b'; head = 'h1'; gitState = ' M src/x.ps1' } $true).Count | Should -Be 1
        @(Compare-DiagnosisFingerprint $null $p $false).Count | Should -Be 0
    }
    It 'una diagnosi si conserva 24 ore dopo la chiusura del problema: se riappare non se ne lancia un altra' {
        $s = New-Supervisor
        $s.problems = Update-OpenProblems @{} @(New-Problem 'errore-card-9' 't' 'a' -FromDiagnosis $true) $script:Now.AddHours(-3)
        $s.problems['errore-card-9']['diagnosi'] = 'Causa: x'
        $prima = $s.problems
        $s.problems = @{}
        Sync-KeptDiagnosis -Supervisor $s -Prima $prima -Now $script:Now
        $s.keptDiagnoses.ContainsKey('errore-card-9') | Should -BeTrue
        # il giorno dopo (meno di 24 ore): riappare e riprende la diagnosi
        $s.problems = Update-OpenProblems @{} @(New-Problem 'errore-card-9' 't' 'a' -FromDiagnosis $true) $script:Now.AddHours(10)
        Sync-KeptDiagnosis -Supervisor $s -Prima @{} -Now $script:Now.AddHours(10)
        $s.problems['errore-card-9'].diagnosi | Should -Be 'Causa: x'
        Get-DiagnosisToLaunch -Supervisor $s -Now $script:Now.AddHours(10) -Config $script:Cfg | Should -BeNullOrEmpty
        # dopo 24 ore si butta
        $s.problems = @{}
        Sync-KeptDiagnosis -Supervisor $s -Prima @{} -Now $script:Now.AddHours(30)
        $s.keptDiagnoses.Count | Should -Be 0
    }
    It 'un evento entra subito fra i problemi aperti e resta fra quelli di ogni giro per 24 ore' {
        $s = New-Supervisor
        Add-SupervisorEvent -Supervisor $s -Problem (New-Problem 'diagnosi-ha-scritto-s1' 'La diagnosi ha scritto: stato.json.' 'guarda' '' -Urgent $true) -Now $script:Now
        $s.problems['diagnosi-ha-scritto-s1'].urgent | Should -BeTrue
        (Get-Keys (Get-EventsProblems -Supervisor $s -Now $script:Now.AddHours(5))) | Should -Be @('diagnosi-ha-scritto-s1')
        @(Get-EventsProblems -Supervisor $s -Now $script:Now.AddHours(25)).Count | Should -Be 0
        @($s.events).Count | Should -Be 0
    }
}

Describe 'I rilasci in attesa: una voce sola per area (D51)' {
    BeforeAll {
        function New-ReleaseLine($Id, [string]$Area, $DaysAgo = 1) {
            $r = New-CardLine $Id @{ Activity = 'rilascia'; Stops = $false; Text = 'unita in develop' }
            $r | Add-Member Area $Area
            $r | Add-Member InStateSince $(if ($null -ne $DaysAgo) { $script:Now.AddDays(-$DaysAgo) } else { $null }) -Force
            $r
        }
        $script:AreaA = 'DevOps.Agents\AI\Stime'; $script:AreaB = 'DevOps.Agents\Workflow\Forms'
        function Get-Releases($Lines, $Config = $script:Cfg) { $o = New-Observation; $o.Card.Lines = @($Lines); @(Get-CardProblems $o $Config) }
    }
    It 'le card da rilasciare non sono una voce ciascuna: una voce rilasci, non urgente, con una riga per area' {
        $p = @(Get-Releases @((New-ReleaseLine 1 $script:AreaA 2), (New-ReleaseLine 2 $script:AreaA 3), (New-ReleaseLine 3 $script:AreaB 1)))
        $p.Count | Should -Be 1
        $p[0].Key | Should -Be 'rilasci'; $p[0].Urgent | Should -BeFalse; $p[0].FromDiagnosis | Should -BeFalse
        $p[0].Text | Should -Match 'Rilasci in attesa: 3 card in 2 aree'
        @($p[0].Lines).Count | Should -Be 2
        ($p[0].Lines -join "`n") | Should -Match 'Stime: 2 card \(#1, #2\), la piu vecchia aspetta da 3 giorni'
        ($p[0].Lines -join "`n") | Should -Match 'Forms: 1 card \(#3\), la piu vecchia aspetta da 1 giorno'
        @($p[0].Elements | Sort-Object) | Should -Be @('1', '2', '3')
    }
    It 'D52: una funzionalita e una voce sola, con il numero delle sue card, accanto alle card isolate della stessa area' {
        $lines = @(1..4 | ForEach-Object { New-ReleaseLine (20 + $_) $script:AreaA 2 }) + @(New-ReleaseLine 5 $script:AreaA 1)
        foreach ($r in $lines[0..3]) { $r | Add-Member FeatureGroup ([pscustomobject]@{ Feature = 7; Title = 'Esportare in PDF' }); $r | Add-Member UrlFeature 'https://ado/board/_workitems/edit/7' }
        $p = @(Get-Releases $lines)
        $p.Count | Should -Be 1
        # il testo conta le card vere (4 + 1) e dice le voci
        $p[0].Text | Should -Match 'Rilasci in attesa: 5 card in 1 area \(2 voci\)'
        $p[0].Lines[0] | Should -Match 'Stime: 2 card \(#5, funzionalita #7 \(4 card\)\), la piu vecchia aspetta da 2 giorni'
        @($p[0].Elements | Sort-Object) | Should -Be @('5', 'f7')
        $g = @($p[0].Groups)[0]
        @($g.Card).Count | Should -Be 2
        ($g.Card | Where-Object Id -eq 7).Title | Should -Match 'Esportare in PDF \(4 card\)'
        # il link di una funzionalita e quello della Feature, non quello di una sua card
        ($g.Card | Where-Object Id -eq 7).Url | Should -Be 'https://ado/board/_workitems/edit/7'
        ($g.Card | Where-Object Id -eq 5).Url | Should -Be 'https://ado/board/_workitems/edit/5'
    }
    It 'D52: senza il link della Feature la voce di una funzionalita non ripiega sul link di una card' {
        $lines = @(1..2 | ForEach-Object { New-ReleaseLine $_ $script:AreaA 1 })
        foreach ($r in $lines) { $r | Add-Member FeatureGroup ([pscustomobject]@{ Feature = 7; Title = 'F' }) }
        $g = @((@(Get-Releases $lines))[0].Groups)[0]
        ($g.Card | Where-Object Id -eq 7).Url | Should -BeNullOrEmpty
    }
    It 'D52: le card di una funzionalita contano una volta sola per la soglia di area' {
        $lines = @(1..5 | ForEach-Object { New-ReleaseLine $_ $script:AreaA 1 })
        foreach ($r in $lines) { $r | Add-Member FeatureGroup ([pscustomobject]@{ Feature = 7; Title = 'Esportare in PDF' }) }
        $p = @(Get-Releases $lines)
        $p[0].Lines[0] | Should -Not -Match 'OLTRE SOGLIA'
        $p[0].Text | Should -Match 'Rilasci in attesa: 5 card in 1 area \(1 voce\)'
        $p[0].Lines[0] | Should -Match 'Stime: 1 card \(funzionalita #7 \(5 card\)\)'
        $p[0].Remember | Should -BeFalse
    }
    It 'altre attivita restano voci a se' {
        $o = New-Observation; $o.Card.Lines = @((New-CardLine 11 @{ Activity = 'sblocca'; Stops = $true; Text = 'in on-hold' }))
        (Get-Keys (Get-CardProblems $o $script:Cfg)) | Should -Be @('card-11-sblocca')
    }
    It 'soglia predefinita: troppe card oppure troppo vecchia, con il motivo; sotto soglia nessun segno' {
        $few = @(Get-Releases @((New-ReleaseLine 1 $script:AreaA 1), (New-ReleaseLine 2 $script:AreaA 2)))
        $few[0].Lines[0] | Should -Not -Match 'OLTRE SOGLIA'
        $many = @(Get-Releases @(1..5 | ForEach-Object { New-ReleaseLine $_ $script:AreaA 1 }))
        $many[0].Lines[0] | Should -Match '^OLTRE SOGLIA - .*5 card \(soglia 5\)$'
        $old = @(Get-Releases @((New-ReleaseLine 1 $script:AreaA 7)))
        $old[0].Lines[0] | Should -Match 'OLTRE SOGLIA .* 7 giorni \(soglia 7\)'
        $old[0].Urgent | Should -BeFalse
        $old[0].Text | Should -Match '1 oltre soglia'
        $old[0].Remember | Should -BeTrue
        $few[0].Remember | Should -BeFalse
    }
    It 'soglia per area: rende oltre soglia un area sola, le altre restano sulla predefinita' {
        $cfg = [pscustomobject]@{ queueMinutes = 60; noMovementHours = 6
            rilasci = [pscustomobject]@{ default = [pscustomobject]@{ card = 5; days = 7 }
                perArea = [pscustomobject]@{ $script:AreaB = [pscustomobject]@{ card = 1; days = 2 } } } }
        $p = @(Get-Releases @((New-ReleaseLine 1 $script:AreaA 1), (New-ReleaseLine 2 $script:AreaB 1)) $cfg)
        $p[0].Lines[0] | Should -Match 'OLTRE SOGLIA - .*Forms: 1 card'
        $p[0].Lines[0] | Should -Match 'soglia 1'
        $p[0].Lines[1] | Should -Not -Match 'OLTRE SOGLIA'
    }
    It 'le aree oltre soglia vanno in cima, poi per numero di card' {
        $p = @(Get-Releases @((New-ReleaseLine 1 $script:AreaA 1), (New-ReleaseLine 2 $script:AreaA 1), (New-ReleaseLine 3 $script:AreaA 1), (New-ReleaseLine 4 $script:AreaB 9), (New-ReleaseLine 5 'Zeta' 1)))
        $p[0].Lines[0] | Should -Match 'OLTRE SOGLIA - .*Forms'
        $p[0].Lines[1] | Should -Match 'Stime: 3 card'
        $p[0].Lines[2] | Should -Match '^Zeta: 1 card'
    }
    It 'Set-RilasciDa: senza l ingresso nella storia vale il primo visto del supervisore, che si ricorda' {
        $s = New-Supervisor
        $r = New-ReleaseLine 1 $script:AreaA $null
        Set-ReleasesFrom -Supervisor $s -Lines @($r) -Now $script:Now.AddDays(-4)
        $r.InStateSince | Should -Be $script:Now.AddDays(-4)
        $r2 = New-ReleaseLine 1 $script:AreaA $null
        Set-ReleasesFrom -Supervisor $s -Lines @($r2) -Now $script:Now
        [math]::Round(($script:Now - $r2.InStateSince).TotalDays) | Should -Be 4
        # una card che non e piu in attesa esce dai visti
        Set-ReleasesFrom -Supervisor $s -Lines @() -Now $script:Now
        $s.seenReleases.Count | Should -Be 0
        # con l ingresso dalla storia non lo si cambia
        $r3 = New-ReleaseLine 2 $script:AreaA 10
        Set-ReleasesFrom -Supervisor $s -Lines @($r3) -Now $script:Now
        [math]::Round(($script:Now - $r3.InStateSince).TotalDays) | Should -Be 10
    }
    Context 'quando la voce compare nel riepilogo' {
        BeforeAll {
            function Set-ReleasesEntry($Supervisor, [string[]]$Card, [bool]$Oltre, [datetime]$When) {
                $p = New-Problem 'rilasci' 'Rilasci in attesa' 'rilascia' '' -Lines @('riga') -Elements $Card -Remember $Oltre
                $Supervisor.problems = Update-OpenProblems $Supervisor.problems @($p) $When
            }
        }
        BeforeEach {
            $script:S = New-Supervisor
            $script:Time = New-Time 23 8 35
            $script:Startup = New-Time 23 6 0
        }
        It 'la prima volta compare, con le righe' {
            Set-ReleasesEntry $script:S @('1', '2') $false (New-Time 23 8 0)
            $p = Get-NormalPlan $script:Time $script:Startup
            $p.SendSummary | Should -BeTrue
            @($p.Summary[0].Lines).Count | Should -Be 1
            (Format-TelegramSummary -Entries $p.Summary -Now (New-Time 23 8 35)) | Should -Match '(?m)^   - riga$'
        }
        It 'senza aree oltre soglia non si ricorda ogni giorno' {
            Set-ReleasesEntry $script:S @('1', '2') $false (New-Time 20 8 0)
            Register-SentNotices -Supervisor $script:S -Keys @('rilasci') -Now (New-Time 20 9 0)
            Set-ReleasesEntry $script:S @('1', '2') $false (New-Time 23 8 0)
            (Get-NormalPlan $script:Time $script:Startup).SendSummary | Should -BeFalse
        }
        It 'con un area oltre soglia si ricorda una volta al giorno' {
            Set-ReleasesEntry $script:S @('1', '2') $true (New-Time 20 8 0)
            Register-SentNotices -Supervisor $script:S -Keys @('rilasci') -Now (New-Time 20 9 0)
            Set-ReleasesEntry $script:S @('1', '2') $true (New-Time 23 8 0)
            $p = Get-NormalPlan $script:Time $script:Startup
            $p.SendSummary | Should -BeTrue
            $p.Summary[0].Remembered | Should -BeTrue
            # lo stesso giorno non torna
            Register-SentNotices -Supervisor $script:S -Keys @('rilasci') -Now $script:Time
            (Get-NormalPlan (New-Time 23 14 5) $script:Startup).SendSummary | Should -BeFalse
        }
        It 'una card nuova in rilascio fa ricomparire la voce, anche senza soglia e anche lo stesso giorno' {
            Set-ReleasesEntry $script:S @('1', '2') $false (New-Time 23 8 0)
            Register-SentNotices -Supervisor $script:S -Keys @('rilasci') -Now $script:Time
            (Get-NormalPlan (New-Time 23 9 0) $script:Startup).SendSummary | Should -BeFalse
            Set-ReleasesEntry $script:S @('1', '2', '3') $false (New-Time 23 9 30)
            $p = Get-NormalPlan (New-Time 23 14 5) $script:Startup
            $p.SendSummary | Should -BeTrue
            $p.Summary[0].Remembered | Should -BeFalse
            # dopo l avviso la card 3 non e piu nuova
            Register-SentNotices -Supervisor $script:S -Keys @('rilasci') -Now (New-Time 23 14 5)
            Set-ReleasesEntry $script:S @('1', '2', '3') $false (New-Time 23 15 0)
            @((Get-NormalPlan (New-Time 23 16 0) $script:Startup).Summary).Count | Should -Be 0
            # una card che esce non e una novita
            Set-ReleasesEntry $script:S @('1', '3') $false (New-Time 23 16 30)
            @((Get-NormalPlan (New-Time 23 17 0) $script:Startup).Summary).Count | Should -Be 0
        }
    }
    It 'rilasci.predefinito e perArea si validano' {
        $r = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory "$r/config" | Out-Null
        $c = Get-Content (Join-Path $PSScriptRoot '../config/supervisore.json') -Raw | ConvertFrom-Json
        $script:Cfg.rilasci.default.card | Should -Be 5; $script:Cfg.rilasci.default.days | Should -Be 7
        @($script:Cfg.rilasci.perArea.PSObject.Properties).Count | Should -Be 0
        $c.rilasci.perArea = [pscustomobject]@{ 'X\Y' = [pscustomobject]@{ card = 0; days = 3 } }
        $c | ConvertTo-Json -Depth 6 | Set-Content "$r/config/supervisore.json"
        { Get-SupervisorConfig -Root $r } | Should -Throw "*'card'*"
        $c.rilasci.perArea = [pscustomobject]@{ 'X\Y' = [pscustomobject]@{ card = 2; days = 3 } }
        $c | ConvertTo-Json -Depth 6 | Set-Content "$r/config/supervisore.json"
        (Get-SupervisorConfig -Root $r).rilasci.perArea.'X\Y'.card | Should -Be 2
    }
}

Describe 'Controllo 6: la quota con l override della vista (D51, 2026-11-24)' {
    BeforeAll {
        function script:New-ReserveObservation($Override) {
            $o = New-Observation
            $o.Quota.Dati = @{ sevenDay = @{ utilization = ($script:TrueLimits.weeklyQuotaThreshold + 0.05); resetsAt = $script:Now.AddDays(2).ToString('o') } }
            $o.Quota.Override = $Override
            $o
        }
    }
    It 'senza override il problema quota-riserva suggerisce di alzare la soglia o ignorare la riserva dalla vista' {
        $p = @(Get-QuotaProblems (script:New-ReserveObservation $null) $script:Cfg)
        $p[0].Key | Should -Be 'quota-riserva'
        $p[0].Action | Should -Be 'alza la soglia o ignora la riserva dalla vista'
        $p[0].Action | Should -Not -Match 'limiti.json'
    }
    It 'con il bypass attivo il problema non si apre' {
        $ov = @{ threshold = $null; ignoreReserve = $true; fino = $script:Now.AddDays(2).ToString('o') }
        @(Get-QuotaProblems (script:New-ReserveObservation $ov) $script:Cfg).Count | Should -Be 0
    }
    It 'con la soglia alzata sopra l uso il problema non si apre' {
        $ov = @{ threshold = 0.95; ignoreReserve = $false; fino = $script:Now.AddDays(2).ToString('o') }
        @(Get-QuotaProblems (script:New-ReserveObservation $ov) $script:Cfg).Count | Should -Be 0
    }
    It 'un bypass scaduto o illeggibile non conta: il problema si apre' {
        $expired = @{ threshold = $null; ignoreReserve = $true; fino = $script:Now.AddMinutes(-1).ToString('o') }
        @(Get-QuotaProblems (script:New-ReserveObservation $expired) $script:Cfg)[0].Key | Should -Be 'quota-riserva'
        @(Get-QuotaProblems (script:New-ReserveObservation @{ error = 'json rotto' }) $script:Cfg)[0].Key | Should -Be 'quota-riserva'
    }
    It 'con il bypass la pausa dopo il limite resta un problema' {
        $o = New-Observation
        $o.Quota.Dati = @{ pauseUntil = $script:Now.AddHours(2).ToString('o') }
        $o.Quota.Override = @{ threshold = $null; ignoreReserve = $true; fino = $script:Now.AddDays(2).ToString('o') }
        @(Get-QuotaProblems $o $script:Cfg)[0].Key | Should -Be 'quota-pausa'
    }
}

Describe 'Get-ConfigSupervisore con le chiavi dell aggiornamento e gli override (D53)' {
    BeforeEach {
        $script:Rad = Join-Path $TestDrive ('rs-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory "$script:Rad/config" | Out-Null
        Copy-Item (Join-Path $PSScriptRoot '../config/supervisore.json') "$script:Rad/config/supervisore.json"
        $script:Data = Join-Path $TestDrive ('ds-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:Data | Out-Null
    }
    It 'il file del repo ha updatesCheckMinutes (30) e updateHoldHours (6)' {
        $c = Get-SupervisorConfig -Root $script:Rad -DataFolder $script:Data
        $c.updatesCheckMinutes | Should -Be 30
        $c.updateHoldHours | Should -Be 6
    }
    It 'le due chiavi nuove sono obbligatorie e maggiori di zero' {
        foreach ($n in 'updatesCheckMinutes', 'updateHoldHours') {
            $c = Get-Content "$script:Rad/config/supervisore.json" -Raw | ConvertFrom-Json
            $c.PSObject.Properties.Remove($n); $c | ConvertTo-Json -Depth 5 | Set-Content "$script:Rad/config/supervisore.json"
            { Get-SupervisorConfig -Root $script:Rad -DataFolder $script:Data } | Should -Throw "*'$n'*"
            Copy-Item (Join-Path $PSScriptRoot '../config/supervisore.json') "$script:Rad/config/supervisore.json" -Force
        }
    }
    It 'un override di impostazioni.json vale sopra il file' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "supervisore": { "updatesCheckMinutes": 5 } }'
        (Get-SupervisorConfig -Root $script:Rad -DataFolder $script:Data).updatesCheckMinutes | Should -Be 5
    }
    It 'un override invalido e un errore che dice da dove viene' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "supervisore": { "updateHoldHours": 0 } }'
        { Get-SupervisorConfig -Root $script:Rad -DataFolder $script:Data } | Should -Throw "*'updateHoldHours'*impostazioni.json*"
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "supervisore": { "nonEsiste": 1 } }'
        { Get-SupervisorConfig -Root $script:Rad -DataFolder $script:Data } | Should -Throw "*'supervisore.nonEsiste' non esiste*"
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }

Describe 'D61: le card che aspettano il deploy di develop in Test' {
    It 'una voce sola (deploy-test) per tutte, con una riga per card e gli elementi per riconoscerne una nuova' {
        $o = New-Observation
        $o.Card.Lines = @(
            (New-CardLine 21 @{ Activity = 'deployTest'; Stops = $false; Text = 'unita in develop: aspetta un deploy di develop in Test che la contenga' }),
            (New-CardLine 20 @{ Activity = 'deployTest'; Stops = $false; Text = 'unita in develop: aspetta un deploy di develop in Test che la contenga' }))
        $p = @(Get-CardProblems $o $script:Cfg)
        (Get-Keys $p) | Should -Be @('deploy-test')
        $p[0].Text | Should -Match '2 card'; $p[0].Text | Should -Match '#20, #21'
        $p[0].Action | Should -Match 'deploy di develop in Test'
        @($p[0].Elements) | Should -Be @('20', '21')
        $p[0].Urgent | Should -BeFalse; $p[0].Remember | Should -BeFalse
        Get-ProblemSection 'deploy-test' | Should -Be 'card'
    }
}
