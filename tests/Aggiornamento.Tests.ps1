BeforeAll {
    # D53: i test non devono vedere impostazioni.json ne aggiornamento.json veri di chi li lancia: ogni prova ha la sua cartella dati.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    foreach ($m in 'Comune', 'Stato', 'Worktree', 'Impostazioni', 'Config', 'Aggiornamento') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Force -Global }
    $script:Repo = Split-Path -Parent $PSScriptRoot
    # git ha bisogno di un'identita per i commit dei repo di prova
    $script:IdentityBefore = @{}
    foreach ($n in 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { $script:IdentityBefore[$n] = [Environment]::GetEnvironmentVariable($n) }
    $env:GIT_AUTHOR_NAME = 'prova'; $env:GIT_AUTHOR_EMAIL = 'prova@example.com'; $env:GIT_COMMITTER_NAME = 'prova'; $env:GIT_COMMITTER_EMAIL = 'prova@example.com'

    function Invoke-G($Folder, [string[]]$Arguments) {
        $out = & git -C $Folder @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') in $Folder fallito: $out" }
        (@($out) -join "`n").Trim()
    }
    function Set-File([string]$Folder, [string]$Path, [string]$Text) {
        $p = Join-Path $Folder $Path
        $d = Split-Path -Parent $p
        if (-not (Test-Path $d)) { New-Item -ItemType Directory $d -Force | Out-Null }
        [IO.File]::WriteAllText($p, $Text, [Text.UTF8Encoding]::new($false))
    }
    # Un commit sul ramo di lavoro (main) e il push verso l'origine di prova. Ritorna l'hash.
    function Add-OriginCommit($S, [string]$Message, [hashtable]$File = @{}) {
        if ($File.Count -eq 0) { $File = @{ "note/$([guid]::NewGuid().ToString('N')).txt" = 'x' } }
        foreach ($k in $File.Keys) { Set-File $S.Work $k $File[$k] }
        Invoke-G $S.Work 'add', '-A' | Out-Null
        Invoke-G $S.Work 'commit', '-m', $Message | Out-Null
        Invoke-G $S.Work 'push', 'origin', 'main' | Out-Null
        Invoke-G $S.Work 'rev-parse', 'HEAD'
    }
    # Una suite di prova: un'origine, il repo di chi ci scrive (lavoro) e la copia che si aggiorna, con config e ruoli veri del repo e due
    # script finti (installazione e giro di prova) che registrano il loro lancio e finiscono con codice 0.
    function New-Suite {
        $base = Join-Path $TestDrive ('s-' + [guid]::NewGuid().ToString('N'))
        $S = @{ Base = $base; Work = "$base/lavoro"; Bare = "$base/origin.git"; Copy = "$base/copia"; Dati = "$base/dati" }
        New-Item -ItemType Directory $S.Work, $S.Dati | Out-Null
        Invoke-G $S.Work 'init', '-q', '-b', 'main' | Out-Null
        Invoke-G $S.Work 'config', 'core.autocrlf', 'false' | Out-Null
        Copy-Item (Join-Path $script:Repo 'config') (Join-Path $S.Work 'config') -Recurse
        Copy-Item (Join-Path $script:Repo 'ruoli') (Join-Path $S.Work 'ruoli') -Recurse
        $log = "$($S.Dati)/lanci.log".Replace('\', '/')
        $S.InstallStub = "param([switch]`$Rules, [switch]`$Hook, [switch]`$Schedule, [string]`$MainRoot)`nAdd-Content '$log' `"install `$PSScriptRoot Regole=`$Rules Hook=`$Hook Pianificazione=`$Schedule Radice=`$MainRoot`"`nexit 0`n"
        $S.CycleStub = "param([switch]`$WhatIf)`nAdd-Content '$log' `"giro `$PSScriptRoot WhatIf=`$WhatIf`"`nexit 0`n"
        Set-File $S.Work 'setup/Install-Attrezzi.ps1' $S.InstallStub
        Set-File $S.Work 'src/Smistatore.ps1' $S.CycleStub
        $S.SupervisorStub = "param([switch]`$WhatIf)`nAdd-Content '$log' `"sup `$PSScriptRoot WhatIf=`$WhatIf`"`nexit 0`n"
        Set-File $S.Work 'src/Supervisore.ps1' $S.SupervisorStub
        Invoke-G $S.Work 'add', '-A' | Out-Null
        Invoke-G $S.Work 'commit', '-q', '-m', 'Merged PR 1000: base' | Out-Null
        Invoke-G $S.Base 'clone', '-q', '--bare', $S.Work, $S.Bare | Out-Null
        Invoke-G $S.Work 'remote', 'add', 'origin', $S.Bare | Out-Null
        # autocrlf spento fin dal checkout: con quello globale acceso git riscriverebbe i file di prova e la copia risulterebbe modificata
        Invoke-G $S.Base 'clone', '-q', '-c', 'core.autocrlf=false', $S.Bare, $S.Copy | Out-Null
        $S.Base0 = Invoke-G $S.Work 'rev-parse', 'HEAD'
        $S
    }
    function Get-Launches($S) { $f = "$($S.Dati)/lanci.log"; if (Test-Path $f) { @(Get-Content $f) } else { @() } }
    function Get-UpdateState($S) { Get-Content "$($S.Dati)/aggiornamento.json" -Raw | ConvertFrom-Json }

    $script:SupervisorCfg = [pscustomobject]@{ updatesCheckMinutes = 30; updateHoldHours = 6 }
    $script:Time = [datetime]::new(2026, 11, 25, 10, 0, 0, [DateTimeKind]::Utc)
    # Un giro con i tre canali di uscita raccolti in variabili.
    function Invoke-Cycle($S, [datetime]$Now = $script:Time, [switch]$DryRun) {
        Invoke-SuiteUpdate -Root $S.Copy -DataFolder $S.Dati -SupervisorConfig $script:SupervisorCfg -Now $Now -DryRun:$DryRun `
            -Log { param($Level, $Message) $script:Log += "$Level $Message" } -Test { param($Message) $script:Tried += $Message } `
            -Send { param($Type, $Data) $script:Sent += , @($Type, $Data) }
    }
}

AfterAll {
    $env:ATTREZZI_DATI = $script:DataBeforeIsolation
    foreach ($n in $script:IdentityBefore.Keys) { [Environment]::SetEnvironmentVariable($n, $script:IdentityBefore[$n]) }
}

Describe 'Get-CanaleAggiornamento (D53, punto 1)' {
    It 'il canale delle impostazioni vince su tutto' {
        Get-UpdateChannel 'develop' 'main' | Should -Be 'develop'
        Get-UpdateChannel 'main' 'feature/x' | Should -Be 'main'
    }
    It 'senza impostazione vale il ramo estratto se e main o develop' {
        Get-UpdateChannel $null 'develop' | Should -Be 'develop'
        Get-UpdateChannel '' 'main' | Should -Be 'main'
    }
    It 'altrimenti main: un ramo di lavoro o un commit staccato non sono un canale' {
        Get-UpdateChannel $null 'feature/x' | Should -Be 'main'
        Get-UpdateChannel $null 'HEAD' | Should -Be 'main'
        Get-UpdateChannel $null '' | Should -Be 'main'
    }
}

Describe 'Il confronto delle versioni e i requisiti (D53, punto 5)' {
    It 'legge la prima versione dal testo dei programmi veri' {
        (ConvertTo-ComparableVersion '2.1.328 (Claude Code)') | Should -Be ([version]'2.1.328')
        (ConvertTo-ComparableVersion 'PowerShell 7.7.0') | Should -Be ([version]'7.7.0')
        (ConvertTo-ComparableVersion 'azure-cli                         2.87.0 *') | Should -Be ([version]'2.87.0')
        ConvertTo-ComparableVersion 'nessuna versione' | Should -BeNullOrEmpty
        ConvertTo-ComparableVersion $null | Should -BeNullOrEmpty
    }
    It 'una versione uguale o piu nuova della minima soddisfa il requisito, anche con meno cifre' {
        $req = '{ "claude": "2.1", "powershell": "7.7", "az": "2.87" }' | ConvertFrom-Json
        @(Get-MissingRequirements $req @{ claude = '2.1.328 (Claude Code)'; powershell = '7.7.0'; az = 'azure-cli 2.87.0' }).Count | Should -Be 0
        @(Get-MissingRequirements $req @{ claude = '2.1'; powershell = '8.0.1'; az = '3.0' }).Count | Should -Be 0
    }
    It 'una versione piu vecchia e un requisito mancante, con quello che serve e quello che c e' {
        $req = '{ "claude": "2.1", "powershell": "7.7" }' | ConvertFrom-Json
        $m = @(Get-MissingRequirements $req @{ claude = '2.0.9 (Claude Code)'; powershell = '7.7.0' })
        $m.Count | Should -Be 1
        $m[0].Name | Should -Be 'claude'; $m[0].Request | Should -Be '2.1'; $m[0].Found | Should -Be '2.0.9'
    }
    It 'un programma che non c e (o non risponde) e un requisito mancante' {
        $req = '{ "az": "2.87" }' | ConvertFrom-Json
        $m = @(Get-MissingRequirements $req @{ az = $null })
        $m.Count | Should -Be 1
        $m[0].Found | Should -BeNullOrEmpty
    }
    It 'un requisito che questa versione non sa misurare non blocca niente; senza file nessun requisito' {
        $req = '{ "claude": "2.1", "git": "9.9" }' | ConvertFrom-Json
        @(Get-MissingRequirements $req @{ claude = '2.1.1' }).Count | Should -Be 0
        @(Get-MissingRequirements $null @{ claude = '1.0' }).Count | Should -Be 0
    }
    It 'config/requisiti.json del repo chiede Claude Code e PowerShell 7.4, senza az (serve solo all installazione)' {
        $r = Get-Content (Join-Path $script:Repo 'config/requisiti.json') -Raw | ConvertFrom-Json
        @($r.PSObject.Properties.Name | Sort-Object) | Should -Be @('claude', 'powershell')
        $r.powershell | Should -Be '7.4'
        foreach ($n in 'claude', 'powershell') { ConvertTo-ComparableVersion ([string]$r.$n) | Should -Not -BeNullOrEmpty -Because "il requisito '$n' deve avere una versione" }
    }
}

Describe 'Le PR in arrivo, dai messaggi dei commit (D53, punto 7)' {
    It 'riconosce Merged PR n: titolo e Merge pull request n from ramo' {
        $r = @(ConvertFrom-LogPrLines @('Merged PR 1201: Aggiunge la vista della suite', 'Merge pull request 1137 from memoria/in-prova into develop'))
        $r.Count | Should -Be 2
        $r[0].Numero | Should -Be 1201; $r[0].Title | Should -Be 'Aggiunge la vista della suite'
        $r[1].Numero | Should -Be 1137; $r[1].Title | Should -Be 'memoria/in-prova'
    }
    It 'un commit che non e una PR non e una voce, e righe vuote o nulle non fanno danni' {
        @(ConvertFrom-LogPrLines @('fix: un commit diretto', '', 'Merge branch main into develop')).Count | Should -Be 0
        @(ConvertFrom-LogPrLines @()).Count | Should -Be 0
        @(ConvertFrom-LogPrLines $null).Count | Should -Be 0
    }
}

Describe 'Get-RelazioneCopia (D53, punto 2)' {
    It 'uguale, indietro (fast-forward), avanti, divergente, senza origine' {
        Get-CopyRelation 'a' 'a' $true $true | Should -Be 'uguale'
        Get-CopyRelation 'a' 'b' $true $false | Should -Be 'indietro'
        Get-CopyRelation 'a' 'b' $false $true | Should -Be 'avanti'
        Get-CopyRelation 'a' 'b' $false $false | Should -Be 'divergente'
        Get-CopyRelation 'a' $null $false $false | Should -Be 'senzaOrigine'
    }
}

Describe 'Get-FileModificati: i percorsi di git status porcelain' {
    It 'modificati, non tracciati, rinominati e nomi fra virgolette' {
        $f = @(Get-ModifiedFiles " M config/limiti.json`n?? nuovo.txt`nR  vecchio.ps1 -> src/nuovo.ps1`n M `"con spazi.txt`"`n")
        $f | Should -Be @('config/limiti.json', 'nuovo.txt', 'vecchio.ps1', 'src/nuovo.ps1', 'con spazi.txt')
    }
    It 'niente da riportare se la copia e pulita' {
        @(Get-ModifiedFiles '').Count | Should -Be 0
        @(Get-ModifiedFiles $null).Count | Should -Be 0
    }
}

Describe 'Get-PassoAggiornamento: il passo da fare (D53, punti 2, 4, 5)' {
    BeforeAll {
        function New-Observation([hashtable]$Change = @{}) {
            $o = @{ Head = 'aaa'; Tip = 'bbb'; Discarded = $null; Automatic = $true; Request = $false; Relation = 'indietro'; Changes = @()
                Requirements = { @() }; Occupancy = { [pscustomobject]@{ Sessions = 0; Processes = 0 } } }
            foreach ($k in $Change.Keys) { $o[$k] = $Change[$k] }
            $o
        }
    }
    It 'tutto libero e una versione nuova: avanza' {
        $p = Get-UpdateStep (New-Observation)
        $p.Action | Should -Be 'avanza'; $p.Outcome | Should -Be 'aggiornato'; $p.Migrate | Should -BeFalse
    }
    It 'la copia e gia all ultima versione: niente, aggiornato' {
        $p = Get-UpdateStep (New-Observation @{ Relation = 'uguale' })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'aggiornato'
    }
    It 'senza il ramo del canale su origin non fa niente e lascia l esito di prima' {
        $p = Get-UpdateStep (New-Observation @{ Relation = 'senzaOrigine'; Tip = $null })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'invariato'
    }
    It 'con l automatico spento e senza richiesta non aggiorna: daAggiornare; con la richiesta aggiorna' {
        (Get-UpdateStep (New-Observation @{ Automatic = $false })).Outcome | Should -Be 'daAggiornare'
        (Get-UpdateStep (New-Observation @{ Automatic = $false })).Action | Should -Be 'niente'
        (Get-UpdateStep (New-Observation @{ Automatic = $false; Request = $true })).Action | Should -Be 'avanza'
    }
    It 'un commit gia scartato non si riprova finche origine non va oltre' {
        $p = Get-UpdateStep (New-Observation @{ Discarded = 'bbb' })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'invariato'
        (Get-UpdateStep (New-Observation @{ Discarded = 'vecchio' })).Action | Should -Be 'avanza'
    }
    It 'copia avanti o divergente: non fa niente e lo dice, anche con una richiesta' {
        (Get-UpdateStep (New-Observation @{ Relation = 'avanti' })).Outcome | Should -Be 'copiaAvanti'
        (Get-UpdateStep (New-Observation @{ Relation = 'divergente'; Request = $true })).Outcome | Should -Be 'divergente'
        (Get-UpdateStep (New-Observation @{ Relation = 'avanti'; Request = $true })).Action | Should -Be 'niente'
        # con l automatico spento una copia avanti non e "una versione nuova disponibile"
        (Get-UpdateStep (New-Observation @{ Relation = 'avanti'; Automatic = $false })).Outcome | Should -Be 'copiaAvanti'
        (Get-UpdateStep (New-Observation @{ Relation = 'divergente'; Automatic = $false })).Outcome | Should -Be 'divergente'
    }
    It 'modifiche locali che non sono solo le due config: non aggiorna e riporta i file' {
        $p = Get-UpdateStep (New-Observation @{ Changes = @('src/Supervisore.ps1') })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'modificheLocali'; $p.File | Should -Be @('src/Supervisore.ps1')
        $p = Get-UpdateStep (New-Observation @{ Changes = @('config/limiti.json', 'README.md') })
        $p.Outcome | Should -Be 'modificheLocali'; $p.File.Count | Should -Be 2
    }
    It 'solo limiti.json e supervisore.json modificati: avanza migrando' {
        $p = Get-UpdateStep (New-Observation @{ Changes = @('config/limiti.json', 'config/supervisore.json') })
        $p.Action | Should -Be 'avanza'; $p.Migrate | Should -BeTrue; $p.File.Count | Should -Be 2
    }
    It 'requisiti mancanti: non aggiorna e dice cosa manca' {
        $m = @{ Name = 'claude'; Request = '9.0'; Found = '2.1.328' }
        $req = { @($m) }.GetNewClosure()
        $p = Get-UpdateStep (New-Observation @{ Requirements = $req })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'requisitiMancanti'; $p.Requirements[0].Name | Should -Be 'claude'
    }
    It 'sessioni in corso o un giro dello smistatore: aspetta' {
        $p = Get-UpdateStep (New-Observation @{ Occupancy = { [pscustomobject]@{ Sessions = 2; Processes = 0 } } })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'inAttesaSessioni'; $p.Occupancy.Sessions | Should -Be 2
        (Get-UpdateStep (New-Observation @{ Occupancy = { [pscustomobject]@{ Sessions = 0; Processes = 1 } } })).Outcome | Should -Be 'inAttesaSessioni'
    }
    It 'l ordine dei casi: le modifiche locali vengono prima dei requisiti, i requisiti prima delle sessioni' {
        $r = { @(@{ Name = 'az'; Request = '9'; Found = $null }) }
        $o = { [pscustomobject]@{ Sessions = 1; Processes = 0 } }
        (Get-UpdateStep (New-Observation @{ Changes = @('x.txt'); Requirements = $r; Occupancy = $o })).Outcome | Should -Be 'modificheLocali'
        (Get-UpdateStep (New-Observation @{ Requirements = $r; Occupancy = $o })).Outcome | Should -Be 'requisitiMancanti'
    }
    It 'requisiti e sessioni costano (processi, disco): non si chiamano se un caso prima ha gia deciso' {
        $script:Calls = 0
        $expensive = { $script:Calls++; @() }
        Get-UpdateStep (New-Observation @{ Relation = 'uguale'; Requirements = $expensive; Occupancy = { $script:Calls++; [pscustomobject]@{ Sessions = 0; Processes = 0 } } }) | Out-Null
        Get-UpdateStep (New-Observation @{ Automatic = $false; Requirements = $expensive }) | Out-Null
        Get-UpdateStep (New-Observation @{ Relation = 'divergente'; Requirements = $expensive }) | Out-Null
        Get-UpdateStep (New-Observation @{ Changes = @('x'); Requirements = $expensive }) | Out-Null
        $script:Calls | Should -Be 0
    }
}

Describe 'Le regole piccole dell aggiornamento' {
    It 'Test-ControlloDovuto: subito se non c e un controllo o se c e una richiesta, altrimenti dopo i minuti' {
        $time = [datetime]::new(2026, 11, 25, 10, 0, 0, [DateTimeKind]::Utc)
        Test-CheckDue $null 30 $time $false | Should -BeTrue
        Test-CheckDue $time.AddMinutes(-10).ToString('o') 30 $time $false | Should -BeFalse
        Test-CheckDue $time.AddMinutes(-30).ToString('o') 30 $time $false | Should -BeTrue
        Test-CheckDue $time.AddMinutes(-1).ToString('o') 30 $time $true | Should -BeTrue
        Test-CheckDue 'non una data' 30 $time $false | Should -BeTrue
    }
    It 'Test-AttesaOltre: l attesa dura da troppo dopo le ore indicate' {
        $time = [datetime]::new(2026, 11, 25, 16, 0, 0, [DateTimeKind]::Utc)
        Test-HoldBeyond $time.AddHours(-5).ToString('o') $time 6 | Should -BeFalse
        Test-HoldBeyond $time.AddHours(-6).ToString('o') $time 6 | Should -BeTrue
        Test-HoldBeyond $null $time 6 | Should -BeFalse
    }
    It 'Format-VersioneSuite: canale, hash corto e data' {
        Format-SuiteVersion @{ channel = 'main'; hash = '4f3a2b1'; data = '2026-11-25T09:30:00+01:00' } | Should -Match '^main 4f3a2b1 \(25/11/2026\)$'
        Format-SuiteVersion $null | Should -Be 'non nota'
    }
    It 'ConvertTo-UrlRepoAdo: l indirizzo base del repo, senza utente; altro e null' {
        ConvertTo-UrlRepoAdo 'https://acme.visualstudio.com/DevOps.Agents/_git/DevOps.Agents' | Should -Be 'https://acme.visualstudio.com/DevOps.Agents/_git/DevOps.Agents'
        ConvertTo-UrlRepoAdo 'https://utente@dev.azure.com/acme/Progetto/_git/Repo/' | Should -Be 'https://dev.azure.com/acme/Progetto/_git/Repo'
        ConvertTo-UrlRepoAdo 'C:/da/qualche/parte/origin.git' | Should -BeNullOrEmpty
        ConvertTo-UrlRepoAdo '' | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-ProcessoFiglio: un processo con un tempo massimo (D53, punto 6)' {
    It 'riporta il codice di uscita e l uscita del processo' {
        $f = Join-Path $TestDrive 'esce3.ps1'
        Set-Content $f "param([string]`$Name)`nWrite-Output `"ciao `$Name`"`n[Console]::Error.WriteLine('un errore')`nexit 3"
        $r = Invoke-ChildProcess -Script $f -Arguments @('-Name', 'mondo') -TimeoutSeconds 60
        $r.Code | Should -Be 3; $r.Timeout | Should -BeFalse
        $r.Output | Should -Match 'ciao mondo'; $r.Output | Should -Match 'un errore'
    }
    It 'un processo che non finisce entro il tempo si chiude e conta come timeout' {
        $f = Join-Path $TestDrive 'dorme.ps1'
        Set-Content $f 'Start-Sleep -Seconds 120'
        $start = Get-Date
        $r = Invoke-ChildProcess -Script $f -TimeoutSeconds 2
        $r.Timeout | Should -BeTrue; $r.Code | Should -Not -Be 0
        ((Get-Date) - $start).TotalSeconds | Should -BeLessThan 30
    }
}

Describe 'Le attivita pianificate dello smistatore: si riabilita solo cio che si e disabilitato (D53, punto 4)' {
    It 'abilitata: la disabilita e lo dice' {
        Mock Get-ScheduledTask { [pscustomobject]@{ State = 'Ready' } } -ModuleName Aggiornamento
        Mock Disable-ScheduledTask { } -ModuleName Aggiornamento
        Disable-DispatcherTask | Should -BeTrue
        Should -Invoke Disable-ScheduledTask -ModuleName Aggiornamento -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Smistatore' -and $TaskPath -eq '\DevOps.Agents\' }
    }
    It 'gia disabilitata da una persona: non la tocca e dice di no, cosi non la riabilita' {
        Mock Get-ScheduledTask { [pscustomobject]@{ State = 'Disabled' } } -ModuleName Aggiornamento
        Mock Disable-ScheduledTask { } -ModuleName Aggiornamento
        Disable-DispatcherTask | Should -BeFalse
        Should -Invoke Disable-ScheduledTask -ModuleName Aggiornamento -Times 0 -Exactly
    }
    It 'senza l attivita (nessuna pianificazione) non fa niente' {
        Mock Get-ScheduledTask { $null } -ModuleName Aggiornamento
        Mock Disable-ScheduledTask { } -ModuleName Aggiornamento
        Disable-DispatcherTask | Should -BeFalse
        Should -Invoke Disable-ScheduledTask -ModuleName Aggiornamento -Times 0 -Exactly
    }
    It 'Enable-AttivitaSmistatore riabilita l attivita dello smistatore' {
        Mock Enable-ScheduledTask { } -ModuleName Aggiornamento
        Enable-DispatcherTask
        Should -Invoke Enable-ScheduledTask -ModuleName Aggiornamento -Times 1 -Exactly -ParameterFilter { $TaskName -eq 'Smistatore' }
    }
}

Describe 'Get-OccupazioneSuite: le sessioni sono quelle che la vista conta come in corso (D53, punto 4)' {
    BeforeEach { Mock Get-RootDispatcherProcesses { @() } -ModuleName Aggiornamento }
    It 'conta le card con una sessione in stato.json e i giri dello smistatore della radice' {
        $d = Join-Path $TestDrive ('occ-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null
        Set-Content "$d/stato.json" '{ "101": { "session": { "id": "s1" } }, "102": { "session": null }, "103": { "prId": 5 } }'
        (Get-SuiteOccupancy 'C:/x' $d).Sessions | Should -Be 1
        (Get-SuiteOccupancy 'C:/x' $d).Processes | Should -Be 0
        Mock Get-RootDispatcherProcesses { @([pscustomobject]@{ ProcessId = 9 }) } -ModuleName Aggiornamento
        (Get-SuiteOccupancy 'C:/x' $d).Processes | Should -Be 1
    }
    It 'senza stato.json non ci sono sessioni' {
        $d = Join-Path $TestDrive ('occ-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null
        (Get-SuiteOccupancy 'C:/x' $d).Sessions | Should -Be 0
    }
}

Describe 'Get-PassoAggiornamento: le correzioni della revisione (D53)' {
    BeforeAll {
        function New-ReviewFixObservation([hashtable]$Change = @{}) {
            $o = @{ Head = 'aaa'; Tip = 'bbb'; Discarded = $null; Automatic = $true; Request = $false; Relation = 'indietro'; Changes = @(); DivergingLocalChannelBranch = $false
                Requirements = { @() }; Occupancy = { [pscustomobject]@{ Sessions = 0; Processes = 0 } } }
            foreach ($k in $Change.Keys) { $o[$k] = $Change[$k] }
            $o
        }
    }
    It 'C3: una richiesta esplicita Aggiorna adesso riprova il commit scartato; il giro automatico no' {
        (Get-UpdateStep (New-ReviewFixObservation @{ Discarded = 'bbb' })).Action | Should -Be 'niente'
        (Get-UpdateStep (New-ReviewFixObservation @{ Discarded = 'bbb'; Request = $true })).Action | Should -Be 'avanza'
        (Get-UpdateStep (New-ReviewFixObservation @{ Discarded = 'bbb'; Request = $true; Automatic = $false })).Action | Should -Be 'avanza'
    }
    It 'C4: un ramo locale del canale che origine non contiene: niente aggiornamento, con il suo esito' {
        $p = Get-UpdateStep (New-ReviewFixObservation @{ DivergingLocalChannelBranch = $true })
        $p.Action | Should -Be 'niente'; $p.Outcome | Should -Be 'ramoCanaleDivergente'
        (Get-UpdateStep (New-ReviewFixObservation @{ DivergingLocalChannelBranch = $true; Request = $true })).Outcome | Should -Be 'ramoCanaleDivergente'
    }
}

Describe 'Get-OccupazioneSuite: anche i mentori e le diagnosi (D53, C2)' {
    BeforeEach {
        Mock Get-RootDispatcherProcesses { @() } -ModuleName Aggiornamento
        $script:D = Join-Path $TestDrive ('occ-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null
    }
    It 'un mentore vivo in stato.json tiene ferma la copia' {
        Set-Content "$script:D/stato.json" '{ "101": { "session": null, "mentors": [ { "id": "m1", "role": "mentore" } ] } }'
        (Get-SuiteOccupancy 'C:/x' $script:D).Sessions | Should -Be 1
    }
    It 'una diagnosi in corso del supervisore (supervisore.json) tiene ferma la copia' {
        Set-Content "$script:D/supervisore.json" '{ "diagnosisSessions": [ { "id": "d1", "key": "k" } ], "problems": {} }'
        (Get-SuiteOccupancy 'C:/x' $script:D).Sessions | Should -Be 1
    }
    It 'sessioni di card, mentori e diagnosi si sommano; liste vuote o con null non contano' {
        Set-Content "$script:D/stato.json" '{ "1": { "session": { "id": "s" }, "mentors": [ { "id": "m" }, null ] }, "2": { "mentors": [] } }'
        Set-Content "$script:D/supervisore.json" '{ "diagnosisSessions": [ { "id": "d" }, null ] }'
        (Get-SuiteOccupancy 'C:/x' $script:D).Sessions | Should -Be 3
    }
}

Describe 'Get-VersioniInstallate: claude si trova come lo trovano le sessioni (D53, C7)' {
    It 'usa Get-EseguibileClaude e non cerca da se; non c e az' {
        Mock Get-ClaudeExecutable { (Get-Process -Id $PID).Path } -ModuleName Aggiornamento
        $v = Get-InstalledVersions
        Should -Invoke Get-ClaudeExecutable -ModuleName Aggiornamento -Times 1 -Exactly
        $v.claude | Should -Match 'PowerShell'
        $v.powershell | Should -Be $PSVersionTable.PSVersion.ToString()
        $v.ContainsKey('az') | Should -BeFalse
    }
    It 'se claude non si trova la versione e nulla (requisito mancante)' {
        Mock Get-ClaudeExecutable { throw 'claude.exe non trovato' } -ModuleName Aggiornamento
        (Get-InstalledVersions).claude | Should -BeNullOrEmpty
    }
}

Describe 'Restore-CopiaPrecedente rimette il ramo del canale dov era (D53, C4)' {
    BeforeEach { $script:S = New-Suite }
    It 'dopo un checkout -B del canale, il ritorno rimette main al commit di prima' {
        Invoke-G $script:S.Work 'branch', 'develop' | Out-Null; Invoke-G $script:S.Work 'push', '-q', 'origin', 'develop' | Out-Null
        Invoke-G $script:S.Copy 'fetch', '-q', 'origin' | Out-Null
        Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'develop', 'origin/develop' | Out-Null
        Add-OriginCommit $script:S 'Merged PR 1: nuova' | Out-Null
        Invoke-G $script:S.Copy 'fetch', '-q', 'origin' | Out-Null
        Invoke-G $script:S.Copy 'checkout', '-q', '-B', 'main', 'origin/main' | Out-Null
        Restore-PreviousCopy $script:S.Copy $script:S.Base0 'develop' 'main' $script:S.Base0
        Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'develop'
        Invoke-G $script:S.Copy 'rev-parse', 'main' | Should -Be $script:S.Base0
    }
    It 'se il ramo del canale non esisteva prima, il ritorno lo toglie' {
        Invoke-G $script:S.Work 'branch', 'develop' | Out-Null; Invoke-G $script:S.Work 'push', '-q', 'origin', 'develop' | Out-Null
        Invoke-G $script:S.Copy 'fetch', '-q', 'origin' | Out-Null
        Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'develop', 'origin/develop' | Out-Null
        Invoke-G $script:S.Copy 'branch', '-D', 'main' | Out-Null
        Invoke-G $script:S.Copy 'checkout', '-q', '-B', 'main', 'origin/main' | Out-Null
        Restore-PreviousCopy $script:S.Copy $script:S.Base0 'develop' 'main' ''
        Invoke-G $script:S.Copy 'branch', '--list', 'main' | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-RadiceInstallazione (D53, C1)' {
    It 'porta la radice con le barre in avanti' {
        ConvertTo-InstallationRoot 'C:\develop\GIT\DevOps.Agents' | Should -Be 'C:/develop/GIT/DevOps.Agents'
        ConvertTo-InstallationRoot 'C:/x/y' | Should -Be 'C:/x/y'
    }
}

Describe 'Invoke-AggiornamentoSuite su repo git temporanei (D53)' {
    BeforeEach {
        $script:Log = @(); $script:Tried = @(); $script:Sent = @()
        $global:DisableCount = 0; $global:EnableCount = 0; $global:DisableAnswers = $true
        Mock Disable-DispatcherTask { $global:DisableCount++; $global:DisableAnswers } -ModuleName Aggiornamento
        Mock Enable-DispatcherTask { $global:EnableCount++ } -ModuleName Aggiornamento
        Mock Get-RootDispatcherProcesses { @() } -ModuleName Aggiornamento
        Mock Get-InstalledVersions { @{ claude = '2.1.328 (Claude Code)'; powershell = '7.7.0'; az = 'azure-cli 2.87.0' } } -ModuleName Aggiornamento
        $script:S = New-Suite
    }
    AfterEach { InModuleScope Aggiornamento { $script:InstallationTimeoutSeconds = 300; $script:TestCycleTimeoutSeconds = 300 } }

    Context 'l avanzamento in fast-forward' {
        It 'porta la copia all ultimo commit di origin/main, lancia installazione e giro di prova dalla copia aggiornata e scrive lo stato' {
            Invoke-G $script:S.Copy 'config', 'remote.origin.url', 'https://acme.visualstudio.com/DevOps.Agents/_git/DevOps.Agents' | Out-Null
            Invoke-G $script:S.Copy 'config', "url.$($script:S.Bare.Replace('\', '/')).insteadOf", 'https://acme.visualstudio.com/DevOps.Agents/_git/DevOps.Agents' | Out-Null
            $h1 = Add-OriginCommit $script:S 'Merged PR 1201: Primo cambio'
            $h2 = Add-OriginCommit $script:S 'Merge pull request 1202 from feat/secondo into main'
            $r = Invoke-Cycle $script:S
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h2
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
            $r.lastOutcome.outcome | Should -Be 'aggiornato'
            $s = Get-UpdateState $script:S
            $s.installed.hash | Should -Be $h2.Substring(0, 7); $s.installed.channel | Should -Be 'main'
            $s.available | Should -BeNullOrEmpty
            $s.lastOutcome.from | Should -Be $script:S.Base0.Substring(0, 7); $s.lastOutcome.to | Should -Be $h2.Substring(0, 7)
            $launches = Get-Launches $script:S
            $launches.Count | Should -Be 3
            $launches[0] | Should -Match 'install .*copia.setup Regole=True Hook=True Pianificazione=True Radice=.*copia$'
            $launches[0] | Should -Not -Match 'Pat'
            $launches[1] | Should -Match 'giro .*copia.src WhatIf=True'
            # anche il supervisore della copia nuova, a vuoto: la verifica non e solo lo smistatore
            $launches[2] | Should -Match 'sup .*copia.src WhatIf=True'
            # la radice all installazione ha le barre in avanti, come negli hook di settings.json
            $launches[0] | Should -Match 'Radice=[A-Za-z]:/'
            $launches[0] | Should -Not -Match 'Radice=.*[\\]'
            # la disabilitazione dell'attivita e solo per il tempo dell'aggiornamento
            $global:DisableCount | Should -Be 1; $global:EnableCount | Should -Be 1
            # un messaggio, con da quale a quale versione e le PR entrate con i loro link (dal piu nuovo)
            $script:Sent.Count | Should -Be 1
            $script:Sent[0][0] | Should -Be 'aggiornato'
            $d = $script:Sent[0][1]
            $d.From | Should -Match '^main '; $d.To | Should -Match $h2.Substring(0, 7)
            @($d.Pr).Count | Should -Be 2
            $d.Pr[0].Numero | Should -Be 1202; $d.Pr[0].Title | Should -Be 'feat/secondo'
            $d.Pr[0].Url | Should -Be 'https://acme.visualstudio.com/DevOps.Agents/_git/DevOps.Agents/pullrequest/1202'
            $d.Pr[1].Numero | Should -Be 1201; $d.Pr[1].Title | Should -Be 'Primo cambio'
        }
        It 'le PR in arrivo restano nello stato finche la copia non avanza (automatico spento)' {
            Add-OriginCommit $script:S 'Merged PR 1301: Una PR' | Out-Null
            Set-Setting -Name 'automaticUpdate' -Value $false -DataFolder $script:S.Dati
            Invoke-Cycle $script:S | Out-Null
            $s = Get-UpdateState $script:S
            $s.lastOutcome.outcome | Should -Be 'daAggiornare'
            @($s.incomingPr).Count | Should -Be 1; $s.incomingPr[0].numero | Should -Be 1301
            $s.available.hash | Should -Not -BeNullOrEmpty
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $global:DisableCount | Should -Be 0
        }
        It 'senza versioni nuove non cambia niente e dice aggiornato' {
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'aggiornato'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            (Get-Launches $script:S).Count | Should -Be 0
            $script:Sent.Count | Should -Be 0
            $global:DisableCount | Should -Be 0
        }
        It 'un attivita gia disabilitata da una persona non si riabilita a fine aggiornamento' {
            $global:DisableAnswers = $false
            Add-OriginCommit $script:S 'Merged PR 1302: Altro' | Out-Null
            Invoke-Cycle $script:S | Out-Null
            $global:DisableCount | Should -Be 1
            $global:EnableCount | Should -Be 0
        }
        It 'un avviso Telegram che fallisce non annulla l aggiornamento' {
            $h = Add-OriginCommit $script:S 'Merged PR 1303: Altro'
            $r = Invoke-SuiteUpdate -Root $script:S.Copy -DataFolder $script:S.Dati -SupervisorConfig $script:SupervisorCfg -Now $script:Time -Send { throw 'telegram giu' } -Log { param($l, $m) $script:Log += "$l $m" }
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
            $r.lastOutcome.outcome | Should -Be 'aggiornato'
            ($script:Log -join "`n") | Should -Match 'telegram giu'
        }
    }

    Context 'il controllo con fetch ogni tanto' {
        It 'fra un controllo e l altro non guarda origine: un commit arrivato dopo si vede solo al controllo dovuto' {
            Invoke-Cycle $script:S | Out-Null
            $h = Add-OriginCommit $script:S 'Merged PR 1401: Dopo'
            Invoke-Cycle $script:S $script:Time.AddMinutes(10) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            Invoke-Cycle $script:S $script:Time.AddMinutes(31) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
        }
        It 'un fetch che non riesce non ferma il giro: lo stato dice l errore' {
            Invoke-G $script:S.Copy 'remote', 'set-url', 'origin', (Join-Path $TestDrive 'non-esiste.git') | Out-Null
            $r = Invoke-Cycle $script:S
            $r.checkError | Should -Match 'git fetch origin e fallito'
            (Get-UpdateState $script:S).checkError | Should -Match 'fallito'
            ($script:Log -join "`n") | Should -Match 'AVVISO'
            # il giro dopo, a origine tornata, cancella l errore
            Invoke-G $script:S.Copy 'remote', 'set-url', 'origin', $script:S.Bare | Out-Null
            $r = Invoke-Cycle $script:S $script:Time.AddMinutes(31)
            $r.checkError | Should -BeNullOrEmpty
        }
    }

    Context 'la copia non si tocca a mano' {
        It 'con una modifica locale a un file qualunque non aggiorna e riporta i file (anche un file non tracciato)' {
            Add-OriginCommit $script:S 'Merged PR 1501: Nuova' | Out-Null
            Add-Content (Join-Path $script:S.Copy 'src/Smistatore.ps1') '# modifica a mano'
            Set-File $script:S.Copy 'appunti.txt' 'miei'
            $r = Invoke-Cycle $script:S
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $r.lastOutcome.outcome | Should -Be 'modificheLocali'
            @($r.lastOutcome.file) | Should -Contain 'src/Smistatore.ps1'
            @($r.lastOutcome.file) | Should -Contain 'appunti.txt'
            (Get-Content (Join-Path $script:S.Copy 'src/Smistatore.ps1') -Raw) | Should -Match 'modifica a mano'
            $global:DisableCount | Should -Be 0
        }
        It 'la migrazione non parte se accanto a limiti.json c e un altro file modificato: limiti.json resta com e' {
            Add-OriginCommit $script:S 'Merged PR 1502: Nuova' | Out-Null
            $f = Join-Path $script:S.Copy 'config/limiti.json'
            Set-Content $f ((Get-Content $f -Raw) -replace '0\.70', '0.85')
            Set-File $script:S.Copy 'README.md' 'mio'
            Invoke-Cycle $script:S | Out-Null
            (Get-Content $f -Raw) | Should -Match '0\.85'
            Test-Path (Join-Path $script:S.Dati 'impostazioni.json') | Should -BeFalse
        }
        It 'una copia con un commit locale e origine che ne ha uno nuovo e divergente: non si tocca' {
            Set-File $script:S.Copy 'mio.txt' 'm'
            Invoke-G $script:S.Copy 'add', '-A' | Out-Null; Invoke-G $script:S.Copy 'commit', '-q', '-m', 'commit locale' | Out-Null
            $local = Invoke-G $script:S.Copy 'rev-parse', 'HEAD'
            Add-OriginCommit $script:S 'Merged PR 1503: Nuova' | Out-Null
            Invoke-G $script:S.Copy 'fetch', 'origin', '-q' | Out-Null
            # origine e copia hanno ciascuna un commit che l altra non ha: divergente
            (Invoke-Cycle $script:S).lastOutcome.outcome | Should -Be 'divergente'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $local
        }
        It 'una copia avanti (un commit in piu di origine, nessuno di meno) non si tocca: copiaAvanti' {
            Set-File $script:S.Copy 'mio.txt' 'm'
            Invoke-G $script:S.Copy 'add', '-A' | Out-Null; Invoke-G $script:S.Copy 'commit', '-q', '-m', 'commit locale' | Out-Null
            $local = Invoke-G $script:S.Copy 'rev-parse', 'HEAD'
            (Invoke-Cycle $script:S).lastOutcome.outcome | Should -Be 'copiaAvanti'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $local
            $global:DisableCount | Should -Be 0
        }
    }

    Context 'la migrazione delle modifiche locali di config (D53, punto 3)' {
        It 'weeklyQuotaThreshold 0.85 a mano in limiti.json: dopo l aggiornamento vale ancora 0.85 e il file e pulito' {
            $f = Join-Path $script:S.Copy 'config/limiti.json'
            ((Get-Content $f -Raw) -match '"weeklyQuotaThreshold": 0\.70') | Should -BeTrue
            Set-Content $f ((Get-Content $f -Raw) -replace '"weeklyQuotaThreshold": 0\.70', '"weeklyQuotaThreshold": 0.85')
            $h = Add-OriginCommit $script:S 'Merged PR 1601: Nuova'
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'aggiornato'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
            (Invoke-G $script:S.Copy 'show', 'HEAD:config/limiti.json') | Should -Match '0\.70'
            $i = Get-Settings $script:S.Dati
            $i.Limits.weeklyQuotaThreshold | Should -Be 0.85
            @($i.Limits.PSObject.Properties).Count | Should -Be 1
            (Get-Config -Root $script:S.Copy -DataFolder $script:S.Dati).Limits.weeklyQuotaThreshold | Should -Be 0.85
        }
        It 'migra anche supervisore.json, e un override gia presente non si sovrascrive' {
            $limits = Join-Path $script:S.Copy 'config/limiti.json'
            Set-Content $limits ((Get-Content $limits -Raw) -replace '"weeklyQuotaThreshold": 0\.70', '"weeklyQuotaThreshold": 0.85')
            $supervisor = Join-Path $script:S.Copy 'config/supervisore.json'
            Set-Content $supervisor ((Get-Content $supervisor -Raw) -replace '"diagnosesPerDay": 3', '"diagnosesPerDay": 1')
            Set-File $script:S.Dati 'impostazioni.json' '{ "limits": { "weeklyQuotaThreshold": 0.9 } }'
            Add-OriginCommit $script:S 'Merged PR 1602: Nuova' | Out-Null
            Invoke-Cycle $script:S | Out-Null
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
            $i = Get-Settings $script:S.Dati
            $i.Limits.weeklyQuotaThreshold | Should -Be 0.9
            $i.Supervisor.diagnosesPerDay | Should -Be 1
        }
        It 'la migrazione e definitiva: se l aggiornamento fallisce il file resta ripristinato (la versione di prima ha gia D53) e l override resta' {
            $f = Join-Path $script:S.Copy 'config/limiti.json'
            Set-Content $f ((Get-Content $f -Raw) -replace '"weeklyQuotaThreshold": 0\.70', '"weeklyQuotaThreshold": 0.85')
            Add-OriginCommit $script:S 'Merged PR 1603: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
            (Get-Content $f -Raw) | Should -Match '0\.70'
            (Get-Settings $script:S.Dati).Limits.weeklyQuotaThreshold | Should -Be 0.85
        }
        It 'un limiti.json modificato con un JSON rotto non si migra: modificheLocali e niente di perso' {
            $f = Join-Path $script:S.Copy 'config/limiti.json'
            Set-Content $f '{ rotto'
            Add-OriginCommit $script:S 'Merged PR 1604: Nuova' | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'modificheLocali'
            $r.lastOutcome.error | Should -Match 'non sono un JSON valido'
            (Get-Content $f -Raw) | Should -Match 'rotto'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $global:EnableCount | Should -Be $global:DisableCount
        }
    }

    Context 'i requisiti della versione nuova (D53, punto 5)' {
        It 'una versione nuova che chiede piu di quanto c e non si installa, e lo stato dice cosa serve' {
            Add-OriginCommit $script:S 'Merged PR 1701: Chiede di piu' @{ 'config/requisiti.json' = '{ "claude": "9.0", "powershell": "7.7", "az": "2.87" }' } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'requisitiMancanti'
            @($r.lastOutcome.list).Count | Should -Be 1
            $r.lastOutcome.list[0].name | Should -Be 'claude'; $r.lastOutcome.list[0].request | Should -Be '9.0'; $r.lastOutcome.list[0].found | Should -Be '2.1.328'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $global:DisableCount | Should -Be 0
        }
        It 'si legge il file della versione nuova, non quello della copia: il requisito che c era e stato tolto non pesa piu' {
            Add-OriginCommit $script:S 'Merged PR 1702: Altro' @{ 'note/x.txt' = 'x' } | Out-Null
            Invoke-G $script:S.Work 'rm', '-q', 'config/requisiti.json' | Out-Null
            Invoke-G $script:S.Work 'commit', '-q', '-m', 'Merged PR 1703: senza requisiti' | Out-Null; Invoke-G $script:S.Work 'push', 'origin', 'main' | Out-Null
            $h2 = Invoke-G $script:S.Work 'rev-parse', 'HEAD'
            Mock Get-InstalledVersions { @{ claude = $null; powershell = '5.1'; az = $null } } -ModuleName Aggiornamento
            Invoke-Cycle $script:S | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h2
        }
        It 'un programma che non risponde e un requisito mancante, con "non e installato"' {
            Mock Get-InstalledVersions { @{ claude = $null; powershell = '7.7.0'; az = '2.87.0' } } -ModuleName Aggiornamento
            Add-OriginCommit $script:S 'Merged PR 1704: Nuova' | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'requisitiMancanti'
            $r.lastOutcome.list[0].name | Should -Be 'claude'
        }
        It 'un requisiti.json illegibile della versione nuova e un errore, non un via libera' {
            Add-OriginCommit $script:S 'Merged PR 1705: Rotto' @{ 'config/requisiti.json' = '{ non json' } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'errore'
            $r.lastOutcome.error | Should -Match 'requisiti.json'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
    }

    Context 'le sessioni degli agenti (D53, punto 4)' {
        BeforeEach {
            $script:H = Add-OriginCommit $script:S 'Merged PR 1801: Nuova'
            Set-File $script:S.Dati 'stato.json' '{ "321": { "session": { "id": "s1", "role": "dev" } } }'
        }
        It 'con una sessione in corso aspetta, e lo scrive con da quando' {
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'inAttesaSessioni'
            $r.lastOutcome.sessioni | Should -Be 1
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $global:DisableCount | Should -Be 0
            (ConvertTo-DataUtc $r.lastOutcome.from) | Should -Be $script:Time
        }
        It 'l attesa conta dal primo giro, non da ogni giro; passate le ore lo dice nello stato e su Telegram una volta sola' {
            Invoke-Cycle $script:S | Out-Null
            $r = Invoke-Cycle $script:S $script:Time.AddHours(2)
            (ConvertTo-DataUtc $r.lastOutcome.from) | Should -Be $script:Time
            $r.lastOutcome.beyondThreshold | Should -BeFalse
            $script:Sent.Count | Should -Be 0
            $r = Invoke-Cycle $script:S $script:Time.AddHours(7)
            $r.lastOutcome.beyondThreshold | Should -BeTrue
            $script:Sent.Count | Should -Be 1
            $script:Sent[0][0] | Should -Be 'attesa'; $script:Sent[0][1].Hours | Should -Be 6
            Invoke-Cycle $script:S $script:Time.AddHours(8) | Out-Null
            $script:Sent.Count | Should -Be 1
            (Get-UpdateState $script:S).flaggedHold | Should -BeTrue
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
        It 'finite le sessioni aggiorna al giro dopo, senza aspettare il prossimo controllo con fetch' {
            Invoke-Cycle $script:S | Out-Null
            Remove-Item (Join-Path $script:S.Dati 'stato.json')
            Invoke-Cycle $script:S $script:Time.AddMinutes(5) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:H
            (Get-UpdateState $script:S).flaggedHold | Should -BeFalse
        }
        It 'un giro dello smistatore in corso (anche senza sessioni nello stato) tiene ferma la copia' {
            Remove-Item (Join-Path $script:S.Dati 'stato.json')
            Mock Get-RootDispatcherProcesses { @([pscustomobject]@{ ProcessId = 7 }) } -ModuleName Aggiornamento
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'inAttesaSessioni'
            $r.lastOutcome.processes | Should -Be 1
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
        It 'una sessione che parte fra la decisione e la disabilitazione dell attivita: ricontrolla, riabilita e aspetta' {
            Remove-Item (Join-Path $script:S.Dati 'stato.json')
            $global:Calls = 0
            Mock Get-SuiteOccupancy { $global:Calls++; [pscustomobject]@{ Sessions = $(if ($global:Calls -ge 2) { 1 } else { 0 }); Processes = 0 } } -ModuleName Aggiornamento
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'inAttesaSessioni'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $global:DisableCount | Should -Be 1; $global:EnableCount | Should -Be 1
            (Get-Launches $script:S).Count | Should -Be 0
        }
    }

    Context 'l aggiornamento automatico spento e la richiesta dalla vista (D53, punti 4 e 8)' {
        BeforeEach { Set-Setting -Name 'automaticUpdate' -Value $false -DataFolder $script:S.Dati }
        It 'senza richiesta non aggiorna; con la richiesta aggiorna e la richiesta si chiude' {
            $h = Add-OriginCommit $script:S 'Merged PR 1901: Nuova'
            Invoke-Cycle $script:S | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            Write-UpdateRequest -DataFolder $script:S.Dati
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeTrue
            Invoke-Cycle $script:S $script:Time.AddMinutes(5) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeFalse
        }
        It 'la richiesta forza il controllo con fetch anche prima dei minuti' {
            Invoke-Cycle $script:S | Out-Null
            $h = Add-OriginCommit $script:S 'Merged PR 1902: Nuova'
            Write-UpdateRequest -DataFolder $script:S.Dati
            Invoke-Cycle $script:S $script:Time.AddMinutes(2) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
        }
        It 'se aspetta le sessioni la richiesta resta, e al giro dopo che le sessioni sono finite aggiorna' {
            $h = Add-OriginCommit $script:S 'Merged PR 1903: Nuova'
            Set-File $script:S.Dati 'stato.json' '{ "1": { "session": { "id": "s" } } }'
            Write-UpdateRequest -DataFolder $script:S.Dati
            Invoke-Cycle $script:S | Out-Null
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeTrue
            Remove-Item (Join-Path $script:S.Dati 'stato.json')
            Invoke-Cycle $script:S $script:Time.AddMinutes(5) | Out-Null
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeFalse
        }
        It 'una richiesta senza niente di nuovo si chiude lo stesso' {
            Write-UpdateRequest -DataFolder $script:S.Dati
            Invoke-Cycle $script:S | Out-Null
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeFalse
        }
        It 'una richiesta che trova modifiche locali si chiude con quell esito: va ripetuta dopo aver sistemato' {
            Add-OriginCommit $script:S 'Merged PR 1904: Nuova' | Out-Null
            Set-File $script:S.Copy 'appunti.txt' 'miei'
            Write-UpdateRequest -DataFolder $script:S.Dati
            (Invoke-Cycle $script:S).lastOutcome.outcome | Should -Be 'modificheLocali'
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeFalse
        }
    }

    Context 'il canale (D53, punto 1)' {
        BeforeEach {
            Invoke-G $script:S.Work 'branch', 'develop' | Out-Null
            Invoke-G $script:S.Work 'push', '-q', 'origin', 'develop' | Out-Null
            Invoke-G $script:S.Copy 'fetch', '-q', 'origin' | Out-Null
        }
        It 'senza impostazione segue il ramo gia estratto se e develop' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'develop', 'origin/develop' | Out-Null
            Invoke-G $script:S.Work 'checkout', '-q', 'develop' | Out-Null
            Set-File $script:S.Work 'solo-develop.txt' 'd'; Invoke-G $script:S.Work 'add', '-A' | Out-Null
            Invoke-G $script:S.Work 'commit', '-q', '-m', 'Merged PR 2001: su develop' | Out-Null; Invoke-G $script:S.Work 'push', '-q', 'origin', 'develop' | Out-Null
            $hd = Invoke-G $script:S.Work 'rev-parse', 'HEAD'
            Invoke-G $script:S.Work 'checkout', '-q', 'main' | Out-Null
            $r = Invoke-Cycle $script:S
            $r.channel | Should -Be 'develop'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $hd
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'develop'
        }
        It 'con un ramo di lavoro estratto il canale e main: se e un fast-forward passa a main' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'feature/mio', 'origin/main' | Out-Null
            $h = Add-OriginCommit $script:S 'Merged PR 2002: su main'
            $r = Invoke-Cycle $script:S
            $r.channel | Should -Be 'main'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'main'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
        }
        It 'il canale delle impostazioni vince sul ramo estratto' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'develop', 'origin/develop' | Out-Null
            Set-Setting -Name 'channel' -Value 'main' -DataFolder $script:S.Dati
            $h = Add-OriginCommit $script:S 'Merged PR 2003: su main'
            $r = Invoke-Cycle $script:S
            $r.channel | Should -Be 'main'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'main'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $h
            $r.installed.channel | Should -Be 'main'
        }
        It 'se non e un fast-forward dal ramo estratto al canale non cambia ramo' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'feature/mio', 'origin/main' | Out-Null
            Set-File $script:S.Copy 'mio.txt' 'm'; Invoke-G $script:S.Copy 'add', '-A' | Out-Null; Invoke-G $script:S.Copy 'commit', '-q', '-m', 'locale' | Out-Null
            Add-OriginCommit $script:S 'Merged PR 2004: su main' | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'divergente'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'feature/mio'
        }
        It 'un aggiornamento fallito dopo il cambio di ramo torna al ramo e al commit di prima' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'develop', 'origin/develop' | Out-Null
            Set-Setting -Name 'channel' -Value 'main' -DataFolder $script:S.Dati
            Add-OriginCommit $script:S 'Merged PR 2005: rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'develop'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
        }
    }

    Context 'se la verifica fallisce torna indietro (D53, punto 6)' {
        It 'installazione che esce con errore: la copia torna al commit di prima, si reinstalla la versione di prima, il commit e scartato e Telegram lo dice' {
            $broken = Add-OriginCommit $script:S 'Merged PR 2101: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "Add-Content '$($script:S.Dati.Replace('\', '/'))/lanci.log' 'install-rotta'`nexit 1`n" }
            $r = Invoke-Cycle $script:S
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            Invoke-G $script:S.Copy 'status', '--porcelain' | Should -BeNullOrEmpty
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $r.lastOutcome.discardedCommit | Should -Be $broken
            $r.lastOutcome.error | Should -Match 'codice 1'
            $r.discarded | Should -Be $broken
            $launches = Get-Launches $script:S
            $launches | Should -Contain 'install-rotta'
            # l'ultimo lancio e la reinstallazione della versione di prima, fatta dalla copia gia tornata indietro
            $launches[-1] | Should -Match '^install .*copia.setup Regole=True Hook=True Pianificazione=True'
            @($launches | Where-Object { $_ -like 'giro*' }).Count | Should -Be 0
            $global:EnableCount | Should -Be 1
            $script:Sent.Count | Should -Be 1
            $script:Sent[0][0] | Should -Be 'fallito'
            $script:Sent[0][1].To | Should -Be $broken.Substring(0, 7)
            $script:Sent[0][1].Error | Should -Match 'codice 1'
        }
        It 'giro di prova dello smistatore che esce con errore: stesso ritorno indietro' {
            $broken = Add-OriginCommit $script:S 'Merged PR 2102: Giro rotto' @{ 'src/Smistatore.ps1' = "exit 2`n" }
            $r = Invoke-Cycle $script:S
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $r.lastOutcome.error | Should -Match 'giro di prova.*codice 2'
            $r.discarded | Should -Be $broken
        }
        It 'un processo che non finisce entro il tempo conta come un fallimento' {
            InModuleScope Aggiornamento { $script:InstallationTimeoutSeconds = 3 }
            Add-OriginCommit $script:S 'Merged PR 2103: Lenta' @{ 'setup/Install-Attrezzi.ps1' = "Start-Sleep -Seconds 60`n" } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $r.lastOutcome.error | Should -Match 'non e finito entro 3 secondi'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
        It 'il commit scartato non si riprova ai giri dopo; quando origine va oltre si riprova' {
            $broken = Add-OriginCommit $script:S 'Merged PR 2104: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" }
            Invoke-Cycle $script:S | Out-Null
            $launchesBefore = (Get-Launches $script:S).Count
            $r = Invoke-Cycle $script:S $script:Time.AddMinutes(40)
            (Get-Launches $script:S).Count | Should -Be $launchesBefore
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            $script:Sent.Count | Should -Be 1
            # il commit che sistema: origine e andata oltre
            $good = Add-OriginCommit $script:S 'Merged PR 2105: Sistemata' @{ 'setup/Install-Attrezzi.ps1' = $script:S.InstallStub }
            $r = Invoke-Cycle $script:S $script:Time.AddMinutes(80)
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $good
            $r.lastOutcome.outcome | Should -Be 'aggiornato'
        }
        It 'se la reinstallazione della versione di prima fallisce a sua volta lo dice nell errore, e la copia e comunque tornata' {
            $data = $script:S.Dati.Replace('\', '/')
            # il commit di prima esce con 1 solo se il file "rompi" c'e: cosi la reinstallazione fallisce dopo il rollback
            Set-File $script:S.Work 'setup/Install-Attrezzi.ps1' "if (Test-Path '$data/rompi') { exit 1 }`n"
            Invoke-G $script:S.Work 'add', '-A' | Out-Null; Invoke-G $script:S.Work 'commit', '-q', '-m', 'Merged PR 2106: base che si puo rompere' | Out-Null
            Invoke-G $script:S.Work 'push', '-q', 'origin', 'main' | Out-Null
            Invoke-G $script:S.Copy 'pull', '-q', '--ff-only' | Out-Null
            $base = Invoke-G $script:S.Copy 'rev-parse', 'HEAD'
            Add-OriginCommit $script:S 'Merged PR 2107: nuova' | Out-Null
            Set-Content "$data/rompi" 'x'
            $r = Invoke-Cycle $script:S
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $base
            $r.lastOutcome.error | Should -Match 'reinstallazione della versione di prima non e riuscita'
        }
    }

    Context 'le correzioni della revisione (D53)' {
        It 'C3: dopo un fallimento il giro automatico non riprova, ma Aggiorna adesso si' {
            $broken = Add-OriginCommit $script:S 'Merged PR 3001: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" }
            (Invoke-Cycle $script:S).lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $n = (Get-Launches $script:S).Count
            Invoke-Cycle $script:S $script:Time.AddMinutes(40) | Out-Null
            (Get-Launches $script:S).Count | Should -Be $n
            Write-UpdateRequest -DataFolder $script:S.Dati
            $r = Invoke-Cycle $script:S $script:Time.AddMinutes(50)
            (Get-Launches $script:S).Count | Should -BeGreaterThan $n
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $r.discarded | Should -Be $broken
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeFalse
        }
        It 'C4: con un ramo main locale che origine non contiene non passa al canale e lo dice, senza toccare niente' {
            Set-File $script:S.Copy 'mio.txt' 'm'; Invoke-G $script:S.Copy 'add', '-A' | Out-Null; Invoke-G $script:S.Copy 'commit', '-q', '-m', 'mio su main' | Out-Null
            $mainMy = Invoke-G $script:S.Copy 'rev-parse', 'HEAD'
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'feature/x', $script:S.Base0 | Out-Null
            Add-OriginCommit $script:S 'Merged PR 3002: Nuova' | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'ramoCanaleDivergente'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'feature/x'
            Invoke-G $script:S.Copy 'rev-parse', 'main' | Should -Be $mainMy
            $global:DisableCount | Should -Be 0
        }
        It 'C4: un main locale antenato di origin/main non e un ostacolo, e dopo un fallimento torna dov era' {
            Invoke-G $script:S.Copy 'checkout', '-q', '-b', 'feature/x' | Out-Null
            Add-OriginCommit $script:S 'Merged PR 3003: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            Invoke-G $script:S.Copy 'branch', '--show-current' | Should -Be 'feature/x'
            Invoke-G $script:S.Copy 'rev-parse', 'main' | Should -Be $script:S.Base0
        }
        It 'C5: se il ritorno indietro non riesce l esito e errore con dove e rimasta la copia, mai aggiornato, e parte un avviso urgente' {
            Mock Restore-PreviousCopy { throw 'git ha detto di no' } -ModuleName Aggiornamento
            $broken = Add-OriginCommit $script:S 'Merged PR 3004: Rotta' @{ 'setup/Install-Attrezzi.ps1' = "exit 1`n" }
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'errore'
            $r.lastOutcome.copyLeftAt | Should -Be $broken
            $r.lastOutcome.error | Should -Match "copia lasciata a $broken"
            $r.lastOutcome.error | Should -Match 'git ha detto di no'
            (Get-UpdateState $script:S).lastOutcome.outcome | Should -Be 'errore'
            @($script:Sent | Where-Object { $_[0] -eq 'copiaRotta' }).Count | Should -Be 1
            @($script:Sent | Where-Object { $_[0] -eq 'aggiornato' }).Count | Should -Be 0
            $r.discarded | Should -Be $broken
            $global:EnableCount | Should -Be 1
        }
        It 'C2: un mentore vivo o una diagnosi in corso aspettano come una sessione' {
            Add-OriginCommit $script:S 'Merged PR 3005: Nuova' | Out-Null
            Set-File $script:S.Dati 'stato.json' '{ "7": { "mentors": [ { "id": "m" } ] } }'
            (Invoke-Cycle $script:S).lastOutcome.outcome | Should -Be 'inAttesaSessioni'
            Remove-Item (Join-Path $script:S.Dati 'stato.json')
            Set-File $script:S.Dati 'supervisore.json' '{ "diagnosisSessions": [ { "id": "d" } ] }'
            (Invoke-Cycle $script:S $script:Time.AddMinutes(5)).lastOutcome.outcome | Should -Be 'inAttesaSessioni'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
        It 'B2: un supervisore della copia nuova che esce con errore e un fallimento della verifica' {
            Add-OriginCommit $script:S 'Merged PR 3006: Supervisore rotto' @{ 'src/Supervisore.ps1' = "exit 4`n" } | Out-Null
            $r = Invoke-Cycle $script:S
            $r.lastOutcome.outcome | Should -Be 'fallitoTornatoIndietro'
            $r.lastOutcome.error | Should -Match 'supervisore e uscito con codice 4'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
        }
    }

    Context '-DryRun non scrive niente (D53, punto 4 e il modello del supervisore)' {
        It 'dice cosa farebbe e lascia stato, copia, refs di git, attivita e richiesta come erano' {
            Invoke-Cycle $script:S | Out-Null
            Add-OriginCommit $script:S 'Merged PR 2201: Nuova' | Out-Null
            Invoke-G $script:S.Copy 'fetch', '-q', 'origin' | Out-Null
            Write-UpdateRequest -DataFolder $script:S.Dati
            $stateHash = (Get-FileHash "$($script:S.Dati)/aggiornamento.json").Hash
            $refs = Invoke-G $script:S.Copy 'for-each-ref'
            $script:Tried = @()
            $r = Invoke-Cycle $script:S $script:Time.AddMinutes(1) -DryRun
            ($script:Tried -join "`n") | Should -Match 'avanzerei main da'
            Invoke-G $script:S.Copy 'rev-parse', 'HEAD' | Should -Be $script:S.Base0
            (Get-FileHash "$($script:S.Dati)/aggiornamento.json").Hash | Should -Be $stateHash
            Invoke-G $script:S.Copy 'for-each-ref' | Should -Be $refs
            Test-Path (Get-UpdateRequestPath $script:S.Dati) | Should -BeTrue
            $global:DisableCount | Should -Be 0
            @(Get-Launches $script:S).Count | Should -Be 0
            $script:Sent.Count | Should -Be 0
        }
        It 'il controllo con fetch dovuto si dice e non si fa: i refs di origine non cambiano' {
            Add-OriginCommit $script:S 'Merged PR 2202: Nuova' | Out-Null
            $refs = Invoke-G $script:S.Copy 'for-each-ref'
            Invoke-Cycle $script:S -DryRun | Out-Null
            ($script:Tried -join "`n") | Should -Match 'git fetch origin'
            Invoke-G $script:S.Copy 'for-each-ref' | Should -Be $refs
            Test-Path "$($script:S.Dati)/aggiornamento.json" | Should -BeFalse
        }
    }
}
