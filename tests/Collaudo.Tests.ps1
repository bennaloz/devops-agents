BeforeAll {
    $script:DataBefore = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Collaudo.psm1') -Force
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:Secret = 'valore-segreto-di-prova-7731'

    # La config di config/collaudo.json con un comando docker finto: pwsh che esegue tests/finti/docker-finto.ps1
    function script:New-AcceptanceConfig([string[]]$Command = $null) {
        if (-not $Command) { $Command = @($script:Pwsh, '-NoProfile', '-File', (Join-Path $PSScriptRoot 'finti/docker-finto.ps1')) }
        [pscustomobject]@{ dockerCommand = $Command; host = 'localhost'; basePort = 21000; creationMinutes = 30; commandsMinutes = 3 }
    }
    $script:AreaEntry = [pscustomobject]@{
        repo = 'Acme.AI'; component = 'stime'
        acceptance = [pscustomobject]@{ compose = 'collaudo/stime/compose.yaml'; ports = @('WEB', 'API', 'KEYCLOAK'); url = [pscustomobject]@{ WebApp = 'WEB'; Api = 'API' } }
    }
    function script:New-Request($Data, [int]$Slot = 2, [string]$TestFile = $null) {
        New-AcceptanceRequest -Config (script:New-AcceptanceConfig) -AreaEntry $script:AreaEntry -Card 42 -Slot $Slot -Folder (Join-Path $Data 'wt') -AcceptanceFile $TestFile -DataFolder $Data
    }
}
AfterAll { $env:ATTREZZI_DATI = $script:DataBefore }

Describe 'porte, URL e variabili dello slot' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'la porta e basePort + slot*100 + indice del nome in porte' {
        $p = Get-AcceptancePorts (script:New-Request $script:D 2)
        $p['WEB'] | Should -Be 21200
        $p['API'] | Should -Be 21201
        $p['KEYCLOAK'] | Should -Be 21202
        (Get-AcceptancePorts (script:New-Request $script:D 1))['WEB'] | Should -Be 21100
    }
    It 'gli URL sono http://host:porta per i nomi di url' {
        $u = Get-AcceptanceUrl (script:New-Request $script:D 3)
        $u['WebApp'] | Should -Be 'http://localhost:21300'
        $u['Api'] | Should -Be 'http://localhost:21301'
        @($u.Keys).Count | Should -Be 2
    }
    It 'le variabili: host, una porta per nome e le chiavi del file credenziali come COLLAUDO_ piu la chiave' {
        $f = Join-Path $script:D 'cred.json'
        Set-Content $f ('{ "utente_prova": "ada", "password-prova": "' + $script:Secret + '" }')
        $v = Get-AcceptanceVariables (script:New-Request $script:D 1 $f)
        $v['COLLAUDO_HOST'] | Should -Be 'localhost'
        $v['COLLAUDO_PORTA_API'] | Should -Be '21101'
        $v['COLLAUDO_UTENTE_PROVA'] | Should -Be 'ada'
        $v['COLLAUDO_PASSWORD_PROVA'] | Should -Be $script:Secret
    }
    It 'senza il file delle credenziali ci sono solo host e porte' {
        $v = Get-AcceptanceVariables (script:New-Request $script:D 1 (Join-Path $script:D 'manca.json'))
        @($v.Keys | Where-Object { $_ -notlike 'COLLAUDO_PORTA_*' -and $_ -ne 'COLLAUDO_HOST' }).Count | Should -Be 0
    }
    It 'la richiesta salvata per il processo staccato non contiene i valori delle credenziali' {
        $f = Join-Path $script:D 'cred.json'
        Set-Content $f ('{ "password": "' + $script:Secret + '" }')
        $r = script:New-Request $script:D 1 $f
        ($r | ConvertTo-Json -Depth 6) | Should -Not -Match $script:Secret
    }
}

Describe 'Get-RigaComandoDocker: il comando e configurabile' {
    It 'con {cartella} la cartella Windows entra nel comando e la cartella di lavoro non conta' {
        $c = script:New-AcceptanceConfig @('wsl', '-d', 'Ubuntu-26.04', '--cd', '{cartella}', '--', 'docker')
        $r = Get-DockerCommandLine $c 'C:\wt\card 5' @('compose', 'ls')
        $r.File | Should -Be 'wsl'
        $r.Arguments | Should -Be @('-d', 'Ubuntu-26.04', '--cd', 'C:\wt\card 5', '--', 'docker', 'compose', 'ls')
        $r.WorkFolder | Should -BeNullOrEmpty
    }
    It 'senza {cartella} si lavora nella cartella del worktree' {
        $c = script:New-AcceptanceConfig @('docker', '--context', 'server')
        $r = Get-DockerCommandLine $c 'C:\wt\card 5' @('ps')
        $r.File | Should -Be 'docker'
        $r.Arguments | Should -Be @('--context', 'server', 'ps')
        $r.WorkFolder | Should -Be 'C:\wt\card 5'
    }
}

Describe 'Invoke-Docker: il punto unico che lancia il comando' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'riporta codice e uscita, e la scrive nel log' {
        $log = Join-Path $script:D 'x.log'
        $r = Invoke-Docker -Config (script:New-AcceptanceConfig) -Folder $script:D -Arguments @('compose', 'up') -FileLog $log
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'argomenti: compose up'
        (Get-Content $log -Raw) | Should -Match 'argomenti: compose up'
    }
    It 'un codice di uscita diverso da zero e riportato' {
        (Invoke-Docker -Config (script:New-AcceptanceConfig) -Folder $script:D -Arguments @('fallisci')).Code | Should -Be 3
    }
    It 'le variabili vanno solo al processo figlio, con WSLENV aggiornato (anche se ne esiste gia uno); il log non ha i valori' {
        $log = Join-Path $script:D 'x.log'
        $old = $env:WSLENV; $env:WSLENV = 'ALTRA/u'
        try {
            $r = Invoke-Docker -Config (script:New-AcceptanceConfig) -Folder $script:D -Arguments @('stampa-env') -FileLog $log `
                -Variables ([ordered]@{ COLLAUDO_HOST = 'localhost'; COLLAUDO_PASSWORD = $script:Secret })
            $r.Output | Should -Match 'WSLENV=ALTRA/u:COLLAUDO_HOST/u:COLLAUDO_PASSWORD/u'
            $r.Output | Should -Match 'COLLAUDO_HOST=localhost'
            $env:COLLAUDO_HOST | Should -BeNullOrEmpty
            $env:WSLENV | Should -Be 'ALTRA/u'
            (Get-Content $log -Raw) | Should -Not -Match $script:Secret
        }
        finally { $env:WSLENV = $old }
    }
    It 'oltre il tempo concesso il processo si ferma e Scaduto e vero' {
        $r = Invoke-Docker -Config (script:New-AcceptanceConfig) -Folder $script:D -Arguments @('dormi') -TimeoutMinutes 0.02
        $r.Expired | Should -BeTrue
    }
}

Describe 'Invoke-CreazioneAmbiente: down, poi up' {
    BeforeEach {
        $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null
        $script:Calls = [System.Collections.Generic.List[object]]::new()
    }
    It 'esegue down -v poi up -d --build --wait con il compose del progetto, e scrive l esito succeeded' {
        Mock Invoke-Docker -ModuleName Collaudo { $global:AcceptanceCalls.Add(@($Arguments)); [pscustomobject]@{ Code = 0; Output = 'ok'; Expired = $false } }
        $global:AcceptanceCalls = $script:Calls
        $r = script:New-Request $script:D 1
        Invoke-EnvironmentCreation $r
        $script:Calls.Count | Should -Be 2
        ($script:Calls[0] -join ' ') | Should -Be 'compose -p card-42 -f collaudo/stime/compose.yaml down -v'
        ($script:Calls[1] -join ' ') | Should -Be 'compose -p card-42 -f collaudo/stime/compose.yaml up -d --build --wait'
        (Get-Content $r.Outcome -Raw | ConvertFrom-Json).outcome | Should -Be 'succeeded'
    }
    It 'se l up fallisce l esito e failed e il log lo dice' {
        Mock Invoke-Docker -ModuleName Collaudo {
            [pscustomobject]@{ Code = $(if ($Arguments -contains 'up') { 1 } else { 0 }); Output = ''; Expired = $false }
        }
        $r = script:New-Request $script:D 1
        Invoke-EnvironmentCreation $r
        (Get-Content $r.Outcome -Raw | ConvertFrom-Json).outcome | Should -Be 'failed'
        (Get-Content $r.Log -Raw) | Should -Match 'up.*codice 1'
    }
    It 'tempo scaduto: failed' {
        Mock Invoke-Docker -ModuleName Collaudo { [pscustomobject]@{ Code = -1; Output = ''; Expired = $true } }
        $r = script:New-Request $script:D 1
        Invoke-EnvironmentCreation $r
        (Get-Content $r.Outcome -Raw | ConvertFrom-Json).outcome | Should -Be 'failed'
        (Get-Content $r.Log -Raw) | Should -Match 'scaduto'
    }
    It 'docker che non risponde (eccezione): failed, senza rilanciare' {
        Mock Invoke-Docker -ModuleName Collaudo { throw 'docker non trovato' }
        $r = script:New-Request $script:D 1
        { Invoke-EnvironmentCreation $r } | Should -Not -Throw
        (Get-Content $r.Outcome -Raw | ConvertFrom-Json).outcome | Should -Be 'failed'
        (Get-Content $r.Log -Raw) | Should -Match 'docker non trovato'
    }
}

Describe 'Start-AmbienteCollaudo e Get-EsitoAmbienteCollaudo' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'avvia un processo staccato, ricorda pid e avvio, toglie l esito vecchio e salva la richiesta' {
        $r = script:New-Request $script:D 1
        New-Item -ItemType Directory (Split-Path $r.Outcome) -Force | Out-Null
        Set-Content $r.Outcome '{ "outcome": "failed" }'
        Mock Start-Process -ModuleName Collaudo { [pscustomobject]@{ Id = 4321; StartTime = [datetime]'2026-11-26T10:00:00Z' } }
        $s = Start-AcceptanceEnvironment $r
        $s.Pid | Should -Be 4321
        $s.Startup | Should -Not -BeNullOrEmpty
        Test-Path $r.Outcome | Should -BeFalse
        Test-Path $r.RequestFile | Should -BeTrue
        Should -Invoke Start-Process -ModuleName Collaudo -Times 1 -ParameterFilter { "$ArgumentList" -match 'Collaudo-Crea.ps1' -and "$ArgumentList" -match 'card-42' }
    }
    It 'con il file di esito: completed e l esito scritto' {
        $r = script:New-Request $script:D 1
        New-Item -ItemType Directory (Split-Path $r.Outcome) -Force | Out-Null
        Set-Content $r.Outcome '{ "outcome": "succeeded" }'
        $e = Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 1 -Startup 'x'
        $e.State | Should -Be 'completed'; $e.Outcome | Should -Be 'succeeded'; $e.Log | Should -Be $r.Log
    }
    It 'senza esito e con il processo vivo: inProgress' {
        $r = script:New-Request $script:D 1
        Mock Test-StartedProcess -ModuleName Collaudo { $true }
        $e = Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 77 -Startup '2026-11-26T10:00:00Z'
        $e.State | Should -Be 'inProgress'; $e.Outcome | Should -BeNullOrEmpty
    }
    It 'senza esito e con il processo morto: completed failed' {
        $r = script:New-Request $script:D 1
        Mock Test-StartedProcess -ModuleName Collaudo { $false }
        $e = Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 77 -Startup '2026-11-26T10:00:00Z'
        $e.State | Should -Be 'completed'; $e.Outcome | Should -Be 'failed'
    }
}

Describe 'Remove-AmbienteCollaudo e Get-ProgettiCollaudo' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'butta con compose -p card-N down -v' {
        Mock Invoke-Docker -ModuleName Collaudo { [pscustomobject]@{ Code = 0; Output = ''; Expired = $false } }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Should -BeTrue
        Should -Invoke Invoke-Docker -ModuleName Collaudo -Times 1 -ParameterFilter { ($Arguments -join ' ') -eq 'compose -p card-9 down -v' }
    }
    It 'un errore o un docker che non risponde danno falso e vanno nel log, senza eccezioni' {
        Mock Invoke-Docker -ModuleName Collaudo { throw 'nessuna risposta' }
        { Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D } | Should -Not -Throw
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Should -BeFalse
        (Get-Content (Join-Path $script:D 'collaudo/card-9.log') -Raw) | Should -Match 'nessuna risposta'
    }
    It 'gli orfani: i progetti card-N letti dalle etichette dei contenitori, una volta sola' {
        Mock Invoke-Docker -ModuleName Collaudo {
            [pscustomobject]@{ Code = 0; Expired = $false; Output = "acme.collaudo=1,com.docker.compose.project=card-12,altro=x`ncom.docker.compose.project=card-12,acme.collaudo=1`ncom.docker.compose.project=card-7`ncom.docker.compose.project=altro-progetto" }
        }
        @(Get-AcceptanceProjects -Config (script:New-AcceptanceConfig) -DataFolder $script:D) | Sort-Object | Should -Be @('card-12', 'card-7')
        Should -Invoke Invoke-Docker -ModuleName Collaudo -ParameterFilter { $Arguments -contains 'label=acme.collaudo' }
    }
    It 'se docker non risponde Get-ProgettiCollaudo lancia (lo smistatore lo trasforma in un WARN)' {
        Mock Invoke-Docker -ModuleName Collaudo { throw 'nessuna risposta' }
        { Get-AcceptanceProjects -Config (script:New-AcceptanceConfig) -DataFolder $script:D } | Should -Throw '*nessuna risposta*'
    }
}

Describe 'D59, correzioni: timeout dei comandi, processo di creazione, volumi, esito della richiesta giusta' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null; $global:AcceptanceOrder = [System.Collections.Generic.List[string]]::new() }
    AfterAll { Remove-Variable AcceptanceOrder, AcceptanceTimeout -Scope Global -ErrorAction SilentlyContinue }

    It 'il down e il ps usano commandsMinutes (3), non creationMinutes (30); l up usa creationMinutes' {
        $global:AcceptanceTimeout = [ordered]@{}
        Mock Invoke-Docker -ModuleName Collaudo { $global:AcceptanceTimeout[($Arguments -join ' ')] = $TimeoutMinutes; [pscustomobject]@{ Code = 0; Output = ''; Expired = $false } }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Out-Null
        Get-AcceptanceProjects -Config (script:New-AcceptanceConfig) -DataFolder $script:D | Out-Null
        Invoke-EnvironmentCreation (script:New-Request $script:D 1)
        $global:AcceptanceTimeout['compose -p card-9 down -v'] | Should -Be 3
        $global:AcceptanceTimeout['ps -a --filter label=acme.collaudo --format {{.Labels}}'] | Should -Be 3
        $global:AcceptanceTimeout['compose -p card-42 -f collaudo/stime/compose.yaml down -v'] | Should -Be 3
        $global:AcceptanceTimeout['compose -p card-42 -f collaudo/stime/compose.yaml up -d --build --wait'] | Should -Be 30
    }

    It 'dopo il down si tolgono i volumi rimasti con l etichetta del progetto' {
        Mock Invoke-Docker -ModuleName Collaudo {
            $global:AcceptanceOrder.Add($Arguments -join ' ')
            [pscustomobject]@{ Code = 0; Expired = $false; Output = $(if ($Arguments -contains 'ls') { "vol-a`nvol-b" } else { '' }) }
        }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Should -BeTrue
        @($global:AcceptanceOrder) | Should -Be @('compose -p card-9 down -v', 'volume ls -q --filter label=com.docker.compose.project=card-9', 'volume rm vol-a vol-b')
    }
    It 'senza volumi rimasti non si chiama volume rm; se volume rm fallisce il risultato e falso' {
        Mock Invoke-Docker -ModuleName Collaudo { $global:AcceptanceOrder.Add($Arguments -join ' '); [pscustomobject]@{ Code = 0; Expired = $false; Output = '' } }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Should -BeTrue
        @($global:AcceptanceOrder | Where-Object { $_ -like 'volume rm*' }).Count | Should -Be 0
        Mock Invoke-Docker -ModuleName Collaudo { [pscustomobject]@{ Code = $(if ($Arguments -contains 'rm') { 1 } else { 0 }); Expired = $false; Output = $(if ($Arguments -contains 'ls') { 'v' } else { '' }) } }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D | Should -BeFalse
    }
    It 'gli orfani contano anche i volumi con l etichetta del progetto' {
        Mock Invoke-Docker -ModuleName Collaudo {
            [pscustomobject]@{ Code = 0; Expired = $false; Output = $(if ($Arguments -contains 'volume') { "com.docker.compose.project=card-33`ncom.docker.compose.project=altro" } else { 'com.docker.compose.project=card-12' }) }
        }
        @(Get-AcceptanceProjects -Config (script:New-AcceptanceConfig) -DataFolder $script:D | Sort-Object) | Should -Be @('card-12', 'card-33')
        Should -Invoke Invoke-Docker -ModuleName Collaudo -ParameterFilter { $Arguments -contains 'volume' -and $Arguments -contains 'label=com.docker.compose.project' }
    }

    It 'prima del down ferma il processo di creazione' {
        Mock Stop-AcceptanceProcess -ModuleName Collaudo { $global:AcceptanceOrder.Add("stop $ProcessId") }
        Mock Invoke-Docker -ModuleName Collaudo { $global:AcceptanceOrder.Add($Arguments -join ' '); [pscustomobject]@{ Code = 0; Expired = $false; Output = '' } }
        Remove-AcceptanceEnvironment -Config (script:New-AcceptanceConfig) -Project 'card-9' -DataFolder $script:D -ProcessId 321 -Startup '2026-11-26T10:00:00Z' | Out-Null
        $global:AcceptanceOrder[0] | Should -Be 'stop 321'
        $global:AcceptanceOrder[1] | Should -Be 'compose -p card-9 down -v'
    }
    It 'Stop-ProcessoCollaudo chiude davvero il processo (e solo se pid e avvio coincidono)' {
        $p = Start-Process -FilePath $script:Pwsh -ArgumentList '-NoProfile -Command Start-Sleep -Seconds 60' -WindowStyle Hidden -PassThru
        try {
            $startup = $p.StartTime.ToUniversalTime().ToString('o')
            Stop-AcceptanceProcess -ProcessId $p.Id -Startup ([datetime]::UtcNow.AddHours(-3).ToString('o'))
            $p.HasExited | Should -BeFalse
            Stop-AcceptanceProcess -ProcessId $p.Id -Startup $startup
            $p.WaitForExit(5000) | Should -BeTrue
        }
        finally { if (-not $p.HasExited) { $p.Kill($true) } }
    }

    It 'il file di esito porta l avvio del processo che lo scrive, e un esito di un altro avvio si ignora' {
        Mock Invoke-Docker -ModuleName Collaudo { [pscustomobject]@{ Code = 0; Output = ''; Expired = $false } }
        $r = script:New-Request $script:D 1
        Invoke-EnvironmentCreation $r
        $startup = [System.Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToString('o')
        (Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 1 -Startup $startup).Outcome | Should -Be 'succeeded'
        # stato di un altro avvio (la card ha ricreato l ambiente): l esito vecchio non vale
        Mock Test-StartedProcess -ModuleName Collaudo { $true }
        $e = Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 77 -Startup ([datetime]::UtcNow.AddHours(-3).ToString('o'))
        $e.State | Should -Be 'inProgress'
    }
    It 'corsa: se il processo muore subito dopo aver scritto l esito, l esito si rilegge prima di dichiarare failed' {
        $r = script:New-Request $script:D 1
        $global:RunOutcome = $r.Outcome
        Mock Test-StartedProcess -ModuleName Collaudo {
            New-Item -ItemType Directory (Split-Path $global:RunOutcome) -Force | Out-Null
            Set-Content $global:RunOutcome '{ "outcome": "succeeded" }'
            $false
        }
        $e = Get-AcceptanceEnvironmentOutcome -Card 42 -DataFolder $script:D -ProcessId 77 -Startup '2026-11-26T10:00:00Z'
        $e.State | Should -Be 'completed'; $e.Outcome | Should -Be 'succeeded'
        Remove-Variable RunOutcome -Scope Global
    }
}
