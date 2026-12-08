BeforeAll {
    # D53: Get-Config e Get-ConfigSupervisore leggono impostazioni.json dalla cartella dati: i test non devono vedere quella vera di chi li lancia.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    # I moduli si caricano prima, nello stesso modo dello script, cosi i Mock trovano i comandi da sostituire.
    foreach ($m in 'Config', 'Ado', 'Stato', 'Decisioni', 'Collaudo', 'Sessioni', 'Telegram', 'Worktree', 'Card') {
        Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Global
    }
    $script:Script = Join-Path $PSScriptRoot '../src/Smistatore.ps1'
    . (Join-Path $PSScriptRoot 'finti/Radice.ps1')
    $script:Cfg = Get-Config
    $script:Area = 'DevOps.Agents\AI\Stime'   # l'area che sta in config/mappa.json
    $script:UnknownArea = 'DevOps.Agents\Altro\Area'

    function St([string]$Key) { $script:Cfg.States.$Key }

    # Di norma assegnata all'utente dello smistatore (u-ric): solo le sue card avanzano (spec, sezione 19).
    function New-FakeCard($Id, [string]$Key, $Tag = $null, $Area = $script:Area, $Tokens = 0, $Minutes = 0, $Assigned = 'u-ric') {
        if ($null -eq $Tag) { $Tag = @($script:Cfg.States.tagAgents) }
        [pscustomobject]@{
            Id = [int]$Id; Revision = 10; Type = 'User Story'; Title = "Titolo della card $Id"; Description = 'd'; Criteria = 'c'
            State = (St $Key); Tag = @($Tag); Area = $Area; CreatedBy = [pscustomobject]@{ Id = 'u-rich'; Name = 'Richiedente' }
            AssignedTo = $(if ($Assigned) { [pscustomobject]@{ Id = $Assigned; Name = "Nome di $Assigned" } } else { $null })
            TotalConsumption = [int64]$Tokens; AgentMinutes = [int64]$Minutes
        }
    }
    # Storia con l'ingresso nello stato corrente fatto da Titolare (rev 20) o da altri.
    function New-FakeHistory([string]$Key, [string]$Who = 'u-ric') {
        @(
            [pscustomobject]@{ Revision = 1; From = $null; To = (St 'draft'); Who = $Who; WhoName = 'x'; When = '2026-11-01T08:00:00Z' }
            [pscustomobject]@{ Revision = 20; From = (St 'draft'); To = (St $Key); Who = $Who; WhoName = 'x'; When = '2026-11-01T09:00:00Z' }
        )
    }
    function New-FakeOutcome([bool]$Finished, $Outcome = $null, [bool]$Failure = $false, $Last = $null, $Text = 'testo', $Events = 3, $Denied = @(), $Lessons = @()) {
        [pscustomobject]@{
            Finished = $Finished; Error = $Failure; Outcome = $Outcome; Lessons = @($Lessons); Text = $Text; LastEvent = $Last; Events = $Events; Turns = 4; DurationMs = 125000; Denied = @($Denied)
            TokenIn = 10; TokenOut = 200; CacheReads = 3000; CacheWrites = 400
        }
    }
    function Set-DepartureState($Data, $Entries) {
        $st = @{}
        foreach ($k in $Entries.Keys) {
            $v = Get-CardState -State $st -Id ([int]$k)
            foreach ($c in $Entries[$k].Keys) { $v[$c] = $Entries[$k][$c] }
        }
        Save-State -State $st -Path (Join-Path $Data 'stato.json')
    }
    function Get-FinalState($Data) { Get-State -Path (Join-Path $Data 'stato.json') }
    function Invoke-Cycle { param($Data, [hashtable]$Parameters = @{}) if (-not $Parameters.ContainsKey('PatInfoPath')) { $Parameters['PatInfoPath'] = Join-Path $Data 'nessun-pat-info.json' }; & $script:Script -DataFolder $Data @Parameters *>&1 | Out-String }
    # Il commento con cui il responsabile sceglie i parametri del deploy in Test (D43), come lo scrive card.ps1 deploy.
    function New-DeployComment($Id, [string[]]$Parameters) {
        [pscustomobject]@{ Id = $Id; Author = 'Titolare'; When = '2026-11-01T08:30:00Z'
            Text = "[responsabile] $(ConvertTo-DeployCommentText -Parameters $Parameters -Why 'il recinto della card')`n`n— scritto da Claude (responsabile)" }
    }
    # Il commento con cui il responsabile della card di chiusura scrive una correzione (D52, gruppo 5), come lo scrive card.ps1 correzione.
    function New-CorrectionComment($Id, [string]$Kind = 'tecnico', [string]$Title = 'Il totale non somma') {
        $body = ConvertTo-CorrectionCommentText -Type $Kind -Title $Title -Description 'Il totale ignora le righe scontate.'
        [pscustomobject]@{ Id = $Id; Author = 'Titolare'; When = '2026-11-02T11:00:00Z'; Text = "[responsabile] $body`n`n— scritto da Claude (responsabile)" }
    }
    function New-SessionInProgress([string]$Role = 'responsabile', [string]$Id = 'sid-1') {
        @{ id = $Id; pid = 4242; startup = '2026-11-16T08:00:00.0000000Z'; role = $Role; start = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o'); isResumed = $false; folder = 'C:/x'; model = 'opus'; effort = 'high' }
    }
}

Describe 'Smistatore: un giro' {
    BeforeEach {
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Data | Out-Null
        $script:OkFolder = Join-Path $TestDrive 'wt-ok'   # un worktree che esiste, per le card che ne hanno uno
        New-Item -ItemType Directory $script:OkFolder -Force | Out-Null
        $global:World = @{
            Cards = @(); Comments = @{}; History = @{}; Pr = @{}; Run = @{}; Outcomes = @{}; Task = @{}
            DeployParameters = @('deployStime', 'deployDatabases')   # i booleani deploy* dello YAML della pipeline sul ramo
        }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { @($global:World.Cards | ForEach-Object { if (-not $_.PSObject.Properties['ParentId']) { $_ | Add-Member -NotePropertyName ParentId -NotePropertyValue 1 }; $_ }) }; Mock Get-OpenAdoFeatures { @([pscustomobject]@{ Id = 1; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; Rank = $null }) }; Mock Get-AdoFeature { [pscustomobject]@{ Id = 1; Type = 'Feature'; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @() } } -ParameterFilter { $Id -eq 1 }; Mock Get-AdoFeatureChildren { @() } -ParameterFilter { @($ChildrenIds).Count -eq 0 }
        Mock Get-AdoCard { param($Id) $global:World.Cards | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
        Mock Get-AdoComments { param($Id, $DopoId = 0) @($global:World.Comments["$Id"] | Where-Object { $null -ne $_ -and $_.Id -gt $DopoId }) }
        Mock Get-AdoStateHistory { param($Id) @($global:World.History["$Id"]) }
        Mock Get-AdoTaskChildren { param($CardId) @($global:World.Task["$CardId"] | Where-Object { $null -ne $_ }) }
        Mock Get-AdoCardPredecessors { param($CardId) if ($global:World.ContainsKey('Predecessors')) { @($global:World.Predecessors["$CardId"] | Where-Object { $null -ne $_ }) } else { @() } }
        Mock Get-AdoPr { param($Project, $Repo, $Branch, [switch]$AlsoCompleted) $global:World.Pr[$Branch] }
        Mock Get-AdoRun { param($Project, $RunId) $global:World.Run["$RunId"] }
        Mock Set-AdoCard { 55 }
        Mock Add-AdoComment { 900 }
        Mock New-AdoPr { 77 }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = [bool]$Resume } }
        Mock Get-SessionOutcome { param($Id) $global:World.Outcomes[$Id] }
        Mock Stop-Session { }
        Mock New-WorktreeCard { [pscustomobject]@{ Folder = $global:WtFolder; Branch = 'feature/5-titolo-della-card' } }
        Mock Remove-WorktreeCard { [pscustomobject]@{ DeletedBranch = $true } }
        Mock Start-AdoDeployTest { 555 }
        Mock Get-AdoDeployParameters { param($Project, $PipelineId, $Branch) @($global:World.DeployParameters) }
        Mock Complete-AdoPr { }
        Mock Test-AliveSession { $true }
        Mock Send-TelegramNotice { $true }
        Mock Set-AdoTaskState { 1 }
        Mock New-WorktreeFromRemote { [pscustomobject]@{ Folder = $global:WtFolder; Branch = 'feature/5-lavoro-del-collega' } }
        # il worktree come lo trova un ruolo in sola lettura alla partenza; i test sul controllo cambiano quello di dopo
        Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'aaa1111aaa'; state = ''; diff = '' } }
    }

    Context 'un ruolo in sola lettura non cambia il worktree della card' {
        BeforeEach {
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            $global:World.History['5'] = New-FakeHistory 'inReview'
            $script:InProgress = New-SessionInProgress 'reviewer' 'sid-r'
            $script:InProgress['folder'] = $script:OkFolder
            $script:InProgress['fingerprint'] = @{ branch = 'feature/5-x'; head = 'aaa1111aaa'; state = ''; diff = '' }
            $script:ReviewState = @{ session = $script:InProgress; lastRole = 'reviewer'; branch = 'feature/5-x'; folder = $script:OkFolder }
        }

        It 'reviewer parte con l impronta del worktree salvata nella sessione' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-WorktreeFingerprint -Times 1 -Exactly -ParameterFilter { $Folder -eq $script:OkFolder }
            (Get-FinalState $script:Data)['5']['session']['fingerprint']['head'] | Should -Be 'aaa1111aaa'
        }

        It 'dev scrive per mestiere: parte senza impronta' {
            $global:WtFolder = $script:OkFolder
            $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
            $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' }
            Should -Invoke Get-WorktreeFingerprint -Times 0 -Exactly
        }

        It 'responsabile senza worktree lavora nella copia principale, che non e nostra: parte senza impronta' {
            $global:World.Cards = @(New-FakeCard 5 'new')
            $global:World.History['5'] = New-FakeHistory 'new'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' }
            Should -Invoke Get-WorktreeFingerprint -Times 0 -Exactly
        }

        It 'la riserva superata ferma i lanci; con il bypass in soglia-quota.json della cartella dati la sessione parte (e non si legge il file reale)' {
            $global:World.Cards = @(New-FakeCard 5 'new')
            $global:World.History['5'] = New-FakeHistory 'new'
            $reset = (Get-Date).ToUniversalTime().AddDays(2).ToString('o')
            Save-Quota -Quota @{ sevenDay = @{ utilization = 0.95; resetsAt = $reset } } -Path (Join-Path $script:Data 'quota.json')
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 0 -Exactly
            Save-QuotaThreshold -Override @{ threshold = $null; ignoreReserve = $true; fino = $reset; set = (Get-Date).ToUniversalTime().ToString('o') } -Path (Get-DefaultQuotaThresholdPath $script:Data)
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' }
        }

        It 'con il bypass la pausa dopo il limite di token ferma lo stesso i lanci' {
            $global:World.Cards = @(New-FakeCard 5 'new')
            $global:World.History['5'] = New-FakeHistory 'new'
            $reset = (Get-Date).ToUniversalTime().AddDays(2).ToString('o')
            Save-Quota -Quota @{ sevenDay = @{ utilization = 0.95; resetsAt = $reset }; pauseUntil = (Get-Date).ToUniversalTime().AddHours(2).ToString('o') } -Path (Join-Path $script:Data 'quota.json')
            Save-QuotaThreshold -Override @{ threshold = $null; ignoreReserve = $true; fino = $reset; set = (Get-Date).ToUniversalTime().ToString('o') } -Path (Get-DefaultQuotaThresholdPath $script:Data)
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }
        It 'reviewer che chiude con superata ma ha fatto un commit: card in on-hold con cosa e cambiato, la card non avanza' {
            Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'bbb2222bbb'; state = ''; diff = '' } }
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'superata'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Text -match 'sola lettura' -and $Text -match 'aaa1111' -and $Text -match 'bbb2222' -and $Mention -eq 'u-ric'
            }
            $s = (Get-FinalState $script:Data)['5']
            $s['session'] | Should -BeNullOrEmpty
            $s['onHoldFor'] | Should -Be 'sessione'
            # quello che la sessione ha detto resta scritto, e i consumi si registrano lo stesso
            $s['lastSession']['reviewer']['outcome'] | Should -Be 'superata'
            @(Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl')).Count | Should -Be 1
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $Id -eq 5 -and $State }
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
        }

        It 'reviewer che ha fatto un commit e poi trova il limite della quota: on-hold di D39, niente pausa con ripresa (D51)' {
            Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'bbb2222bbb'; state = ''; diff = '' } }
            Mock Test-AliveSession { $false }
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            $reset = (Get-Date).ToUniversalTime().AddHours(2)
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Quota @{ five_hour = @{ Utilization = 1.0; ResetsAt = $reset } }
            $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $reset }
            $global:World.Outcomes['sid-r'] = $e
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'sola lettura' }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'sessione'
        }

        It 'reviewer che lascia il worktree com era prosegue come prima' {
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'superata'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Add-AdoComment -Times 0 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'sola lettura' }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'Sessione sid-r finita' }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Not -Be 'sessione'
        }

        It 'una sessione avviata prima del controllo (senza impronta nello stato) si chiude come prima' {
            $script:InProgress.Remove('fingerprint')
            Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'bbb2222bbb'; state = ''; diff = '' } }
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'superata'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Add-AdoComment -Times 0 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'sola lettura' }
        }

        It 'reviewer morto senza risultato dopo aver cambiato il worktree: il motivo dell on-hold dice anche questo' {
            Mock Test-AliveSession { $false }
            Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'aaa1111aaa'; state = '?? appunti.txt'; diff = '' } }
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match 'terminata senza dare un risultato' -and $Text -match 'sola lettura' -and $Text -match 'appunti\.txt'
            }
        }

        It 'se il worktree non si riesce a leggere a fine sessione la card va in on-hold: il controllo non salta in silenzio' {
            Mock Get-WorktreeFingerprint { throw 'git status e fallito' }
            Set-DepartureState $script:Data @{ '5' = $script:ReviewState }
            $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'superata'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'sola lettura' -and $Text -match 'git status e fallito' }
        }
    }

    Context 'il registro dell apprendimento (D46): blocchi e on-hold' {
        BeforeEach {
            $script:Reg = Join-Path $script:Data 'registro-apprendimento.jsonl'
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            $sess = New-SessionInProgress 'dev' 'sid-d'; $sess['folder'] = $script:OkFolder
            Set-DepartureState $script:Data @{ '5' = @{ session = $sess; lastRole = 'dev'; branch = 'feature/5-x'; folder = $script:OkFolder } }
        }

        It 'una sessione di ruolo che chiude con <Esito> lascia una riga blocco, con il suo testo come motivo' -ForEach @(
            @{ Outcome = 'bloccato' }
            @{ Outcome = 'bivio' }
        ) {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true $Outcome $false $null 'Non so quale libreria usare'
            Invoke-Cycle $script:Data | Out-Null
            $r = @(Get-Content $script:Reg | ConvertFrom-Json)
            $r.Count | Should -Be 1
            $r[0].type | Should -Be 'blocco'
            $r[0].card | Should -Be 5
            $r[0].repo | Should -Be 'Acme.AI'
            $r[0].role | Should -Be 'dev'
            $r[0].reason | Should -Match 'Non so quale libreria usare'
        }

        It 'una sessione che chiude con fatto non lascia niente nel registro' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto'
            Invoke-Cycle $script:Data | Out-Null
            Test-Path $script:Reg | Should -BeFalse
        }

        It 'una sessione fallita non e un blocco: il registro non ha righe blocco' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'bloccato' $true
            Invoke-Cycle $script:Data | Out-Null
            @(if (Test-Path $script:Reg) { Get-Content $script:Reg | ConvertFrom-Json | Where-Object { $_.type -eq 'blocco' } }).Count | Should -Be 0
        }

        It 'la card messa in on-hold lascia una riga onHold con l ultimo ruolo e il testo del motivo' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto' $true
            Invoke-Cycle $script:Data | Out-Null
            $r = @(Get-Content $script:Reg | ConvertFrom-Json | Where-Object { $_.type -eq 'onHold' })
            $r.Count | Should -Be 1
            $r[0].card | Should -Be 5
            $r[0].repo | Should -Be 'Acme.AI'
            $r[0].role | Should -Be 'dev'
            $r[0].reason | Should -Match 'La sessione di dev e fallita'
        }

        It 'con -WhatIf non si scrive niente nel registro' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'bloccato'
            Invoke-Cycle $script:Data @{ WhatIf = $true } | Out-Null
            Test-Path $script:Reg | Should -BeFalse
        }
    }

    Context 'la memoria dei ruoli nel lancio di una sessione (D46)' {
        It 'passa il repo della card a Start-SessioneRuolo: senza, la sessione parte senza le sue lezioni' {
            $global:WtFolder = $script:OkFolder
            $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
            $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Repo -eq 'Acme.AI' }
        }

        It 'gli avvisi della memoria finiscono nel log come WARN, e la sessione parte lo stesso' {
            $global:WtFolder = $script:OkFolder
            $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
            $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
            Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false; MemoryNotices = @('fetch fallito, rete giu') } }
            $out = Invoke-Cycle $script:Data
            $out | Should -Match 'WARN card 5: memoria dei ruoli, dev parte senza il suo meglio: fetch fallito, rete giu'
            (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-nuova'
        }
    }

    Context 'il mentore in -WhatIf (D46)' {
        It 'LanciaMentore si stampa con i suoi campi e non scrive niente' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'responsabile'; lastSession = @{ responsabile = @{ id = 'r1'; outcome = 'fatto'; reason = 'bloccato'; end = '2026-11-01T10:00:00Z'; text = 'Usa la libreria X' } } } }
            $out = Invoke-Cycle $script:Data @{ WhatIf = $true }
            $out | Should -Match 'LanciaMentore'
            $out | Should -Match 'Trigger=decisione'
            $out | Should -Match 'Key=decisione@r1'
            Test-Path (Join-Path $script:Data 'registro-apprendimento.jsonl') | Should -BeFalse
        }
    }

    Context 'il mentore (D46): lancio, chiusura, registro dell apprendimento' {
        BeforeEach {
            $script:RegApp = Join-Path $script:Data 'registro-apprendimento.jsonl'
            $script:RegSes = Join-Path $script:Data 'registro-sessioni.jsonl'
            # una persona commenta una card In review: parte il solo mentore, nessun ruolo (vedi Decisioni, innesco commento)
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            $global:World.History['5'] = New-FakeHistory 'inReview'
            $global:World.Comments['5'] = @([pscustomobject]@{ Id = 31; Author = 'Anna'; Text = 'Fai cosi'; When = '2026-11-02T09:00:00Z' })
            Mock Start-RoleSession { [pscustomobject]@{ Id = "sid-$Role"; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = [bool]$Resume } }
            $script:AreaEntry = Find-MapEntry -Map $script:Cfg.Map -Area $script:Area
        }

        It 'lancia il mentore in una cartella sua sotto la cartella dati, con card, repo, ruoli, correttore, innesco, il percorso di memoria.ps1 e della copia principale; il testo e l allegato' {
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            $mentorsDir = Join-Path $script:Data 'mentori'
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
                $Role -eq 'mentore' -and $Card -eq 5 -and $Folder.StartsWith($mentorsDir) -and $Folder -ne $script:OkFolder -and $Attachment -eq 'Anna: Fai cosi' -and -not $Repo -and
                $Message -match 'Card 5 nel repo Acme\.AI' -and $Message -match 'responsabile' -and $Message -match 'persona' -and $Message -match 'commento' -and
                $Message -match 'src[\\/]memoria\.ps1' -and $Message.Contains($script:AreaEntry.folder)
            }
        }

        It 'la cartella del mentore esiste vuota al lancio ed e la stessa con o senza worktree; resta in mentori per toglierla alla chiusura' {
            $global:LaunchAction = @{}
            Mock Start-RoleSession {
                $global:LaunchAction.Exists = Test-Path -LiteralPath $Folder; $global:LaunchAction.Folder = $Folder
                $global:LaunchAction.Empty = @(Get-ChildItem -LiteralPath $Folder -Force).Count -eq 0
                [pscustomobject]@{ Id = "sid-$Role"; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false }
            }
            Set-DepartureState $script:Data @{ '5' = @{ lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            $global:LaunchAction.Exists | Should -BeTrue
            $global:LaunchAction.Empty | Should -BeTrue
            $global:LaunchAction.Folder | Should -BeLike (Join-Path $script:Data 'mentori/*')
            $global:LaunchAction.Folder | Should -Not -Be $script:AreaEntry.folder
            (Get-FinalState $script:Data)['5']['mentors'][0]['folder'] | Should -Be $global:LaunchAction.Folder
            Remove-Variable LaunchAction -Scope Global
        }

        It 'non tocca la sessione della card, l ultimo ruolo, l ultima sessione, l attesa; tiene la sua in mentori e la chiave in doneMentors' {
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data | Out-Null
            $s = (Get-FinalState $script:Data)['5']
            $s['session'] | Should -BeNullOrEmpty
            $s['lastRole'] | Should -Be 'dev'
            @($s['lastSession'].Keys) | Should -Be @('dev')
            $s['lastSession']['dev']['id'] | Should -Be 'd1'
            $s['onHoldFor'] | Should -BeNullOrEmpty
            @($s['mentors']).Count | Should -Be 1
            $s['mentors'][0]['id'] | Should -Be 'sid-mentore'
            $s['mentors'][0]['pid'] | Should -Be 5151
            $s['mentors'][0]['role'] | Should -Be 'mentore'
            $s['mentors'][0]['model'] | Should -Be 'opus'
            $s['mentors'][0]['start'] | Should -Not -BeNullOrEmpty
            @($s['doneMentors']) | Should -Be @('commento@31')
        }

        It 'una riga correzione nel registro dell apprendimento, per il ruolo istruito, con innesco e correttore' {
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            $r = @(Get-Content $script:RegApp | ConvertFrom-Json | Where-Object { $_.type -eq 'correzione' })
            $r.Count | Should -Be 1
            $r[0].card | Should -Be 5
            $r[0].repo | Should -Be 'Acme.AI'
            $r[0].role | Should -Be 'responsabile'
            $r[0].reason | Should -Match 'commento'
            $r[0].reason | Should -Match 'persona'
        }

        It 'una correzione per piu ruoli lascia una riga correzione per ciascuno' {
            # Human test -> In development: correggono collaudatore e reviewer; dev riparte sul worktree della card
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = @(
                [pscustomobject]@{ Revision = 1; From = $null; To = (St 'draft'); Who = 'u-ric'; WhoName = 'x'; When = '2026-11-01T08:00:00Z' }
                [pscustomobject]@{ Revision = 15; From = (St 'automatedTest'); To = (St 'humanTest'); Who = 'u-ric'; WhoName = 'x'; When = '2026-11-01T08:30:00Z' }
                [pscustomobject]@{ Revision = 20; From = (St 'humanTest'); To = (St 'inDevelopment'); Who = 'u-rich'; WhoName = 'x'; When = '2026-11-01T09:00:00Z' }
            )
            $global:World.Comments['5'] = @([pscustomobject]@{ Id = 31; Author = 'Anna'; Text = 'Il pulsante non fa niente'; When = '2026-11-02T09:00:00Z' })
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'responsabile' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'mentore' -and $Message -match 'collaudatore' -and $Message -match 'reviewer' }
            $r = @(Get-Content $script:RegApp | ConvertFrom-Json | Where-Object { $_.type -eq 'correzione' -and $_.reason -match 'provaUmana' })
            @($r.role | Sort-Object) | Should -Be @('collaudatore', 'reviewer')
        }

        It 'il giro dopo non lo rilancia: la chiave e fra i fatti, anche con il mentore ancora in corso' {
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'mentore' }
            @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 1
        }


        It 'se il lancio fallisce: la chiave non resta fra i fatti, la card non va in on-hold, nessuna riga correzione; al giro dopo riprova' {
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev' } }
            Mock Start-RoleSession { throw 'claude non parte' }
            $out = Invoke-Cycle $script:Data
            $out | Should -Match 'claude non parte'
            @(Get-ChildItem -LiteralPath (Join-Path $script:Data 'mentori') -Force -ErrorAction SilentlyContinue).Count | Should -Be 0 -Because 'la cartella di un lancio fallito non resta'
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
            $s = (Get-FinalState $script:Data)['5']
            @($s['doneMentors']).Count | Should -Be 0
            @($s['mentors']).Count | Should -Be 0
            $s['onHoldFor'] | Should -BeNullOrEmpty
            Test-Path $script:RegApp | Should -BeFalse
            Mock Start-RoleSession { [pscustomobject]@{ Id = "sid-$Role"; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false } }
            Invoke-Cycle $script:Data | Out-Null
            # due chiamate in tutto: quella fallita del primo giro e quella riuscita del secondo
            Should -Invoke Start-RoleSession -Times 2 -Exactly -ParameterFilter { $Role -eq 'mentore' }
            @((Get-FinalState $script:Data)['5']['doneMentors']) | Should -Be @('commento@31')
            @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 1
        }

        Context 'a fine sessione' {
            BeforeEach {
                $global:World.Cards = @(New-FakeCard 5 'inReview' -Tokens 100 -Minutes 5)
                $global:World.Comments['5'] = @()
                $m = New-SessionInProgress 'mentore' 'sid-m'
                $script:MentorState = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; mentors = @($m); doneMentors = @('commento@31') }
            }

            It 'un mentore finito: riga in registro-sessioni con ruolo mentore, consumi sommati alla card, esce da mentori, la card non cambia' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $true 'fatto'
                Invoke-Cycle $script:Data | Out-Null
                $lines = @(Get-Content $script:RegSes | ConvertFrom-Json)
                $lines.Count | Should -Be 1
                $lines[0].role | Should -Be 'mentore'
                $lines[0].session | Should -Be 'sid-m'
                $lines[0].card | Should -Be 5
                $lines[0].tokenOut | Should -Be 200
                $lines[0].outcome | Should -Be 'fatto'
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Fields['Custom.TotalTokens'] -eq 3710 -and $Fields['Custom.AgentMinutes'] -eq 8 }
                $s = (Get-FinalState $script:Data)['5']
                @($s['mentors']).Count | Should -Be 0
                @($s['doneMentors']) | Should -Be @('commento@31')
                $s['lastRole'] | Should -Be 'dev'
                $s['lastSession'].Count | Should -Be 0
                $s['onHoldFor'] | Should -BeNullOrEmpty
                Should -Invoke Add-AdoComment -Times 0 -Exactly -ParameterFilter { $Text -match 'Sessione sid-m' }
            }

            It 'un mentore ancora in corso resta in mentori e non lascia righe' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $false $null $false (Get-Date).ToUniversalTime()
                Invoke-Cycle $script:Data | Out-Null
                Test-Path $script:RegSes | Should -BeFalse
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 1
            }

            It 'un mentore fallito si registra come errore, esce da mentori e la card non va in on-hold' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                Mock Test-AliveSession { $false }   # un result senza ESITO con il processo vivo e una pausa, non la fine
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $true $null $true
                Invoke-Cycle $script:Data | Out-Null
                (Get-Content $script:RegSes | ConvertFrom-Json).outcome | Should -Be 'errore'
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 0
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
                (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -BeNullOrEmpty
            }

            It 'un mentore morto senza risultato si registra come errore e sparisce da mentori, senza on-hold' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                Mock Test-AliveSession { $false }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $false $null $false $null 'x' 0
                Invoke-Cycle $script:Data | Out-Null
                (Get-Content $script:RegSes | ConvertFrom-Json).outcome | Should -Be 'errore'
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 0
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
            }

            It 'un mentore in silenzio oltre il limite si ferma, si registra come silenzio e sparisce da mentori' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $false $null $false (Get-Date).ToUniversalTime().AddMinutes(-600)
                Invoke-Cycle $script:Data | Out-Null
                Should -Invoke Stop-Session -Times 1 -Exactly
                (Get-Content $script:RegSes | ConvertFrom-Json).outcome | Should -Be 'silenzio'
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 0
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
            }

            It 'un mentore finito toglie la sua cartella; una cartella fuori da mentori nella cartella dati non si tocca mai' {
                $mine = Join-Path $script:Data 'mentori/m1'; New-Item -ItemType Directory $mine -Force | Out-Null
                $m = New-SessionInProgress 'mentore' 'sid-m'; $m['folder'] = $mine
                Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; mentors = @($m) } }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $true 'fatto'
                Invoke-Cycle $script:Data | Out-Null
                Test-Path $mine | Should -BeFalse

                $others = Join-Path $TestDrive 'non-mia'; New-Item -ItemType Directory $others -Force | Out-Null
                $m2 = New-SessionInProgress 'mentore' 'sid-m2'; $m2['folder'] = $others
                Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; mentors = @($m2) } }
                $global:World.Outcomes['sid-m2'] = New-FakeOutcome $true 'fatto'
                Invoke-Cycle $script:Data | Out-Null
                Test-Path $others | Should -BeTrue
            }

            It 'due mentori finiti e il secondo si chiude con un errore: il primo e gia fuori da mentori, il giro dopo non lo registra due volte' {
                $m1 = New-SessionInProgress 'mentore' 'sid-m1'; $m2 = New-SessionInProgress 'mentore' 'sid-m2'
                Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; mentors = @($m1, $m2) } }
                $global:World.Outcomes['sid-m1'] = New-FakeOutcome $true 'fatto'
                $global:World.Outcomes['sid-m2'] = New-FakeOutcome $true 'fatto'
                Mock Get-SessionOutcome { param($Id) if ($Id -eq 'sid-m2') { throw 'uscita illeggibile' }; $global:World.Outcomes[$Id] }
                Invoke-Cycle $script:Data | Out-Null
                @((Get-FinalState $script:Data)['5']['mentors'] | ForEach-Object { $_['id'] }) | Should -Be @('sid-m2')
                Mock Get-SessionOutcome { param($Id) $global:World.Outcomes[$Id] }
                Invoke-Cycle $script:Data | Out-Null
                $lines = @(Get-Content $script:RegSes | ConvertFrom-Json)
                @($lines | Where-Object { $_.session -eq 'sid-m1' }).Count | Should -Be 1
                @($lines | Where-Object { $_.session -eq 'sid-m2' }).Count | Should -Be 1
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 0
            }

            It 'la card ceduta con un mentore ancora vivo: la voce di stato si toglie e il log dice che i suoi consumi non arriveranno sulla card' {
                $global:World.Cards = @(New-FakeCard 5 'inReview' -Assigned 'u-collega')
                Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; mentors = @(New-SessionInProgress 'mentore' 'sid-m') } }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $false $null $false (Get-Date).ToUniversalTime()
                $out = Invoke-Cycle $script:Data
                $out | Should -Match 'WARN card 5: .*sid-m.*consumi'
                (Get-FinalState $script:Data).Contains('5') | Should -BeFalse
                Should -Invoke Stop-Session -Times 0 -Exactly
            }

            It 'con -WhatIf non chiude niente: il mentore resta, niente righe' {
                Set-DepartureState $script:Data @{ '5' = $script:MentorState }
                $global:World.Outcomes['sid-m'] = New-FakeOutcome $true 'fatto'
                Invoke-Cycle $script:Data @{ WhatIf = $true } | Out-Null
                Test-Path $script:RegSes | Should -BeFalse
                @((Get-FinalState $script:Data)['5']['mentors']).Count | Should -Be 1
            }
        }
    }

    Context 'lezioneApplicata (D46)' {
        BeforeEach {
            $script:RegApp = Join-Path $script:Data 'registro-apprendimento.jsonl'
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            $sess = New-SessionInProgress 'dev' 'sid-d'; $sess['folder'] = $script:OkFolder
            Set-DepartureState $script:Data @{ '5' = @{ session = $sess; lastRole = 'dev'; branch = 'feature/5-x'; folder = $script:OkFolder } }
        }

        It 'ogni riga LEZIONE del testo finale diventa una riga del registro, con ruolo, card, repo e id' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto' $false $null 'Fatto.' 3 @() @('dev-003', 'dev-004')
            Invoke-Cycle $script:Data | Out-Null
            $r = @(Get-Content $script:RegApp | ConvertFrom-Json | Where-Object { $_.type -eq 'lezioneApplicata' })
            $r.Count | Should -Be 2
            @($r.lesson) | Should -Be @('dev-003', 'dev-004')
            $r[0].role | Should -Be 'dev'
            $r[0].card | Should -Be 5
            $r[0].repo | Should -Be 'Acme.AI'
        }

        It 'la riga porta l esito della sessione in cui la lezione e stata applicata (finito, bloccato, bivio)' {
            foreach ($e in 'finito', 'bloccato', 'bivio') {
                Remove-Item $script:RegApp -ErrorAction SilentlyContinue
                $sess = New-SessionInProgress 'dev' 'sid-d'; $sess['folder'] = $script:OkFolder
                Set-DepartureState $script:Data @{ '5' = @{ session = $sess; lastRole = 'dev'; branch = 'feature/5-x'; folder = $script:OkFolder } }
                $global:World.Outcomes['sid-d'] = New-FakeOutcome $true $e $false $null 'Fatto.' 3 @() @('dev-003')
                Invoke-Cycle $script:Data | Out-Null
                $r = @(Get-Content $script:RegApp | ConvertFrom-Json | Where-Object { $_.type -eq 'lezioneApplicata' })
                $r.Count | Should -Be 1
                $r[0].outcome | Should -Be $e
            }
        }
        It 'senza righe LEZIONE il registro non ha righe lezioneApplicata' {
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto'
            Invoke-Cycle $script:Data | Out-Null
            Test-Path $script:RegApp | Should -BeFalse
        }
    }

    Context 'piu smistatori: ogni card ha un padrone (spec, sezione 19)' {
        It 'una card assegnata a un altro non si tocca: nessuna sessione, nessuna scrittura' {
            $global:World.Cards = @(New-FakeCard 5 'new' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'new'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
        }

        It 'una card senza assegnatario non la prende nessuno' {
            $global:World.Cards = @(New-FakeCard 5 'new' -Assigned $null)
            $global:World.History['5'] = New-FakeHistory 'new'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }

        It 'i limiti sulle risorse comuni contano anche le card degli altri' {
            # una card del collega e in sviluppo sullo stesso repo: la mia resta in Ready to develop
            $global:World.Cards = @((New-FakeCard 5 'readyToDevelop'), (New-FakeCard 6 'inDevelopment' -Assigned 'u-collega'))
            $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
            $global:World.History['6'] = New-FakeHistory 'inDevelopment'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke New-WorktreeCard -Times 0 -Exactly
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }

        It 'una card mia oltre Ready to develop senza stato locale si prende in carico dal ramo remoto' {
            $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
            New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke New-WorktreeFromRemote -Times 1 -Exactly -ParameterFilter { $Card.Id -eq 5 }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'presa in carico' -and $Text -match 'feature/5-lavoro-del-collega' }
            $s = (Get-FinalState $script:Data)['5']
            $s['branch'] | Should -Be 'feature/5-lavoro-del-collega'
            $s['folder'] | Should -Be $global:WtFolder
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }

        It 'senza ramo su origin la presa in carico si ferma: on-hold con il motivo' {
            Mock New-WorktreeFromRemote { throw 'Su origin non ce nessun ramo della card 5' }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'nessun ramo' }
        }

        It 'una card mia riassegnata a un altro: tolgo il worktree e lo stato locale, senza scrivere sulla card' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9; lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Branch -eq 'feature/5-x' -and $Folder -eq 'C:/wt/card-5' }
            (Get-FinalState $script:Data).Contains('5') | Should -BeFalse
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
        }

        It 'se il worktree della card riassegnata ha lavoro non pubblicato resta, con lo stato: niente on-hold sulla card altrui' {
            Mock Remove-WorktreeCard { throw 'Il ramo feature/5-x ha commit non pubblicati' }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
            $log = Invoke-Cycle $script:Data
            (Get-FinalState $script:Data)['5']['folder'] | Should -Be 'C:/wt/card-5'
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            $log | Should -Match 'non pubblicati'
        }

        It 'al ritorno dell assente, una sessione morta su una card ora del collega si chiude senza scrivere sulla card' {
            Mock Test-AliveSession { $false }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
            Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        }

        It 'una sessione ancora viva su una card riassegnata si ferma: la card ora la porta avanti il collega' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-2))
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Stop-Session -Times 1 -Exactly -ParameterFilter { $ProcessId -eq 4242 }
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
        }

        It 'una card senza assegnatario con stato locale non si pulisce: assegnatario nullo vuol dire fermo, non ceduto' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned $null)
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9; lastRole = 'dev' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
            (Get-FinalState $script:Data)['5']['branch'] | Should -Be 'feature/5-x'
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }

        It 'se la pulizia fallisce la voce resta segnata come ceduta e non si riprova a ogni giro' {
            Mock Remove-WorktreeCard { throw 'Il ramo feature/5-x ha commit non pubblicati' }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 1 -Exactly
            (Get-FinalState $script:Data)['5']['handedOver'] | Should -BeTrue
        }

        It 'una card ceduta che torna mia: si toglie il worktree vecchio e lo stato, poi si riprende dal ramo remoto' {
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9; lastRole = 'dev'; handedOver = $true } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Folder -eq 'C:/wt/card-5' }
            (Get-FinalState $script:Data).Contains('5') | Should -BeFalse
            Should -Invoke Start-RoleSession -Times 0 -Exactly
        }

        It 'una card ceduta che torna mia con il worktree ancora sporco va in on-hold con il motivo' {
            Mock Remove-WorktreeCard { throw 'Il worktree C:/wt/card-5 ha lavoro non salvato' }
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9; lastRole = 'dev'; handedOver = $true } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'lavoro non salvato' }
        }

        It 'la PR trovata nell istantanea si salva nello stato, anche se non l ha aperta questo smistatore' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = (Get-Date).ToUniversalTime().ToString('o') } } } }
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 33; State = 'active'; Validation = 'inCorso'; BuildId = 1; UrlLog = 'u' }
            Invoke-Cycle $script:Data | Out-Null
            (Get-FinalState $script:Data)['5']['prId'] | Should -Be 33
        }

        It 'presa in carico In development senza ramo su origin: nessun lavoro pubblicato da perdere, si riparte da develop' {
            Mock New-WorktreeFromRemote { $null }
            $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
            New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke New-WorktreeCard -Times 1 -Exactly
            (Get-FinalState $script:Data)['5']['branch'] | Should -Be 'feature/5-titolo-della-card'
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        }

        It 'presa in carico in Ready to release senza ramo su origin e con la PR collegata gia completata: e rilasciata, niente on-hold' {
            Mock New-WorktreeFromRemote { $null }
            Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 951; State = 'completed' } }
            $global:World.Cards = @(New-FakeCard 5 'readyToRelease')
            $global:World.History['5'] = New-FakeHistory 'readyToRelease'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-LinkedAdoPr -Times 1 -Exactly -ParameterFilter { $CardId -eq 5 }
            (Get-FinalState $script:Data)['5']['prId'] | Should -Be 951
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke New-WorktreeFromRemote -Times 1 -Exactly
        }

        It 'se il commento della presa in carico fallisce la card non va in on-hold: il worktree c e' {
            $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
            New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
            Mock Add-AdoComment { throw 'commento rifiutato' }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
            (Get-FinalState $script:Data)['5']['branch'] | Should -Be 'feature/5-lavoro-del-collega'
        }

        It 'dopo aver fermato la sessione della card riassegnata, nello stesso giro si toglie anche il worktree' {
            # come nella realta: fermata la sessione, il processo non c'e piu
            $global:Stop = $false
            Mock Stop-Session { $global:Stop = $true }
            Mock Test-AliveSession { -not $global:Stop }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' -Assigned 'u-collega')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; branch = 'feature/5-x'; folder = 'C:/wt/card-5' } }
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-2))
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Stop-Session -Times 1 -Exactly
            Should -Invoke Remove-WorktreeCard -Times 1 -Exactly
            (Get-FinalState $script:Data).Contains('5') | Should -BeFalse
        }
    }

    It 'il collaudatore parte nel worktree della card, con il file delle credenziali del repo' {
        $global:World.Cards = @(New-FakeCard 5 'automatedTest')
        $global:World.History['5'] = New-FakeHistory 'automatedTest'
        $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9; runId = 300; runAfterRevision = 20; lastRole = 'reviewer'
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Role -eq 'collaudatore' -and $Folder -eq $script:OkFolder -and $AcceptanceFile -like '*collaudo*Acme.AI.json' -and $Message -match 'Motivo: collaudo\.' }
    }

    It 'un collaudo superato porta la card in Ready to merge e azzera il conto dei collaudi respinti' {
        $global:World.Cards = @(New-FakeCard 5 'automatedTest')
        $global:World.History['5'] = New-FakeHistory 'automatedTest'
        $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9; runId = 300; runAfterRevision = 20; lastRole = 'collaudatore'; acceptanceCycles = 1
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' }; collaudatore = @{ id = 'c1'; outcome = 'superata'; text = 'ok'; start = '2026-11-02T09:00:00Z'; end = '2026-11-02T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Ready to merge' }
        (Get-FinalState $script:Data)['5']['acceptanceCycles'] | Should -Be 0
    }

    It 'un collaudo respinto conta un giro quando parte responsabile' {
        $global:World.Cards = @(New-FakeCard 5 'automatedTest')
        $global:World.History['5'] = New-FakeHistory 'automatedTest'
        $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9; runId = 300; runAfterRevision = 20; lastRole = 'collaudatore'
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' }; collaudatore = @{ id = 'c1'; outcome = 'respinta'; text = 'no'; start = '2026-11-02T09:00:00Z'; end = '2026-11-02T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Message -match 'Motivo: collaudoRespinto\.' }
        (Get-FinalState $script:Data)['5']['acceptanceCycles'] | Should -Be 1
    }

    It 'il giro di un altra cartella dati (lo smistatore vero, mentre girano i test) non blocca questo' {
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        $other = Get-CycleName -DataFolder (Join-Path $TestDrive 'altra-cartella-dati')
        $taken = Enter-Cycle -Name $other
        try { Invoke-Cycle $script:Data | Out-Null }
        finally { if ($taken) { Exit-Cycle -Name $other } }
        $taken | Should -BeTrue
        Should -Invoke Start-RoleSession -Times 1 -Exactly
    }

    It 'D52: il contesto del giro e la cache della funzionalita: due card della stessa Feature, una lettura del padre e una delle figlie' {
        $global:World.Cards = @(New-FakeCard 5 'new'; New-FakeCard 6 'new')
        foreach ($c in $global:World.Cards) { $c | Add-Member -NotePropertyName ParentId -NotePropertyValue 7 }
        $global:World.History['5'] = New-FakeHistory 'new'; $global:World.History['6'] = New-FakeHistory 'new'
        Mock Get-AdoFeature { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'F'; State = 'New'; Tag = @(); Area = 'area-della-feature'; ChildrenIds = @(5, 6) } }
        Mock Get-AdoFeatureChildren { @([pscustomobject]@{ Id = 5; State = 'New'; Tag = @(); Type = 'User Story' }, [pscustomobject]@{ Id = 6; State = 'New'; Tag = @(); Type = 'User Story' }) }
        # l'interruttore funzionalitaAttive e spento nel file reale: qui si accende
        Invoke-Cycle $script:Data @{ Root = (New-TestRoot -Folder $TestDrive -Limits @{ activeFeatureGroups = $true }) } | Out-Null
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 1 -Exactly
    }

    It 'una card in New fa partire responsabile e la sessione finisce nello stato' {
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Card -eq 5 -and $Role -eq 'responsabile' -and -not $Resume -and
            $Message -match 'Card 5 nel repo Acme\.AI\.' -and $Message -match 'Motivo: nuova\.' -and $Folder -eq 'C:/develop/GIT/Acme.AI' -and
            $DataFolder -eq $script:Data -and -not $Attachment
        }
        $s = (Get-FinalState $script:Data)['5']
        $s['session']['id'] | Should -Be 'sid-nuova'
        $s['session']['role'] | Should -Be 'responsabile'
        $s['session']['pid'] | Should -Be 5151
        (ConvertTo-DataUtc $s['session']['startup']) | Should -Be (ConvertTo-DataUtc '2026-11-16T09:00:00.0000000Z')   # lo stato rilegge le date come DateTime
        $s['lastRole'] | Should -Be 'responsabile'
        $s['lastSession']['responsabile']['id'] | Should -Be 'sid-nuova'
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter {
            $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Text -match 'sid-nuova' -and $Text -match 'responsabile' -and $Text -match 'C:/develop/GIT/Acme\.AI'
        }
    }

    It 'il messaggio ha due righe e l allegato va a parte (e il file che lo porta alla sessione)' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 77; UrlLog = 'https://log/77' }
        # il log lo scarica lo smistatore: dev non ha il PAT (verificato il 2026-11-17 sulla card 9)
        Mock Get-AdoBuildErrors { "Passo 'Run tests'`n  Failed Prova.Test_che_fallisce [39 s]`n  Error Message:`n   boom" }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $BuildId -eq 77 -and $Project -eq 'Acme.AI' }
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Role -eq 'dev' -and @($Message -split "`n").Count -eq 2 -and $Message -match 'Motivo: rossa\.' -and
            $Attachment -like '*https://log/77*' -and $Attachment -like '*Failed Prova.Test_che_fallisce*' -and $Attachment -like '*boom*'
        }
        $s = (Get-FinalState $script:Data)['5']
        $s['handledFailed'] | Should -Be 77
        $s['consecutiveFailures'] | Should -Be 1
    }

    It 'il motivo del lancio resta nella sessione e nell ultima sessione del ruolo, anche dopo la chiusura' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ donePasses = @('la PR ha ancora conflitti con develop dopo che dev ha provato a risolverli'); branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Message -match 'Motivo: conflitti\.' }
        $s = (Get-FinalState $script:Data)['5']
        $s['session']['reason'] | Should -Be 'conflitti'
        $s['lastSession']['dev']['reason'] | Should -Be 'conflitti'
        # finita: il motivo resta, e i conflitti ancora li mettono la card in on-hold invece di rilanciare dev
        $global:World.Outcomes['sid-nuova'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        (Get-FinalState $script:Data)['5']['lastSession']['dev']['reason'] | Should -Be 'conflitti'
        Should -Invoke Start-RoleSession -Times 1 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
    }

    It 'dev chiude con rilancia dopo una rossa: la validazione si rilancia una volta, con un commento, poi si segue la PR' {
        Mock Start-AdoReevaluation { 1 }
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; handledFailed = 77; consecutiveFailures = 1; lastRole = 'dev'
            lastSession = @{ dev = @{ id = 'd1'; outcome = 'rilancia'; end = '2026-11-01T10:00:00Z'; reason = 'rossa' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 77; UrlLog = 'https://log/77' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-AdoReevaluation -Times 1 -Exactly -ParameterFilter { $Project -eq 'Acme.AI' -and $Repo -eq 'Acme.AI' -and $Branch -eq 'feature/5-x' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Text -match 'rilanciat' }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
        $s = (Get-FinalState $script:Data)['5']
        $s['retries'] | Should -Be 1
        $s['retryOf'] | Should -Be 'd1'
        # al giro dopo la validazione e in corso: niente di nuovo, nessun secondo rilancio
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'inCorso'; BuildId = 78; UrlLog = 'https://log/78' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-AdoReevaluation -Times 1 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'validazione scaduta in Ready to merge: lo smistatore rilancia le scadute e non completa la PR (D47)' {
        Mock Start-AdoReevaluation { 2 }
        Mock Complete-AdoPr { }
        $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
        $global:World.History['5'] = New-FakeHistory 'readyToMerge'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9 } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'scaduta'; BuildId = 77; UrlLog = $null }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-AdoReevaluation -Times 1 -Exactly -ParameterFilter { $Expired -and $Branch -eq 'feature/5-x' -and $Repo -eq 'Acme.AI' }
        Should -Invoke Complete-AdoPr -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
        [int](Get-FinalState $script:Data)['5']['retries'] | Should -Be 0 -Because 'il limite dei rilanci di D38 vale per le rosse, non per le scadute'
    }

    It 'tolto l on-hold per un secondo rilancio chiesto, il conto dei rilanci riparte da zero' {
        Mock Start-AdoReevaluation { 1 }
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; handledFailed = 78; retries = 1; retryOf = 'd1'; onHoldFor = 'limite'; lastRole = 'dev'
            lastSession = @{ dev = @{ id = 'd2'; outcome = 'rilancia'; end = '2026-11-01T12:00:00Z'; reason = 'rossa' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 78; UrlLog = 'https://log/78' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-AdoReevaluation -Times 1 -Exactly
        $s = (Get-FinalState $script:Data)['5']
        $s['retries'] | Should -Be 1
        $s['retryOf'] | Should -Be 'd2'
    }

    It 'se il log della build rossa non si legge dev parte lo stesso, con il link e il motivo' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 77; UrlLog = 'https://log/77' }
        Mock Get-AdoBuildErrors { throw '401 Unauthorized' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Attachment -like '*https://log/77*' -and $Attachment -like '*non*letto*401*' }
    }

    It 'al giro dopo, a sessione finita: registro, campi della card sommati e stato aggiornato' {
        $global:World.Cards = @(New-FakeCard 5 'needsClarification' -Tokens 100 -Minutes 5)
        $global:World.History['5'] = New-FakeHistory 'needsClarification'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress); lastRole = 'responsabile'; lastComment = 0 } }
        $global:World.Outcomes['sid-1'] = New-FakeOutcome $true 'domande'
        Invoke-Cycle $script:Data | Out-Null
        $lines = @(Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl'))
        $lines.Count | Should -Be 1
        $r = $lines[0] | ConvertFrom-Json
        $r.card | Should -Be 5
        $r.repo | Should -Be 'Acme.AI'
        $r.role | Should -Be 'responsabile'
        $r.model | Should -Be 'opus'
        $r.effort | Should -Be 'high'
        $r.session | Should -Be 'sid-1'
        $r.isResumed | Should -BeFalse
        $r.turns | Should -Be 4
        $r.outcome | Should -Be 'domande'
        $r.tokenIn | Should -Be 10
        $r.tokenOut | Should -Be 200
        $r.cacheReads | Should -Be 3000
        $r.cacheWrites | Should -Be 400
        $r.start | Should -Not -BeNullOrEmpty
        $r.end | Should -Not -BeNullOrEmpty
        # 10 + 200 + 3000 + 400 = 3610 sommati ai 100 che la card aveva; 125000 ms = 2,08 minuti, per eccesso 3, piu i 5 di prima
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter {
            $Id -eq 5 -and $Fields['Custom.TotalTokens'] -eq 3710 -and $Fields['Custom.AgentMinutes'] -eq 8
        }
        $s = (Get-FinalState $script:Data)['5']
        $s['session'] | Should -BeNullOrEmpty
        $s['lastRole'] | Should -Be 'responsabile'
        $s['lastSession']['responsabile']['outcome'] | Should -Be 'domande'
        $s['lastSession']['responsabile']['end'] | Should -Not -BeNullOrEmpty
        $s['lastSession']['responsabile']['id'] | Should -Be 'sid-1'
    }

    It 'un reviewer bloccante non fa salire reviewCycles: sale quando dev parte con i rilievi' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'reviewer' 'sid-r'); lastRole = 'reviewer'; reviewCycles = 0; branch = 'feature/5-x'; folder = $script:OkFolder } }
        $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'bloccante'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Message -match 'Motivo: rilievi' -and $Attachment -eq 'testo' }
        (Get-FinalState $script:Data)['5']['reviewCycles'] | Should -Be 1
        # un reviewer che supera la revisione non lo fa salire
        $global:World.Cards = @(New-FakeCard 6 'inReview')
        Set-DepartureState $script:Data @{ '6' = @{ session = (New-SessionInProgress 'reviewer' 'sid-s'); lastRole = 'reviewer'; reviewCycles = 0 } }
        $global:World.Outcomes['sid-s'] = New-FakeOutcome $true 'superata'
        Invoke-Cycle $script:Data | Out-Null
        (Get-FinalState $script:Data)['6']['reviewCycles'] | Should -Be 0
    }

    It 'reviewCycles 2 vuol dire due ritorni a dev: il secondo bloccante torna a dev, il terzo va in on-hold' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        # secondo bloccante: un ritorno e gia stato fatto
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'reviewer' 'sid-r'); lastRole = 'reviewer'; reviewCycles = 1; branch = 'feature/5-x'; folder = $script:OkFolder } }
        $global:World.Outcomes['sid-r'] = New-FakeOutcome $true 'bloccante'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Message -match 'Motivo: rilievi' }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        (Get-FinalState $script:Data)['5']['reviewCycles'] | Should -Be 2
        # terzo bloccante: i due ritorni sono finiti
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        Set-DepartureState $script:Data @{ '5' = @{ donePasses = @('troppi giri di revisione'); session = (New-SessionInProgress 'reviewer' 'sid-r3'); lastRole = 'reviewer'; reviewCycles = 2; branch = 'feature/5-x'; folder = $script:OkFolder } }
        $global:World.Outcomes['sid-r3'] = New-FakeOutcome $true 'bloccante'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' }   # nessun dev in piu (il mentore del primo ritorno e un altro lancio)
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'limite'
    }
    It 'una sessione finita con permission_denials (Errore) mette la card in on-hold con il motivo' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto' $true
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Text -match 'fallit' -and $Mention -eq 'u-ric' }
        $s = (Get-FinalState $script:Data)['5']
        $s['session'] | Should -BeNullOrEmpty
        $s['onHoldFor'] | Should -Be 'sessione'
        $s['lastSession']['dev']['outcome'] | Should -BeNullOrEmpty
        # i consumi si registrano lo stesso
        @(Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl')).Count | Should -Be 1
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'una sessione con comandi negati ma un esito valido prosegue, e un commento dice quali strumenti sono stati negati' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto' $false -Denied @('PowerShell', 'PowerShell')
        Invoke-Cycle $script:Data | Out-Null
        # nessun on-hold per sessione fallita (il giro puo poi decidere altro sulla card, per altri motivi)
        Should -Invoke Add-AdoComment -Times 0 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'sessione di dev e fallita' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'negat' -and $Text -match '2 comandi' -and $Text -match 'PowerShell' -and $Mention -eq 'u-ric' }
        $s = (Get-FinalState $script:Data)['5']
        $s['lastSession']['dev']['outcome'] | Should -Be 'fatto'
        $s['lastSession']['dev']['error'] | Should -BeFalse
    }

    It 'a fine sessione un commento dice ruolo ed esito, perche il commento dell agente non sempre lo scrive' {
        # card 23: il reviewer ha chiuso con superata ma il suo commento non lo diceva in chiaro
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match '^\[smistatore\] Sessione sid-d finita' -and $Text -match 'dev' -and $Text -match 'fatto' }
    }

    It 'una sessione silenziosa viene chiusa e, al secondo fermo, la card va in on-hold' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive; automaticResumes = 1 } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-60))
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 1 -Exactly -ParameterFilter { $ProcessId -eq 4242 -and (ConvertTo-DataUtc $Startup) -eq (ConvertTo-DataUtc '2026-11-16T08:00:00.0000000Z') }
        Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'silenzio' }
        $s = (Get-FinalState $script:Data)['5']
        $s['session'] | Should -BeNullOrEmpty
        $s['onHoldFor'] | Should -Be 'sessione'
        $s['lastSession']['dev']['id'] | Should -Be 'sid-d'
        $s['lastSession']['dev']['end'] | Should -BeNullOrEmpty
    }

    It 'il silenzio tollerato basta per un test lungo: 30 minuti senza scrivere non chiudono la sessione' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-30))
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-d'
    }

    It 'un result senza ESITO con il processo vivo e una pausa (dev aspetta un comando in background): la sessione resta aperta' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true $null $false ((Get-Date).ToUniversalTime().AddMinutes(-5)) 'Aspetto la fine della misura in background.'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Test-Path (Join-Path $script:Data 'registro-sessioni.jsonl') | Should -BeFalse
        (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-d'
    }

    It 'una pausa oltre il silenzio tollerato si chiude per silenzio' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true $null $false ((Get-Date).ToUniversalTime().AddMinutes(-60)) 'Aspetto.'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 1 -Exactly
        Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'silenzio' }
    }

    It 'un result senza ESITO con il processo morto e una sessione finita: si registra e la card va in on-hold come oggi' {
        Mock Test-AliveSession { $false }
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true $null $false ((Get-Date).ToUniversalTime().AddMinutes(-5)) 'Fine senza riga.'
        Invoke-Cycle $script:Data | Out-Null
        @(Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl')).Count | Should -Be 1
        # D42: prima dell'on-hold passa il responsabile, con il motivo e l'ultimo testo di dev
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Attachment -match 'senza riga ESITO' }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
    }

    It 'una sessione che ha scritto da poco non si tocca' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-2))
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-d'
    }

    It '-WhatIf stampa le azioni e non scrive da nessuna parte' {
        $global:World.Cards = @((New-FakeCard 5 'new'), (New-FakeCard 6 'needsClarification'))
        $global:World.History['5'] = New-FakeHistory 'new'
        $global:World.History['6'] = New-FakeHistory 'needsClarification'
        $global:World.Comments['6'] = @([pscustomobject]@{ Id = 3; Author = 'Mario'; Text = 'una risposta'; When = '2026-11-01T10:00:00Z' })
        # una sessione finita da registrare e una silenziosa da chiudere, anch'esse da non toccare
        Set-DepartureState $script:Data @{ '7' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Cards += New-FakeCard 7 'inDevelopment'
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $true 'fatto'
        $stateBefore = Get-Content (Join-Path $script:Data 'stato.json') -Raw
        $filePrima = @(Get-ChildItem $script:Data -Recurse | ForEach-Object FullName)
        # tutte le funzioni che scrivono, oltre a quelle gia sostituite nel BeforeEach
        Mock Save-State { }; Mock Add-OurReview { }; Mock Write-SessionLog { }; Mock Enter-Cycle { $true }; Mock Exit-Cycle { }
        # una radice con piu sessioni consentite: la sessione "finita" di card 7 non libera il posto finche non e registrata
        $root = New-TestRoot -Folder $TestDrive -Limits @{ activeSessions = 3 }
        $out = Invoke-Cycle $script:Data @{ WhatIf = $true; Root = $root }
        $out | Should -Match 'LanciaSessione'
        $out | Should -Match 'responsabile'
        foreach ($f in 'Set-AdoCard', 'Add-AdoComment', 'New-AdoPr', 'Start-RoleSession', 'Stop-Session', 'Send-TelegramNotice',
            'Save-State', 'Add-OurReview', 'Write-SessionLog', 'Enter-Cycle', 'Exit-Cycle') {
            Should -Invoke $f -Times 0 -Exactly
        }
        @(Get-ChildItem $script:Data -Recurse | ForEach-Object FullName) | Should -Be $filePrima   # nessun file nuovo: ne log, ne registro
        (Get-Content (Join-Path $script:Data 'stato.json') -Raw) | Should -Be $stateBefore
    }

    It '-Card tocca solo quella card' {
        $global:World.Cards = @((New-FakeCard 5 'new'), (New-FakeCard 6 'new'))
        $global:World.History['5'] = New-FakeHistory 'new'; $global:World.History['6'] = New-FakeHistory 'new'
        Invoke-Cycle $script:Data @{ Card = 6 } | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Card -eq 6 }
        $s = Get-FinalState $script:Data
        $s.ContainsKey('5') | Should -BeFalse
        Should -Invoke Add-AdoComment -Times 0 -ParameterFilter { $Id -eq 5 }
    }

    It '-Card su una card in Draft (fuori dalle attive) non interrompe il giro' {
        $global:World.Cards = @(New-FakeCard 2 'draft')
        $global:World.History['2'] = New-FakeHistory 'draft'
        Mock Get-ActiveAdoCards { @() }; Mock Get-OpenAdoFeatures { @() }
        $out = Invoke-Cycle $script:Data @{ Card = 2; WhatIf = $true }
        $out | Should -Not -Match 'giro interrotto'
        Should -Invoke Get-AdoCard -ParameterFilter { $Id -eq 2 }
    }

    It 'PAT che scade entro 7 giorni: una riga di log con la data e il comando, una volta sola per quella scadenza, e niente Telegram (lo manda il supervisore)' {
        $info = Join-Path $script:Data 'pat-info.json'
        $expires = [datetime]::UtcNow.AddDays(3).ToString('o')
        @{ dispatcher = @{ authorizationId = 'a1'; validTo = $expires } } | ConvertTo-Json | Set-Content $info
        $out = Invoke-Cycle $script:Data @{ PatInfoPath = $info }
        $out | Should -Match 'AVVISO il PAT scade il \d\d/\d\d/\d{4}.*Install-Attrezzi\.ps1 -Pat'
        $out = Invoke-Cycle $script:Data @{ PatInfoPath = $info }
        $out | Should -Not -Match 'il PAT scade il'
        # dopo il rinnovo la scadenza e un'altra: se anche questa e vicina, la riga riparte
        @{ dispatcher = @{ authorizationId = 'a2'; validTo = [datetime]::UtcNow.AddDays(2).ToString('o') } } | ConvertTo-Json | Set-Content $info
        $out = Invoke-Cycle $script:Data @{ PatInfoPath = $info }
        $out | Should -Match 'il PAT scade il'
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
    }

    It 'PAT che scade fra piu di 7 giorni, o senza pat-info.json: nessun avviso' {
        $info = Join-Path $script:Data 'pat-info.json'
        @{ dispatcher = @{ authorizationId = 'a1'; validTo = [datetime]::UtcNow.AddDays(30).ToString('o') } } | ConvertTo-Json | Set-Content $info
        Invoke-Cycle $script:Data @{ PatInfoPath = $info } | Out-Null
        Invoke-Cycle $script:Data @{ PatInfoPath = (Join-Path $script:Data 'non-c-e.json') } | Out-Null
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
    }

    It 'PAT in scadenza con -WhatIf: niente Telegram e niente file' {
        $info = Join-Path $script:Data 'pat-info.json'
        @{ dispatcher = @{ authorizationId = 'a1'; validTo = [datetime]::UtcNow.AddDays(1).ToString('o') } } | ConvertTo-Json | Set-Content $info
        Invoke-Cycle $script:Data @{ PatInfoPath = $info; WhatIf = $true } | Out-Null
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        Test-Path (Join-Path $script:Data 'pat-scadenza-avvisata') | Should -BeFalse
    }

    It 'un pat-info.json illeggibile non ferma il giro' {
        $info = Join-Path $script:Data 'pat-info.json'
        Set-Content $info '{ non json'
        $out = Invoke-Cycle $script:Data @{ PatInfoPath = $info }
        $out | Should -Match 'controllo della scadenza del PAT'
        Should -Invoke Get-ActiveAdoCards -Times 1
    }

    It 'un 401 da ADO ferma il giro con una riga chiara: PAT scaduto o revocato, rilancia -Pat' {
        Mock Get-AdoCurrentUser { throw 'Chiamata ad Azure DevOps fallita (GET x): 401 - PAT scaduto o revocato: rilancia setup/Install-Attrezzi.ps1 -Pat' }
        $out = Invoke-Cycle $script:Data
        $out | Should -Match 'giro fermato: .*PAT scaduto o revocato.*-Pat'
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'un 401 lascia nel log la riga che il supervisore riconosce, senza Telegram e senza segni su disco' {
        Mock Get-AdoCurrentUser { throw 'Chiamata ad Azure DevOps fallita (GET x): 401 - PAT scaduto o revocato: rilancia setup/Install-Attrezzi.ps1 -Pat' }
        $out = Invoke-Cycle $script:Data
        $out | Should -Match 'ERRORE giro fermato: .*PAT scaduto o revocato'
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        Test-Path (Join-Path $script:Data 'pat-401-avvisato') | Should -BeFalse
    }

    It 'un 401 con -WhatIf non manda Telegram e non scrive il segno' {
        Mock Get-AdoCurrentUser { throw 'Chiamata ad Azure DevOps fallita (GET x): 401 - PAT scaduto o revocato: rilancia setup/Install-Attrezzi.ps1 -Pat' }
        Invoke-Cycle $script:Data @{ WhatIf = $true } | Out-Null
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        Test-Path (Join-Path $script:Data 'pat-401-avvisato') | Should -BeFalse
    }

    It 'un altro errore del giro e un giro interrotto, senza avvisi Telegram' {
        Mock Get-AdoCurrentUser { throw 'rete assente' }
        $out = Invoke-Cycle $script:Data
        $out | Should -Match 'giro interrotto'
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
    }

    It 'un errore in un azione mette quella card in on-hold con il motivo e il giro continua con le altre' {
        # Ready to develop: la prima azione e CreaWorktree, che qui fallisce
        Mock New-WorktreeCard { throw 'git fetch rifiutato' }
        $global:World.Cards = @((New-FakeCard 5 'readyToDevelop'), (New-FakeCard 6 'new'))
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'; $global:World.History['6'] = New-FakeHistory 'new'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $State }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'git fetch rifiutato' -and $Text -match 'CreaWorktree' }
        Should -Invoke Start-RoleSession -Times 0 -Exactly -ParameterFilter { $Card -eq 5 }
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Card -eq 6 }
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 5: on-hold: .*git fetch rifiutato'
    }

    It 'due giri sovrapposti sulla stessa cartella dati: il secondo esce subito' {
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        $name = Get-CycleName -DataFolder $script:Data
        $taken = Enter-Cycle -Name $name
        try {
            $out = Invoke-Cycle $script:Data
        }
        finally { if ($taken) { Exit-Cycle -Name $name } }
        $taken | Should -BeTrue
        Should -Invoke Get-ActiveAdoCards -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        $out | Should -Match 'gia in corso|già in corso'
        # e un giro dopo che l'altro ha finito riparte
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly
    }

    It 'una card la cui area non sta nella mappa non si tocca: una riga nel log e nessuna scrittura' {
        $global:World.Cards = @(New-FakeCard 8 'new' -Area $script:UnknownArea)
        $global:World.History['8'] = New-FakeHistory 'new'
        $out = Invoke-Cycle $script:Data
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        $out | Should -Match 'card 8'
        $out | Should -Match 'mappa'
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 8'
        $s = Get-FinalState $script:Data
        $s.ContainsKey('8') | Should -BeFalse
    }

    It 'il giro esce senza errore anche se Azure DevOps non risponde' {
        Mock Get-ActiveAdoCards { throw 'ADO giu' }
        { Invoke-Cycle $script:Data | Out-Null } | Should -Not -Throw
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'ADO giu'
    }

    It 'una validazione in corso da troppo dopo la fine di dev da un avviso sulla card, una volta sola, senza Telegram' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $end = (Get-Date).ToUniversalTime().AddMinutes(-90).ToString('o')
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = $end } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'inCorso'; BuildId = 78; UrlLog = 'https://log/78' }
        Invoke-Cycle $script:Data | Out-Null
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'validazione' -and $Text -match 'https://log/78' }
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'SpostaCard scrive la revisione tra quelle nostre e azzera le rosse di fila' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; consecutiveFailures = 2; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'In review' }
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'reviewer' }
        @(Get-OurReviews -Id 5 -Path (Join-Path $script:Data 'stato.json')) | Should -Contain 55
        (Get-FinalState $script:Data)['5']['consecutiveFailures'] | Should -Be 0
    }

    It 'Ready to develop con task: dev parte sul primo task aperto, con l id nel messaggio e nello stato' {
        $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
        New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
        $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
        $global:World.Task['5'] = @(
            [pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = 'New' }
            [pscustomobject]@{ Id = 62; Title = 'Secondo passo'; Description = 'd'; State = 'New' })
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Role -eq 'dev' -and $Task -eq 61 -and $Message -match 'Task 61: Primo passo' -and $Message -match 'Motivo: pronto\.' }
        $s = (Get-FinalState $script:Data)['5']
        $s['session']['task'] | Should -Be 61
        $s['lastSession']['dev']['task'] | Should -Be 61
        # il task su cui parte dev va in Active, gli altri restano come sono
        Should -Invoke Set-AdoTaskState -Times 1 -Exactly
        Should -Invoke Set-AdoTaskState -Times 1 -Exactly -ParameterFilter { $Id -eq 61 -and $State -eq 'Active' }
    }

    It 'il task e gia in Active (sessione ripresa o rilanciata): non si riscrive' {
        $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
        New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
        $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
        $global:World.Task['5'] = @([pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = 'Active' })
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Task -eq 61 }
        Should -Invoke Set-AdoTaskState -Times 0 -Exactly
    }

    It 'se il task non va in Active la sessione resta partita: niente on-hold, solo il log' {
        $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
        New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
        $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
        $global:World.Task['5'] = @([pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = 'New' })
        Mock Set-AdoTaskState { throw 'transizione non permessa' }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Task -eq 61 }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        (Get-FinalState $script:Data)['5']['session']['task'] | Should -Be 61
    }

    It 'una sessione di una card senza task non porta nessun task: ne nel lancio, ne nel messaggio, ne nel registro' {
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { -not $Task -and $Message -notmatch 'Task' }
        Should -Invoke Set-AdoTaskState -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['session']['task'] | Should -BeNullOrEmpty
        # finita: la riga del registro ha il campo, nullo
        $global:World.Outcomes['sid-nuova'] = New-FakeOutcome $true 'domande'
        Invoke-Cycle $script:Data | Out-Null
        $r = Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json
        $r.PSObject.Properties.Name | Should -Contain 'task'
        $r.task | Should -BeNullOrEmpty
    }

    It 'dev finisce il task e questo e chiuso: il registro porta il task e nello stesso giro parte dev sul successivo, senza PR' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Task['5'] = @(
            [pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = (St 'taskClosed') }
            [pscustomobject]@{ Id = 62; Title = 'Secondo passo'; Description = 'd'; State = 'New' })
        $sess = New-SessionInProgress 'dev' 'sid-t1'; $sess['task'] = 61
        Set-DepartureState $script:Data @{ '5' = @{ session = $sess; lastRole = 'dev'; branch = 'feature/5-x'; folder = $script:OkFolder
            lastSession = @{ dev = @{ id = 'sid-t1'; task = 61 } } } }
        $global:World.Outcomes['sid-t1'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        $r = Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json
        $r.task | Should -Be 61
        Should -Invoke New-AdoPr -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Task -eq 62 -and $Message -match 'Task 62: Secondo passo' }
        (Get-FinalState $script:Data)['5']['session']['task'] | Should -Be 62
    }

    It 'dev finisce con fatto ma il suo task e ancora aperto: on-hold una volta sola, nessuna sessione, nessuna PR, e al giro dopo niente' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Task['5'] = @(
            [pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = 'New' }
            [pscustomobject]@{ Id = 62; Title = 'Secondo passo'; Description = 'd'; State = 'New' })
        $sess = New-SessionInProgress 'dev' 'sid-t1'; $sess['task'] = 61
        Set-DepartureState $script:Data @{ '5' = @{ donePasses = @('taskNonChiuso'); session = $sess; lastRole = 'dev'; branch = 'feature/5-x'; folder = $script:OkFolder
            lastSession = @{ dev = @{ id = 'sid-t1'; task = 61 } } } }
        $global:World.Outcomes['sid-t1'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke New-AdoPr -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match '^\[smistatore\]' -and $Text -match 'task 61' }
        (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'sessione'
        # al giro dopo la card ha il tag on-hold: non gira a vuoto
        $global:World.Cards[0].Tag = @($script:Cfg.States.tagAgents, $script:Cfg.States.tagOnHold)
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match 'task 61' }
    }

    It 'il dev di un altro task parte con contesto pulito anche se la cache e calda: mai --resume della sessione del task precedente' {
        $root = New-TestRoot -Folder $TestDrive -Limits @{ resumeThresholdMinutes = 60 }
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Task['5'] = @(
            [pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = (St 'taskClosed') }
            [pscustomobject]@{ Id = 62; Title = 'Secondo passo'; Description = 'd'; State = 'New' })
        $end = (Get-Date).ToUniversalTime().AddMinutes(-1).ToString('o')
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; folder = $script:OkFolder
            lastSession = @{ dev = @{ id = 'sid-t1'; outcome = 'fatto'; end = $end; task = 61 } } } }
        Invoke-Cycle $script:Data @{ Root = $root } | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Task -eq 62 -and -not $Resume }
    }

    It 'un task rimosso non conta come aperto: chiuso l ultimo, parte il percorso di oggi (PR)' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Task['5'] = @(
            [pscustomobject]@{ Id = 61; Title = 'Primo passo'; Description = 'd'; State = (St 'taskClosed') }
            [pscustomobject]@{ Id = 62; Title = 'Secondo passo'; Description = 'd'; State = (St 'taskRemoved') })
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; folder = $script:OkFolder
            lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z'; task = 61 } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-AdoPr -Times 1 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    It 'ApriPr apre la PR con il titolo della card e il prefisso del ramo e salva prId' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter {
            $Project -eq 'Acme.AI' -and $Repo -eq 'Acme.AI' -and $Branch -eq 'feature/5-x' -and $Title -eq 'feat: Titolo della card 5' -and $CardId -eq 5 -and
            $Description -eq "[Card 5]($(Get-AdoUrlCard -Id 5)): Titolo della card 5"
        }
        (Get-FinalState $script:Data)['5']['prId'] | Should -Be 77
    }

    It 'ApriPr mette sotto il link la descrizione salvata sulla card con descrizione-pr' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Comments['5'] = @([pscustomobject]@{ Id = 9; Author = 'x'; When = 'd'
            Text = "[dev] Descrizione della PR:`n`n## Misure`nprima 10 minuti`n`n$([char]0x2014) scritto da Claude (dev)" })
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter {
            $Description -eq "[Card 5]($(Get-AdoUrlCard -Id 5)): Titolo della card 5`n`n## Misure`nprima 10 minuti" }
    }

    It 'ApriPr con una descrizione salvata troppo lunga apre la PR col solo link' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Comments['5'] = @([pscustomobject]@{ Id = 9; Author = 'x'; When = 'd'; Text = "[dev] Descrizione della PR:`n`n$('a' * 4000)" })
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Description -eq "[Card 5]($(Get-AdoUrlCard -Id 5)): Titolo della card 5" }
    }

    It 'una card in Ready to develop: crea il worktree, salva ramo e cartella, la sposta e lancia dev nel worktree' {
        $global:WtFolder = Join-Path $TestDrive 'wt-card-5-task'
        New-Item -ItemType Directory $global:WtFolder | Out-Null
        $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter {
            $AreaEntry.repo -eq 'Acme.AI' -and $AreaEntry.folder -eq 'C:/develop/GIT/Acme.AI' -and $Card.Id -eq 5 -and $Card.Title -eq 'Titolo della card 5'
        }
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq (St 'inDevelopment') }
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Folder -eq $global:WtFolder }
        $s = (Get-FinalState $script:Data)['5']
        $s['branch'] | Should -Be 'feature/5-titolo-della-card'
        $s['folder'] | Should -Be $global:WtFolder
    }

    It 'dev il cui worktree manca non parte nella copia principale: la card va in on-hold con il motivo' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = (Join-Path $TestDrive 'non-esiste'); lastRole = 'responsabile'
                lastSession = @{ responsabile = @{ id = 'r1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'worktree' }
    }

    It 'dev senza nessuna cartella salvata (rimossa dopo la PR) non parte nella copia principale' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = $null; folder = $null; prId = 9; lastRole = 'responsabile'
                lastSession = @{ responsabile = @{ id = 'r1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
    }

    It 'reviewer rivede il ramo nel worktree della card' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'reviewer' -and $Folder -eq $script:OkFolder }
    }

    It 'reviewer il cui worktree manca non parte nella copia principale: la card va in on-hold' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = (Join-Path $TestDrive 'non-esiste'); lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
    }

    It 'in In development la PR si legge senza le completate (-AncheCompletate solo in Ready to merge e Ready to release)' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' -and -not $AlsoCompleted }
        Should -Invoke Get-AdoPr -Times 0 -Exactly -ParameterFilter { $AlsoCompleted }
    }

    It 'con -WhatIf il worktree non si crea' {
        $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
        $out = Invoke-Cycle $script:Data @{ WhatIf = $true }
        $out | Should -Match 'CreaWorktree'
        Should -Invoke New-WorktreeCard -Times 0 -Exactly
    }

    It 'una card in Ready to develop con un predecessore non unito non parte: il log dice quale aspetta' {
        $global:World.Cards = @((New-FakeCard 5 'inReview'), (New-FakeCard 6 'readyToDevelop'))
        $global:World.History['5'] = New-FakeHistory 'inReview'; $global:World.History['6'] = New-FakeHistory 'readyToDevelop'
        $global:World.Predecessors = @{ '6' = @([pscustomobject]@{ Id = 5; State = (St 'inReview') }) }
        $out = Invoke-Cycle $script:Data @{ Card = 6 }
        Should -Invoke New-WorktreeCard -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        $out | Should -Match 'card 6: aspetta le card precedenti non ancora unite: #5 \(In review\)'
    }

    It 'una card con azioni ferma dal limite di sessioni lascia traccia nel log: quale card tiene il posto' {
        Set-DepartureState $script:Data @{ '9' = @{ session = (New-SessionInProgress 'dev' 'sid-altra'); lastRole = 'dev' } }
        $global:World.Cards = @((New-FakeCard 9 'inDevelopment'), (New-FakeCard 5 'new'))
        $global:World.History['9'] = New-FakeHistory 'inDevelopment'; $global:World.History['5'] = New-FakeHistory 'new'
        $global:World.Outcomes['sid-altra'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-1))
        $root = New-TestRoot -Folder $TestDrive -Limits @{ activeSessions = 1 }
        $out = Invoke-Cycle $script:Data @{ Root = $root }
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        $out | Should -Match 'card 5: in coda, posto occupato \(sessioni attive 1/1: card 9\)'
        (Get-Content (Join-Path $script:Data 'log/*.log') -Raw) | Should -Match 'card 5: in coda, posto occupato \(sessioni attive 1/1: card 9\)'
    }

    It 'una card senza azioni e senza blocchi non scrive la riga di coda' {
        $global:World.Cards = @(New-FakeCard 5 'draft')
        $global:World.History['5'] = New-FakeHistory 'draft'
        (Invoke-Cycle $script:Data) | Should -Not -Match 'in coda'
    }

    It 'con -WhatIf la card che aspetta e riconoscibile e non risulta nessuna azione' {
        $global:World.Cards = @(New-FakeCard 6 'new')
        $global:World.History['6'] = New-FakeHistory 'new'
        $global:World.Predecessors = @{ '6' = @([pscustomobject]@{ Id = 4; State = (St 'closed') }, [pscustomobject]@{ Id = 5; State = (St 'removed') }) }
        $out = Invoke-Cycle $script:Data @{ WhatIf = $true }
        $out | Should -Match 'card 6: aspetta le card precedenti non ancora unite: #5 \(Removed\)'
        $out | Should -Not -Match '#4'
        $out | Should -Not -Match 'LanciaSessione'
    }

    It 'quando il predecessore e unito la card parte, e lo stato locale dei predecessori non si tocca' {
        $global:World.Cards = @(New-FakeCard 6 'readyToDevelop')
        $global:World.History['6'] = New-FakeHistory 'readyToDevelop'
        # card 5 e in Ready to release con la PR completata e il worktree gia tolto: lo dice lo stato locale
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; folder = $null } }
        $global:World.Predecessors = @{ '6' = @([pscustomobject]@{ Id = 5; State = (St 'readyToRelease') }) }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke New-WorktreeCard -Times 1 -Exactly
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Card -eq 6 -and $Role -eq 'dev' }
    }

    It 'un predecessore Ready to release con il worktree ancora presente blocca, e il giro non crea voci per lui nello stato' {
        $global:World.Cards = @(New-FakeCard 6 'readyToDevelop')
        $global:World.History['6'] = New-FakeHistory 'readyToDevelop'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; folder = $script:OkFolder } }
        $global:World.Predecessors = @{ '6' = @([pscustomobject]@{ Id = 5; State = (St 'readyToRelease') }, [pscustomobject]@{ Id = 8; State = (St 'closed') }) }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        (Get-FinalState $script:Data).ContainsKey('8') | Should -BeFalse
    }

    It 'PR completata in Ready to release: rimuove il worktree e azzera ramo e cartella' {
        # il giro deve poter leggere la PR gia completata: Get-AdoPr si chiede anche le completate
        $global:World.Cards = @(New-FakeCard 5 'readyToRelease')
        $global:World.History['5'] = New-FakeHistory 'readyToRelease'
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Get-AdoPr -ParameterFilter { $Branch -eq 'feature/5-x' -and $AlsoCompleted }
        Should -Invoke Remove-WorktreeCard -Times 1 -Exactly -ParameterFilter {
            $AreaEntry.folder -eq 'C:/develop/GIT/Acme.AI' -and $Branch -eq 'feature/5-x' -and $Folder -eq 'C:/wt/card-5'
        }
        $s = (Get-FinalState $script:Data)['5']
        $s['folder'] | Should -BeNullOrEmpty
        $s['branch'] | Should -BeNullOrEmpty
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
    }

    It 'a worktree gia rimosso la card resta in Ready to release in silenzio: niente on-hold, commenti o avvisi' {
        # e lo stato che lascia RimuoviWorktree: ramo e cartella nulli, prId della PR completata
        $global:World.Cards = @(New-FakeCard 5 'readyToRelease')
        $global:World.History['5'] = New-FakeHistory 'readyToRelease'
        Set-DepartureState $script:Data @{ '5' = @{ branch = $null; folder = $null; prId = 9; lastRole = 'reviewer' } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -BeNullOrEmpty
    }

    It 'In review con la revisione superata e un task aggiunto: il giro legge i task, riporta la card In development e lancia dev sul task' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        $global:World.Task['5'] = @([pscustomobject]@{ Id = 63; Title = 'Passo aggiunto'; Description = 'd'; State = 'New' })
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; prId = 9; lastRole = 'reviewer'
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'In development' }
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Task -eq 63 -and $Message -match 'Motivo: taskAggiunto' }
    }

    It 'se Remove-WorktreeCard si rifiuta la card va in on-hold e cartella e ramo restano nello stato' {
        Mock Remove-WorktreeCard { throw 'Il worktree ha lavoro non salvato' }
        $global:World.Cards = @(New-FakeCard 5 'readyToRelease')
        $global:World.History['5'] = New-FakeHistory 'readyToRelease'
        $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; prId = 9 } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'lavoro non salvato' }
        (Get-FinalState $script:Data)['5']['folder'] | Should -Be 'C:/wt/card-5'
    }

    Context 'deploy in Test e merge' {
        BeforeEach {
            # Deploying to test per gesto di Titolare (u-ric, rev 20), revisione superata, nessun run
            $global:World.Cards = @(New-FakeCard 5 'deployingToTest')
            $global:World.History['5'] = New-FakeHistory 'deployingToTest'
            $script:StateInTest = @{ branch = 'feature/5-x'; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } }
            # la scelta del deploy del responsabile (D43)
            $global:World.Comments['5'] = @(New-DeployComment 40 @('deployStime'))
        }

        It 'AccodaDeployTest passa pipeline, ramo e i parametri scelti dal responsabile, e salva runId e runAfterRevision' {
            $global:World.Comments['5'] = @((New-DeployComment 30 @('deployStime')), (New-DeployComment 40 @('deployDatabases', 'deployStime')))
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            # vale l'ultimo commento di deploy, verificato sui parametri dello YAML del ramo della card
            Should -Invoke Get-AdoDeployParameters -Times 1 -Exactly -ParameterFilter { $Project -eq 'Acme.AI' -and $PipelineId -eq 115 -and $Branch -eq 'feature/5-x' }
            Should -Invoke Start-AdoDeployTest -Times 1 -Exactly -ParameterFilter {
                $Project -eq 'Acme.AI' -and $PipelineId -eq 115 -and (@($Parameters) -join ',') -eq 'deployDatabases,deployStime' -and $Branch -eq 'feature/5-x'
            }
            $s = (Get-FinalState $script:Data)['5']
            $s['runId'] | Should -Be 555
            $s['runAfterRevision'] | Should -Be 20   # la revisione con cui la card e entrata in Deploying to test
            # chi guarda la card trova il run da seguire e con quali parametri e partito
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match 'Deploy in Test accodato con deployDatabases, deployStime' -and $Text -match ([regex]::Escape('Acme.AI/_build/results?buildId=555')) }
        }

        It 'i deploy* dello YAML non scelti partono spenti' {
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 1 -Exactly -ParameterFilter { (@($Parameters) -join ',') -eq 'deployStime' -and (@($Disabled) -join ',') -eq 'deployDatabases' }
        }

        It 'con la run in corso i commenti si leggono una volta sola e lo YAML non si legge' {
            $global:World.Run['300'] = [pscustomobject]@{ State = 'inProgress'; Outcome = $null }
            $st = [hashtable]::new($script:StateInTest); $st['runId'] = 300; $st['runAfterRevision'] = 20
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-AdoDeployParameters -Times 0 -Exactly
            Should -Invoke Get-AdoComments -Times 1 -Exactly -ParameterFilter { $Id -eq 5 }
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
        }

        It 'prima del deploy commenti e YAML si leggono una volta per giro' {
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-AdoComments -Times 1 -Exactly -ParameterFilter { $Id -eq 5 }
            Should -Invoke Get-AdoDeployParameters -Times 1 -Exactly
        }

        It 'se lo YAML non si legge la card non salta il giro: niente deploy, passata del responsabile con l errore' {
            Mock Get-AdoDeployParameters { throw 'pipeline 115 non trovata' }
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            $out = Invoke-Cycle $script:Data
            $out | Should -Not -Match 'lettura non riuscita'
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' }
            $s = (Get-FinalState $script:Data)['5']
            $s['holdUnderConsideration']['reason'] | Should -Match '^non riesco a leggere i parametri del deploy in Test: .*pipeline 115 non trovata'
        }

        It 'senza la scelta del deploy del responsabile niente deploy: parte il responsabile per la passata, con il motivo' {
            $global:World.Comments['5'] = @()
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
            Should -Invoke Get-AdoDeployParameters -Times 0 -Exactly
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' }
            $s = (Get-FinalState $script:Data)['5']
            $s['holdUnderConsideration']['reason'] | Should -Be 'manca la scelta del deploy in Test del responsabile'
            $s['holdUnderConsideration']['target'] | Should -Be 'deploy'
        }

        It 'un parametro che lo YAML del ramo non ha: niente deploy, e dopo la passata on-hold con il nome' {
            $global:World.Comments['5'] = @(New-DeployComment 40 @('deployStime', 'deployVecchio'))
            $st = [hashtable]::new($script:StateInTest); $st['donePasses'] = @('parametroDeploySconosciuto')
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'parametro di deploy sconosciuto: deployVecchio' }
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'deploy'
        }

        It 'tolto l on-hold dopo un deploy fallito, dimentica il run fallito e riaccoda il deploy' {
            $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'failed' }
            $st = [hashtable]::new($script:StateInTest); $st['runId'] = 300; $st['runAfterRevision'] = 20; $st['onHoldFor'] = 'limite'
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 1 -Exactly
            $s = (Get-FinalState $script:Data)['5']
            $s['runId'] | Should -Be 555
            $s['onHoldFor'] | Should -BeNullOrEmpty
        }

        It 'una voce della mappa senza pipelineDeploy: niente da provare in Test, la card passa in Ready to merge senza deploy' {
            $areaEntry = [pscustomobject]@{ area = $script:Area; repo = 'Acme.AI'; folder = 'C:/develop/GIT/Acme.AI'; adoProject = 'Acme.AI'
                component = 'stime' }
            $global:EntryWithoutField = $areaEntry
            Mock Find-MapEntry { $global:EntryWithoutField }
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Ready to merge' }
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        }

        It 'AccodaDeployTest senza ramo salvato mette la card in on-hold' {
            $script:StateInTest['branch'] = $null; $script:StateInTest['prId'] = 9
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        }

        It 'se Azure DevOps rifiuta il deploy la card va in on-hold e il run non si salva' {
            Mock Start-AdoDeployTest { throw 'pipeline non trovata' }
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'AccodaDeployTest' -and $Text -match 'pipeline non trovata' }
            (Get-FinalState $script:Data)['5']['runId'] | Should -BeNullOrEmpty
        }

        It 'Deploying to test entrata da un altro utente o dallo smistatore: si accoda il deploy, la card non torna In review' {
            $global:World.History['5'] = New-FakeHistory 'deployingToTest' 'u-altro'
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-AdoDeployTest -Times 1 -Exactly
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'In review con la revisione superata: la card passa da sola Deploying to test, senza avviso, e il deploy parte al giro dopo' {
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Deploying to test' }
            Should -Invoke Add-AdoComment -Times 0 -Exactly
            Should -Invoke Send-TelegramNotice -Times 0 -Exactly
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
        }

        It 'deploy riuscito: la card passa in Automated test' {
            $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
            $st = [hashtable]::new($script:StateInTest); $st['runId'] = 300; $st['runAfterRevision'] = 20
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Automated test' }
            Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
        }

        It 'deploy riuscito con il tag human-test: la card passa in Human test, l avviso al richiedente viene al giro dopo' {
            $global:World.Cards = @(New-FakeCard 5 'deployingToTest' -Tag @($script:Cfg.States.tagAgents, $script:Cfg.States.tagHumanTest))
            $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
            $st = [hashtable]::new($script:StateInTest); $st['runId'] = 300; $st['runAfterRevision'] = 20
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Human test' }
            Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        }

        It 'In review con la revisione superata e un altra card dello stesso componente in Deploying to test: resta In review' {
            $global:World.Cards = @((New-FakeCard 5 'inReview'), (New-FakeCard 6 'deployingToTest'))
            $global:World.History['5'] = New-FakeHistory 'inReview'; $global:World.History['6'] = New-FakeHistory 'deployingToTest'
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            Invoke-Cycle $script:Data @{ Card = 5 } | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'Automated test con un task figlio aperto: il giro legge i task e riporta la card In development' {
            $global:World.Cards = @(New-FakeCard 5 'automatedTest')
            $global:World.History['5'] = New-FakeHistory 'automatedTest'
            $global:World.Task['5'] = @([pscustomobject]@{ Id = 63; Title = 'Passo aggiunto'; Description = 'd'; State = 'New' })
            $st = [hashtable]::new($script:StateInTest); $st['folder'] = $script:OkFolder; $st['prId'] = 9
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'In development' }
        }

        It 'Automated test con un commento di persona non letto: parte responsabile, non il collaudatore, e il commento risulta letto' {
            $global:World.Cards = @(New-FakeCard 5 'automatedTest')
            $global:World.History['5'] = New-FakeHistory 'automatedTest'
            $global:World.Comments['5'] = @([pscustomobject]@{ Id = 31; Author = 'Anna'; Text = 'Manca il totale'; When = '2026-11-02T09:00:00Z' })
            $st = [hashtable]::new($script:StateInTest); $st['folder'] = $script:OkFolder; $st['prId'] = 9
            Set-DepartureState $script:Data @{ '5' = $st }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Message -match 'Motivo: commentoInCollaudo' }
            Should -Invoke Start-RoleSession -Times 0 -Exactly -ParameterFilter { $Role -eq 'collaudatore' }
            (Get-FinalState $script:Data)['5']['lastComment'] | Should -Be 31
        }

        It 'In review con la revisione superata e un altra card dello stesso componente gia In Human test: resta In review' {
            $global:World.Cards = @((New-FakeCard 5 'inReview'), (New-FakeCard 6 'humanTest'))
            $global:World.History['5'] = New-FakeHistory 'inReview'; $global:World.History['6'] = New-FakeHistory 'humanTest'
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            $out = Invoke-Cycle $script:Data @{ Card = 5 }
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            $out | Should -Match 'card 5: in coda, un altra card dello stesso componente e in Test'
        }

        It 'In review con la revisione superata e un altra card dello stesso componente gia In Automated test: resta In review e il log dice quale' {
            $global:World.Cards = @((New-FakeCard 5 'inReview'), (New-FakeCard 6 'automatedTest'))
            $global:World.History['5'] = New-FakeHistory 'inReview'; $global:World.History['6'] = New-FakeHistory 'automatedTest'
            Set-DepartureState $script:Data @{ '5' = $script:StateInTest }
            $out = Invoke-Cycle $script:Data @{ Card = 5 }
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
            $out | Should -Match 'card 5: in coda, un altra card dello stesso componente e in Test \(stime, 1/1: card 6\)'
        }

        It 'Ready to merge: CompletaPr completa sul commit di testa letto nell istantanea, non su quello riletto (D52, gruppo 4)' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null; LastCommit = 'c-letto' }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly -ParameterFilter { $Id -eq 9 -and $Commit -eq 'c-letto' }
        }

        It 'Ready to merge con PR attiva: chiede il completamento, ma la card non si sposta prima che la PR sia completata' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly -ParameterFilter { $Id -eq 9 }
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'Ready to merge: completamento chiesto e PR ancora aperta al giro dopo: on-hold con il motivo, nessun secondo completamento' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ donePasses = @('prNonCompletata'); branch = 'feature/5-x'; prId = 9; completePr = '9@20' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'PR 9' -and $Text -match 'ancora aperta' }
        }

        It 'Ready to merge: se la PR non si completa la card non si sposta' {
            Mock Complete-AdoPr { throw 'TF401398: la policy Build non e soddisfatta' }
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $State -eq 'Ready to release' }
        }

        It 'Ready to merge senza una PR attiva sul ramo: on-hold, niente da completare' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            Set-DepartureState $script:Data @{ '5' = @{ donePasses = @('nessuna PR da completare sul ramo della card'); branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'nessuna PR da completare' }
        }

        It 'Ready to release con la PR ancora aperta: non si completa niente da qui' {
            $global:World.Cards = @(New-FakeCard 5 'readyToRelease')
            $global:World.History['5'] = New-FakeHistory 'readyToRelease'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9; folder = 'C:/wt/card-5' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 0 -Exactly
            Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'CompletaPr chiama Complete-AdoPr con il prId dello stato' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly -ParameterFilter { $Project -eq 'Acme.AI' -and $Repo -eq 'Acme.AI' -and $Id -eq 9 }
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        }

        It 'CompletaPr completa la PR attiva sul ramo, non un prId rimasto di una PR abbandonata' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 8 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly -ParameterFilter { $Id -eq 9 }
        }

        It 'CompletaPr senza una PR attiva con un Id ripiega sul prId salvato' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = $null; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 8 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly -ParameterFilter { $Id -eq 8 }
        }

        It 'CompletaPr senza nessun id di PR mette la card in on-hold e non completa niente' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = $null; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x' } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 0 -Exactly
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'Non so quale PR' }
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        }

        It 'CompletaPr ricorda la richiesta e lo scrive nel log; la card resta in Ready to merge finche la PR non e completata' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            (Get-FinalState $script:Data)['5']['completePr'] | Should -Be '9@20'
            (Get-Content (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Select-Object -First 1).FullName -Raw) | Should -Match 'card 5: chiesto il completamento della PR 9'
            # al giro dopo la PR e completata: la card passa in Ready to deploy (test) (D61)
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Complete-AdoPr -Times 1 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq 'Ready to deploy (test)' }
        }

        It 'Ready to merge legge anche la PR completata del ramo' {
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-AdoPr -ParameterFilter { $Branch -eq 'feature/5-x' -and $AlsoCompleted }
        }

        It 'CompletaPr rifiutata da una policy mette la card in on-hold con il testo dell errore' {
            Mock Complete-AdoPr { throw 'TF401398: la policy Build non e soddisfatta' }
            $global:World.Cards = @(New-FakeCard 5 'readyToMerge')
            $global:World.History['5'] = New-FakeHistory 'readyToMerge'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 1; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; prId = 9 } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -ParameterFilter { $Id -eq 5 -and $Text -match 'CompletaPr' -and $Text -match 'TF401398' }
        }
    }

    Context 'la quota (D51)' {
        BeforeEach {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            # senza un ESITO una sessione con il processo vivo e una pausa, non una fine: qui il processo e gia uscito
            Mock Test-AliveSession { $false }
            # l'ora di ripresa e nel futuro: un reset gia passato non terrebbe ferma la card nello stesso giro
            $script:Reset = (Get-Date).ToUniversalTime().AddHours(2)
            $script:Quota = @{
                five_hour = @{ Utilization = 1.0; ResetsAt = $script:Reset }
                seven_day = @{ Utilization = 0.37; ResetsAt = (Get-Date).ToUniversalTime().AddDays(3) }
            }
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $script:OkFolder } }
        }

        It 'una sessione finita sul limite: niente on-hold ne Telegram, pausa in quota.json, commento sulla card, esito limite nel registro' {
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Quota $script:Quota; $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $script:Reset }
            $global:World.Outcomes['sid-d'] = $e
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -ParameterFilter { $AddTag -contains 'on-hold' }
            Should -Invoke Send-TelegramNotice -Times 0 -Exactly
            Should -Invoke Start-RoleSession -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter {
                $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Text -match 'dev' -and $Text -match 'limite di token' -and $Text -match 'riprende da sola dopo le' -and -not $Mention }
            $s = (Get-FinalState $script:Data)['5']
            $s['onHoldFor'] | Should -Be 'quota'
            $s['session'] | Should -BeNullOrEmpty
            $s['lastSession']['dev']['id'] | Should -Be 'sid-d'
            $s['lastSession']['dev']['outcome'] | Should -BeNullOrEmpty
            $s['lastSession']['dev']['error'] | Should -BeFalse
            $q = Get-Quota -Path (Join-Path $script:Data 'quota.json')
            $q['pauseWindow'] | Should -Be 'five_hour'
            (ConvertTo-DataUtc $q['pauseUntil']) | Should -Be ($script:Reset.AddMinutes([double]$script:Cfg.Limits.quotaMarginMinutes))
            $q['fiveHour']['utilization'] | Should -Be 1
            $q['sevenDay']['utilization'] | Should -Be 0.37
            $r = Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json
            @($r).Count | Should -Be 1
            $r.outcome | Should -Be 'limite'
            # i consumi si sommano come per ogni sessione finita
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Fields.Count -gt 0 }
        }

        It 'passata la pausa la card riprende la sessione con --resume e un messaggio che dice del limite di token' {
            $e = New-FakeOutcome $true $null $true
            # la finestra piena e quella della pausa: il suo reset e passato con lei (D60: altrimenti la soglia delle 5 ore la fermerebbe)
            $past = (Get-Date).ToUniversalTime().AddHours(-1)
            $e | Add-Member Quota @{ five_hour = @{ Utilization = 1.0; ResetsAt = $past } }; $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $past }
            $global:World.Outcomes['sid-d'] = $e
            # un reset gia passato (piu il margine): al giro stesso la pausa e finita e la sessione riprende
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -ParameterFilter { $AddTag -contains 'on-hold' }
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Resume -eq 'sid-d' -and $Message -match 'limite di token' -and $Message -notmatch 'tolto l.on-hold' }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -BeNullOrEmpty
        }

        It 'un limite senza reset (Limite nullo) resta una sessione fallita: on-hold come prima' {
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Quota $script:Quota; $e | Add-Member Limit $null
            $global:World.Outcomes['sid-d'] = $e
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'sessione'
        }

        It 'una sessione normale aggiorna la lettura della quota e non scrive nessuna pausa' {
            $e = New-FakeOutcome $true 'fatto'
            $e | Add-Member Quota @{ five_hour = @{ Utilization = 0.38; ResetsAt = $script:Reset }; seven_day = @{ Utilization = 0.26; ResetsAt = $script:Reset.AddDays(3) } }
            $e | Add-Member Limit $null
            $global:World.Outcomes['sid-d'] = $e
            Invoke-Cycle $script:Data | Out-Null
            $q = Get-Quota -Path (Join-Path $script:Data 'quota.json')
            $q['read'] | Should -Not -BeNullOrEmpty
            $q['fiveHour']['utilization'] | Should -Be 0.38
            $q['sevenDay']['utilization'] | Should -Be 0.26
            (ConvertTo-DataUtc $q['fiveHour']['resetsAt']) | Should -Be $script:Reset
            $q.ContainsKey('pauseUntil') | Should -BeFalse
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Not -Be 'quota'
        }

        It 'una pausa gia scritta e piu lunga (limite settimanale) non si accorcia con un limite di 5 ore' {
            $long = (Get-Date).ToUniversalTime().AddDays(3)
            Save-Quota -Quota @{ pauseUntil = $long.ToString('o'); pauseWindow = 'seven_day' } -Path (Join-Path $script:Data 'quota.json')
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Quota $script:Quota; $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $script:Reset }
            $global:World.Outcomes['sid-d'] = $e
            Invoke-Cycle $script:Data | Out-Null
            $q = Get-Quota -Path (Join-Path $script:Data 'quota.json')
            $q['pauseWindow'] | Should -Be 'seven_day'
            (ConvertTo-DataUtc $q['pauseUntil']) | Should -Be (ConvertTo-DataUtc $long.ToString('o'))
        }

        It 'con -WhatIf il limite non scrive niente' {
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Quota $script:Quota; $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $script:Reset }
            $global:World.Outcomes['sid-d'] = $e
            $out = Invoke-Cycle $script:Data @{ WhatIf = $true }
            $out | Should -Match 'limite di token'
            Test-Path (Join-Path $script:Data 'quota.json') | Should -BeFalse
            Should -Invoke Add-AdoComment -Times 0 -Exactly
        }
    }

    Context 'gli on-hold che si tolgono da soli (D51, gruppo 2)' {
        BeforeEach {
            $script:Hold = @($script:Cfg.States.tagAgents, $script:Cfg.States.tagOnHold)
            $script:Reset = (Get-Date).ToUniversalTime().AddHours(-1)
            Mock Test-AliveSession { $false }
        }

        It 'sessione chiusa per silenzio: holdCause silenzio, e Set-InAttesa scrive la riga di log dell on-hold' {
            Mock Test-AliveSession { $true }
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            # secondo fermo (ripreseAutomatiche 1): l'on-hold resta e il segno si vede; al primo si scioglierebbe nello stesso giro
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive; automaticResumes = 1 } }
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-60))
            Invoke-Cycle $script:Data | Out-Null
            $s = (Get-FinalState $script:Data)['5']
            $s['onHoldFor'] | Should -Be 'sessione'
            $s['holdCause'] | Should -Be 'silenzio'
            (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 5: on-hold: .*silenzio.* \(per sessione\)'
        }

        It 'processo morto senza result: holdCause morta (al secondo fermo, cosi resta visibile)' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive; automaticResumes = 1 } }
            $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-1))
            Invoke-Cycle $script:Data | Out-Null
            (Get-FinalState $script:Data)['5']['holdCause'] | Should -Be 'morta'
        }

        It 'sessione fallita con un result (errore vero): holdCause fallita, e il giro dopo la lascia in on-hold' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
            $e = New-FakeOutcome $true $null $true
            $e | Add-Member Limit $null; $e | Add-Member Quota $null
            $global:World.Outcomes['sid-d'] = $e
            Invoke-Cycle $script:Data | Out-Null
            (Get-FinalState $script:Data)['5']['holdCause'] | Should -Be 'fallita'
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' $script:Hold)
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -ParameterFilter { $RemoveTag }
        }

        It 'primo silenzio o processo morto: niente on-hold, Telegram o menzione; un commento, la ripresa nello stesso giro con il messaggio dello smistatore, donePasses intatte (<Caso>)' -ForEach @(@{ Case = 'silenzio' }, @{ Case = 'morta' }) {
                if ($case -eq 'silenzio') { Mock Test-AliveSession { $true } } else { Mock Test-AliveSession { $false } }
                $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
                $global:World.History['5'] = New-FakeHistory 'inDevelopment'
                Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $script:OkFolder; donePasses = @('chiave-di-prima') } }
                $minutes = if ($case -eq 'silenzio') { -60 } else { -1 }
                $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes($minutes))
                Invoke-Cycle $script:Data | Out-Null
                Should -Invoke Set-AdoCard -Times 0 -ParameterFilter { $AddTag -contains 'on-hold' }
                Should -Invoke Send-TelegramNotice -Times 0 -Exactly
                Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match '^\[smistatore\] La sessione di dev' -and $Text -match 'una volta' -and -not $Mention }
                Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match 'Sessione sid-nuova' }
                Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Resume -eq 'sid-d' -and $Message -match 'chiusa dallo smistatore' -and $Message -notmatch 'tolto l.on-hold' }
                $s = (Get-FinalState $script:Data)['5']
                $s['automaticResumes'] | Should -Be 1
                $s['onHoldFor'] | Should -BeNullOrEmpty
                $s['removedHoldByDispatcher'] | Should -BeNullOrEmpty
                @($s['donePasses']) | Should -Be @('chiave-di-prima')
                (Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json | Select-Object -Last 1).outcome | Should -Be $(if ($Case -eq 'silenzio') { 'silenzio' } else { 'errore' })
        }

        It 'al secondo fermo uguale (automaticResumes 1) l on-hold resta' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; holdCause = 'silenzio'; automaticResumes = 1; lastRole = 'dev'; folder = $script:OkFolder } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Add-AdoComment -Times 0 -Exactly
        }

        It 'una persona che toglie il tag dopo il secondo fermo: automaticResumes si azzera e le passate si svuotano' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; automaticResumes = 1; donePasses = @('chiave-di-prima'); lastRole = 'dev'; folder = $script:OkFolder
                lastSession = @{ dev = @{ id = 'sid-d'; outcome = $null; end = $null } } } }
            Invoke-Cycle $script:Data | Out-Null
            $s = (Get-FinalState $script:Data)['5']
            $s['automaticResumes'] | Should -Be 0
            @($s['donePasses']).Count | Should -Be 0
        }

        It 'limite di prima di D51 con il reset passato: TogliAttesa con Per quota, poi la ripresa con DopoQuota' {
            $global:World.Cards = @(New-FakeCard 5 'inReview' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; lastRole = 'reviewer'; branch = 'feature/5-x'; folder = $script:OkFolder
                lastSession = @{ reviewer = @{ id = 'sid-v'; outcome = $null; end = '2026-11-20T10:00:00Z'; error = $true; text = "You've hit your 5-hour limit - resets 9pm" } } } }
            $e = New-FakeOutcome $true $null $true "You've hit your 5-hour limit - resets 9pm"
            $e | Add-Member Limit @{ Window = 'five_hour'; Reset = $script:Reset }
            $global:World.Outcomes['sid-v'] = $e
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-SessionOutcome -ParameterFilter { $Id -eq 'sid-v' }
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $RemoveTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match "tolgo l'on-hold: .*limite" }
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'quota'
            $global:World.Cards = @(New-FakeCard 5 'inReview')
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'reviewer' -and $Resume -eq 'sid-v' -and $Message -match 'limite di token' }
        }

        It 'limite con il reset non ancora passato, o senza reset: resta on-hold' {
            $global:World.Cards = @(New-FakeCard 5 'inReview' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; lastRole = 'reviewer'; branch = 'feature/5-x'; folder = $script:OkFolder
                lastSession = @{ reviewer = @{ id = 'sid-v'; outcome = $null; error = $true; text = "You've hit your 5-hour limit" } } } }
            $e = New-FakeOutcome $true $null $true "You've hit your 5-hour limit"
            $e | Add-Member Limit @{ Window = 'five_hour'; Reset = (Get-Date).ToUniversalTime().AddHours(2) }
            $global:World.Outcomes['sid-v'] = $e
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            $e.Limit = $null
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'il jsonl di una sessione si legge solo per le card in on-hold per il limite' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; holdCause = 'fallita'; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'sid-d'; error = $true; text = 'hit your limit' } } } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Get-SessionOutcome -Times 0 -Exactly
        }

        It 'on-hold per validazioni rosse con la validazione ora verde: TogliAttesa con Per limite, poi contatori a zero e reviewer' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'limite'; consecutiveFailures = 3; branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev'
                lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-20T10:00:00Z' } } } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $RemoveTag -contains 'on-hold' }
            $s = (Get-FinalState $script:Data)['5']
            $s['onHoldFor'] | Should -Be 'limite'
            $s['consecutiveFailures'] | Should -Be 3
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            Invoke-Cycle $script:Data | Out-Null
            $s = (Get-FinalState $script:Data)['5']
            $s['consecutiveFailures'] | Should -Be 0
            $s['removedHoldByDispatcher'] | Should -BeNullOrEmpty
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'reviewer' }
        }

        It 'on-hold per il deploy non si scioglie mai' {
            $global:World.Cards = @(New-FakeCard 5 'deployingToTest' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'deployingToTest'
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'deploy'; holdCause = 'silenzio'; branch = 'feature/5-x'; folder = $script:OkFolder } }
            Invoke-Cycle $script:Data | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly
        }

        It 'con -WhatIf dice che toglierebbe l on-hold e non scrive niente' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment' $script:Hold)
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 78; UrlLog = 'https://log/78' }
            Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'limite'; consecutiveFailures = 3; branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'dev' } }
            $out = Invoke-Cycle $script:Data @{ WhatIf = $true }
            $out | Should -Match 'TogliAttesa'
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'limite'
        }
    }

    It 'la ripresa dopo on-hold riprende la sessione di prima con --resume e svuota onHoldFor' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; folder = $script:OkFolder; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'sid-vecchia'; outcome = $null; end = $null } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'reviewer' -and $Resume -eq 'sid-vecchia' }
        $s = (Get-FinalState $script:Data)['5']
        $s['onHoldFor'] | Should -BeNullOrEmpty
        $s['session']['isResumed'] | Should -BeTrue
    }

    It 'la ripresa dopo on-hold dice alla sessione di rileggere il brief e i commenti, che possono essere cambiati' {
        # card 23: la sessione ripresa ha rifatto la conclusione di prima ("non c'e niente di nuovo") con la regola gia cambiata
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; folder = $script:OkFolder; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'sid-vecchia'; outcome = $null; end = $null } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Message -match 'on-hold' -and $Message -match 'ruoli[\\/]reviewer\.md' -and $Message -match 'commenti' }
    }

    It 'AzzeraContatori azzera i contatori nello stato' {
        $global:World.Cards = @(New-FakeCard 5 'needsClarification')
        $global:World.History['5'] = New-FakeHistory 'needsClarification'
        Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'limite'; reviewCycles = 2; consecutiveFailures = 3; acceptanceCycles = 2 } }
        Invoke-Cycle $script:Data | Out-Null
        $s = (Get-FinalState $script:Data)['5']
        $s['reviewCycles'] | Should -Be 0
        $s['acceptanceCycles'] | Should -Be 0
        $s['consecutiveFailures'] | Should -Be 0
        $s['onHoldFor'] | Should -BeNullOrEmpty
    }

    It 'un limite per repo si calcola su tutte le card: Ready to develop aspetta se un altra e In development sullo stesso repo' {
        $global:World.Cards = @((New-FakeCard 5 'readyToDevelop'), (New-FakeCard 6 'inDevelopment' -Assigned 'u-collega'))
        $global:World.History['5'] = New-FakeHistory 'readyToDevelop'; $global:World.History['6'] = New-FakeHistory 'inDevelopment'
        $out = Invoke-Cycle $script:Data
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        Should -Invoke Start-RoleSession -Times 0 -Exactly
    }

    Context 'le card della funzionalita (D52, gruppo 3)' {
        BeforeEach {
            # La Feature 7 con le sue figlie: le card 5 e 6 (della funzionalita) e la 22, la card di chiusura. Il ramo della funzionalita su
            # origin lo da Get-AdoRamoCard; Publish-RamoFunzionalita lo crea.
            $script:RootF = New-TestRoot -Folder $TestDrive -Limits @{ activeFeatureGroups = $true }
            $global:Fx = @{ Feature = 'New'; Branch = $null; Created = 0; TagClosing = $script:Cfg.States.tagClosing; CardState = (St 'readyToDevelop'); ClosingState = (St 'draft') }
            Mock Get-AdoFeature { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'La funzione'; State = $global:Fx.Feature; Tag = @(); Area = 'x'; ChildrenIds = @(5, 6, 22) } }
            Mock Get-AdoFeatureChildren { @(
                    [pscustomobject]@{ Id = 5; State = $global:Fx.CardState; Tag = @(); Type = 'User Story' }
                    [pscustomobject]@{ Id = 6; State = $global:Fx.CardState; Tag = @(); Type = 'User Story' }
                    [pscustomobject]@{ Id = 22; State = $global:Fx.ClosingState; Tag = @($global:Fx.TagClosing); Type = 'User Story' }) }
            Mock Get-AdoCardBranch { $global:Fx.Branch }
            Mock Publish-FeatureGroupBranch { $global:Fx.Created++; $global:Fx.Branch = 'feature/f7-la-funzione'; 'feature/f7-la-funzione' }
            Mock Set-AdoFeatureState { 1 }
            $global:WtFolder = Join-Path $TestDrive 'wt-card-5'
            New-Item -ItemType Directory $global:WtFolder -Force | Out-Null
        }
        BeforeAll {
            # una card figlia della Feature 7, con la sua storia nello stato dato
            function New-FakeFeatureGroup($Id, [string]$Key) {
                $c = New-FakeCard $Id $Key
                $c | Add-Member -NotePropertyName ParentId -NotePropertyValue 7
                $global:World.History["$Id"] = New-FakeHistory $Key
                $c
            }
        }

        It 'Ready to develop senza il ramo: lo crea nella copia principale, il worktree parte da li, la Feature passa Active, dev parte con la base' {
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Publish-FeatureGroupBranch -Times 1 -Exactly -ParameterFilter {
                $Main -eq 'C:/develop/GIT/Acme.AI' -and $Feature.Id -eq 7 -and $TagBug -eq 'bug' }
            Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Base -eq 'feature/f7-la-funzione' -and $Card.Id -eq 5 }
            Should -Invoke Set-AdoFeatureState -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 7 -and $State -eq 'Active' }
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq (St 'inDevelopment') }
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Base -eq 'feature/f7-la-funzione' }
            (Get-FinalState $script:Data)['5']['destination'] | Should -Be 'feature/f7-la-funzione'
        }

        It 'due card della stessa Feature nello stesso giro: il ramo si crea una volta e la Feature si attiva una volta' {
            $root = New-TestRoot -Folder $TestDrive -Limits @{ cardsInDevelopmentPerRepo = 5; activeSessions = 5; activeFeatureGroups = $true }
            $global:World.Cards = @((New-FakeFeatureGroup 5 'readyToDevelop'), (New-FakeFeatureGroup 6 'readyToDevelop'))
            Invoke-Cycle $script:Data @{ Root = $root } | Out-Null
            Should -Invoke Publish-FeatureGroupBranch -Times 1 -Exactly
            Should -Invoke Set-AdoFeatureState -Times 1 -Exactly
            Should -Invoke New-WorktreeCard -Times 2 -Exactly -ParameterFilter { $Base -eq 'feature/f7-la-funzione' }
            Should -Invoke Start-RoleSession -Times 2 -Exactly -ParameterFilter { $Role -eq 'dev' }
        }

        It 'con il ramo gia su origin e la Feature Active non crea e non aggiorna niente: solo il worktree dalla base' {
            $global:Fx.Branch = 'feature/f7-gia-pubblicato'; $global:Fx.Feature = 'Active'
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Publish-FeatureGroupBranch -Times 0 -Exactly
            Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
            Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Base -eq 'feature/f7-gia-pubblicato' }
        }

        It 'se la creazione del ramo fallisce la card va in on-hold con il motivo e il worktree non si crea' {
            Mock Publish-FeatureGroupBranch { throw 'push rifiutato' }
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
            Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'push rifiutato' -and $Text -match 'CreaRamoFunzionalita' }
            Should -Invoke New-WorktreeCard -Times 0 -Exactly
        }

        It 'una card isolata non cambia: il worktree senza base, nessuna destinazione salvata, dev parte con develop' {
            $global:World.Cards = @(New-FakeCard 5 'readyToDevelop')
            $global:World.History['5'] = New-FakeHistory 'readyToDevelop'
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter { -not $Base }
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Base -eq 'develop' }
            Should -Invoke Publish-FeatureGroupBranch -Times 0 -Exactly
            (Get-FinalState $script:Data)['5'].Contains('destination') | Should -BeFalse
        }

        It 'ApriPr apre la PR verso la destinazione salvata nello stato della card' {
            $global:World.Cards = @(New-FakeFeatureGroup 5 'inDevelopment')
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; destination = 'feature/f7-la-funzione'; folder = $script:OkFolder; lastRole = 'dev'
                lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' -and $Destination -eq 'feature/f7-la-funzione' }
            Should -Invoke Get-AdoPr -ParameterFilter { $Destination -eq 'feature/f7-la-funzione' }
        }

        It 'ApriPr di una card isolata va verso develop, anche con uno stato di prima di D52 senza destinazione' {
            $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
            $global:World.History['5'] = New-FakeHistory 'inDevelopment'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter { $Destination -eq 'develop' }
        }

        It 'RimuoviWorktree passa la destinazione: il ramo locale si cancella se e unito nel ramo della funzionalita' {
            $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'automatedTest')
            $global:World.Cards = @(New-FakeFeatureGroup 5 'inFeatureBranch')
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; destination = 'feature/f7-la-funzione'; folder = 'C:/wt/card-5'; prId = 9 } }
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' -and $Destination -eq 'feature/f7-la-funzione' }
            $s = (Get-FinalState $script:Data)['5']
            $s['folder'] | Should -BeNullOrEmpty
            $s['branch'] | Should -BeNullOrEmpty
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $State }
        }

        It 'In feature branch con la card di chiusura in Ready to release: la card la segue' {
            $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'readyToRelease')
            $global:World.Cards = @(New-FakeFeatureGroup 5 'inFeatureBranch')
            Set-DepartureState $script:Data @{ '5' = @{ branch = $null; folder = $null; prId = 9; destination = 'feature/f7-la-funzione' } }
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq (St 'readyToRelease') }
        }

        It 'una lettura della funzionalita fallita: la card non fa niente, nessun on-hold, e il giro lo scrive nel log' {
            Mock Get-AdoFeature { throw 'ADO non risponde' }
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            $out = Invoke-Cycle $script:Data @{ Root = $script:RootF }
            Should -Invoke New-WorktreeCard -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 0 -Exactly
            Should -Invoke Start-RoleSession -Times 0 -Exactly
            (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 5: .*non si legge.*ADO non risponde'
        }

        It 'con l interruttore activeFeatureGroups spento una chiusura taggata a mano non accende niente: la card e isolata e la Feature non si legge' {
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            # spento esplicitamente: non dipende dal valore di config/limiti.json
            Invoke-Cycle $script:Data @{ Root = (New-TestRoot -Folder $TestDrive -Limits @{ activeFeatureGroups = $false }) } | Out-Null
            Should -Invoke Get-AdoFeature -Times 0 -Exactly
            Should -Invoke Publish-FeatureGroupBranch -Times 0 -Exactly
            Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter { -not $Base }
            (Get-FinalState $script:Data)['5'].Contains('destination') | Should -BeFalse
        }

        It 'AggiornaFeature che fallisce non ferma la card: una riga ERRORE nel log, niente on-hold, la card va avanti' {
            Mock Set-AdoFeatureState { throw 'permesso negato' }
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $State -eq (St 'inDevelopment') }
            Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' }
            (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'ERRORE.*Feature 7.*permesso negato'
        }

        It 'RilanciaScadute rilancia le validazioni della PR verso la destinazione salvata' {
            Mock Start-AdoReevaluation { 1 }
            $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToMerge')
            $global:World.Pr['feature/5-x'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'scaduta'; BuildId = 58; UrlLog = $null }
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; destination = 'feature/f7-la-funzione'; folder = $script:OkFolder; prId = 9 } }
            Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
            Should -Invoke Start-AdoReevaluation -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/5-x' -and $Destination -eq 'feature/f7-la-funzione' -and $Expired }
        }

        Context 'presa in carico' {
            It 'una card In feature branch senza stato locale non ricrea il worktree: salva il prId della PR collegata e basta' {
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'automatedTest')
                Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 951; State = 'completed' } }
                $global:World.Cards = @(New-FakeFeatureGroup 5 'inFeatureBranch')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke New-WorktreeFromRemote -Times 0 -Exactly
                Should -Invoke New-WorktreeCard -Times 0 -Exactly
                (Get-FinalState $script:Data)['5']['prId'] | Should -Be 951
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
            }
            It 'una card In feature branch con la PR collegata non completata va in on-hold: non so cosa e unito' {
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'automatedTest')
                Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 951; State = 'active' } }
                $global:World.Cards = @(New-FakeFeatureGroup 5 'inFeatureBranch')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
                Should -Invoke New-WorktreeFromRemote -Times 0 -Exactly
            }
            It 'una card della funzionalita presa in carico in development salva la destinazione: la sua PR non deve finire su develop' {
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'
                $global:World.Cards = @(New-FakeFeatureGroup 5 'inDevelopment')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke New-WorktreeFromRemote -Times 1 -Exactly
                (Get-FinalState $script:Data)['5']['destination'] | Should -Be 'feature/f7-la-funzione'
            }
            It 'una card della funzionalita senza ramo suo su origin riparte dalla base, non da develop' {
                Mock New-WorktreeFromRemote { $null }
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'
                $global:World.Cards = @(New-FakeFeatureGroup 5 'inDevelopment')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke New-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Base -eq 'feature/f7-la-funzione' }
                (Get-FinalState $script:Data)['5']['destination'] | Should -Be 'feature/f7-la-funzione'
            }
            It 'una card Ready to release della funzionalita si adotta con la sola PR collegata, anche se il ramo della funzionalita non c e piu su origin' {
                Mock New-WorktreeFromRemote { $null }
                $global:Fx.Branch = $null; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'readyToRelease')
                Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 951; State = 'completed' } }
                $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToRelease')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                (Get-FinalState $script:Data)['5']['prId'] | Should -Be 951
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
                Should -Invoke New-WorktreeCard -Times 0 -Exactly
            }
            It 'una card In feature branch salva la destinazione adottandola: il giro dopo e ancora della funzionalita' {
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'automatedTest')
                Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 951; State = 'completed' } }
                $global:World.Cards = @(New-FakeFeatureGroup 5 'inFeatureBranch')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                (Get-FinalState $script:Data)['5']['destination'] | Should -Be 'feature/f7-la-funzione'
            }
        }

        # D52, gruppo 4: la card di chiusura (22) della Feature 7, con le sorelle 5 e 6. Non ha worktree: nello stato ha come ramo quello della
        # funzionalita, come destinazione develop e la cartella vuota.
        Context 'la card di chiusura (gruppo 4)' {
            BeforeEach {
                $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'; $global:Fx.CardState = (St 'inFeatureBranch')
                Mock Get-AdoBuildErrors { 'errori della build' }
                Mock Start-AdoReevaluation { 1 }
                $script:PrFeatureGroup = 'feature/f7-la-funzione'
                $script:ClosingState = { param($Other = @{}) $s = @{ branch = 'feature/f7-la-funzione'; destination = 'develop'; folder = $null; lastRole = 'responsabile' }; foreach ($k in $Other.Keys) { $s[$k] = $Other[$k] }; $s }
            }

            It 'Ready to develop senza il ramo salvato: lo imposta dalla funzionalita (destinazione develop, nessuna cartella) e non crea ne worktree ne PR nello stesso giro' {
                $global:Fx.ClosingState = (St 'readyToDevelop')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                $s = (Get-FinalState $script:Data)['22']
                $s['branch'] | Should -Be 'feature/f7-la-funzione'
                $s['destination'] | Should -Be 'develop'
                $s['folder'] | Should -BeNullOrEmpty
                Should -Invoke New-WorktreeCard -Times 0 -Exactly
                Should -Invoke New-WorktreeFromRemote -Times 0 -Exactly
                Should -Invoke New-AdoPr -Times 0 -Exactly
                Should -Invoke Start-RoleSession -Times 0 -Exactly
            }

            It 'Ready to develop con il ramo salvato e senza PR: apre la PR ramo della funzionalita -> develop, titolo feat, e ne salva il prId' {
                $global:Fx.ClosingState = (St 'readyToDevelop')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke New-AdoPr -Times 1 -Exactly -ParameterFilter {
                    $Branch -eq 'feature/f7-la-funzione' -and $Destination -eq 'develop' -and $Title -eq 'feat: Titolo della card 22' -and $CardId -eq 22 }
                (Get-FinalState $script:Data)['22']['prId'] | Should -Be 77
                Should -Invoke New-WorktreeCard -Times 0 -Exactly
                Should -Invoke Start-RoleSession -Times 0 -Exactly
            }

            It 'la PR verde la porta In Deploying to test; la sessione di dev non parte mai' {
                $global:Fx.ClosingState = (St 'readyToDevelop')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $State -eq (St 'deployingToTest') }
                Should -Invoke Start-RoleSession -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['prId'] | Should -Be 9
            }

            It 'la PR rossa, con la build gia gestita dal responsabile (handledCiFailure), la ferma senza on-hold e senza sessioni, e il log dice perche' {
                $global:Fx.ClosingState = (St 'readyToDevelop')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'https://ado/58'; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ handledCiFailure = 58 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $BuildId -eq 58 }
                Should -Invoke Set-AdoCard -Times 0 -Exactly
                Should -Invoke Start-RoleSession -Times 0 -Exactly
                (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 22: .*validazione della PR e rossa.*errori della build'
            }

            It 'Deploying to test accoda il deploy dal ramo della funzionalita salvato' {
                $global:Fx.ClosingState = (St 'deployingToTest')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'deployingToTest')
                $global:World.Comments['22'] = @(New-DeployComment 40 @('deployStime'))
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Start-AdoDeployTest -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/f7-la-funzione' }
            }

            It 'Automated test: il collaudatore parte nel worktree in sola lettura della chiusura (detached su origin/<ramo>), con la base develop e l impronta D39' {
                Mock Update-ClosingWorktree { [pscustomobject]@{ Folder = $global:WtFolder; Branch = $null } }
                $global:Fx.ClosingState = (St 'automatedTest')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'automatedTest')
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Update-ClosingWorktree -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/f7-la-funzione' -and $Card.Id -eq 22 }
                Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
                    $Role -eq 'collaudatore' -and $Folder -eq $global:WtFolder -and $Base -eq 'develop' }
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
                $st = (Get-FinalState $script:Data)['22']
                $st['folder'] | Should -Be $global:WtFolder
                $st['branch'] | Should -Be 'feature/f7-la-funzione'
                $st['session']['fingerprint'] | Should -Not -BeNullOrEmpty
            }

            It 'la ripresa del collaudatore (on-hold tolto: <Per>) rinnova il worktree e riprende la sessione' -ForEach @(@{ Target = 'sessione' }, @{ Target = 'quota' }) {
                Mock Update-ClosingWorktree { [pscustomobject]@{ Folder = $global:WtFolder; Branch = $null } }
                $global:Fx.ClosingState = (St 'automatedTest')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'automatedTest')
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20; onHoldFor = $Target; lastRole = 'collaudatore'; folder = $global:WtFolder
                    lastSession = @{ collaudatore = @{ id = 'c1'; role = 'collaudatore'; start = '2026-11-02T09:00:00Z'; end = $null; outcome = $null; error = $false; reason = 'collaudo' } } }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Update-ClosingWorktree -Times 1 -Exactly
                Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'collaudatore' -and $Resume -eq 'c1' -and $Folder -eq $global:WtFolder }
                Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
            }

            It 'se il worktree della chiusura non si prepara la card va in on-hold con il motivo e il collaudatore non parte' {
                Mock Update-ClosingWorktree { throw 'git fetch fallito' }
                $global:Fx.ClosingState = (St 'automatedTest')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'automatedTest')
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Start-RoleSession -Times 0 -Exactly -ParameterFilter { $Role -eq 'collaudatore' }
            }

            It 'una card isolata senza worktree continua a non far partire il collaudatore: la regola resta' {
                $global:World.Cards = @(New-FakeCard 5 'automatedTest')
                $global:World.History['5'] = New-FakeHistory 'automatedTest'
                Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $null; lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'fatto'; end = '2026-11-01T10:00:00Z' }; reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T11:00:00Z' } } } }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Start-RoleSession -Times 0 -Exactly -ParameterFilter { $Role -eq 'collaudatore' }
            }

            It 'Ready to merge con il commit diverso dal deploy: torna in Ready to develop e ricorda la testa della PR (commitReturn)' {
                $global:Fx.ClosingState = (St 'readyToMerge')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToMerge')
                $global:World.Run['555'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded'; Url = 'u'; SourceVersion = 'c1' }
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null; LastCommit = 'c2' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $State -eq (St 'readyToDevelop') }
                Should -Invoke Complete-AdoPr -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['commitReturn'] | Should -Be 'c2'
            }

            It 'Ready to merge, PR completata: Ready to deploy (test) (D61), la Feature Resolved e ricordata nello stato; nessun worktree da togliere' {
                $global:Fx.ClosingState = (St 'readyToMerge')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToMerge')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $State -eq (St 'readyToDeployTest') }
                Should -Invoke Set-AdoFeatureState -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 7 -and $State -eq 'Resolved' }
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
                Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
            }

            It 'se la Feature non passa Resolved (errore) la card va comunque in Ready to deploy (test), e il giro dopo riprova senza ricordarla ancora' {
                Mock Set-AdoFeatureState { throw 'permesso negato' }
                $global:Fx.ClosingState = (St 'readyToMerge')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToMerge')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $State -eq (St 'readyToDeployTest') }
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -BeNullOrEmpty
                # il giro dopo: la card e in Ready to release, la Feature e ancora Active
                $global:Fx.ClosingState = (St 'readyToRelease')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToRelease')
                Mock Set-AdoFeatureState { 1 }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                # due chiamate in tutto: quella fallita del primo giro e la nuova (i Mock contano anche la prima)
                Should -Invoke Set-AdoFeatureState -Times 2 -Exactly -ParameterFilter { $FeatureId -eq 7 -and $State -eq 'Resolved' }
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
            }

            # D52, gruppo 5: le correzioni. Il responsabile ha finito in Automated test (collaudo respinto) dopo aver scritto la correzione.
            Context 'le correzioni e la Bug allinea-develop (gruppo 5)' {
                BeforeEach {
                    # come i creatori veri: DopoNascita gira appena la Bug esiste (e li lo smistatore scrive la marca sulla card di chiusura)
                    Mock New-FeatureGroupCorrectionCard { if ($AfterBirth) { [void](& $AfterBirth ([pscustomobject]@{ Id = 300 })) }; [pscustomobject]@{ Id = 300 } }
                    Mock New-CardAlignDevelop { if ($AfterBirth) { [void](& $AfterBirth ([pscustomobject]@{ Id = 400 })) }; [pscustomobject]@{ Id = 400 } }
                    $global:Fx.ClosingState = (St 'automatedTest')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'automatedTest')
                    $script:LeadSession = @{ responsabile = @{ id = 'r1'; role = 'responsabile'; start = '2026-11-02T11:00:00Z'; end = '2026-11-02T11:30:00Z'; outcome = 'fatto'; error = $false; reason = 'collaudoRespinto' } }
                    $script:CorrectionDeparture = { Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20; lastSession = $script:LeadSession }) } }
                }

                It 'la correzione tecnica diventa una Bug figlia della Feature (area della Feature, assegnata allo smistatore), e la chiave si ricorda' {
                    $global:World.Comments['22'] = @(New-CorrectionComment 55 'tecnico')
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-FeatureGroupCorrectionCard -Times 1 -Exactly -ParameterFilter {
                        $Feature.Id -eq 7 -and $Closing -eq 22 -and $Correction.Id -eq 55 -and $Correction.Type -eq 'tecnico' -and
                        $Correction.Title -eq 'Il totale non somma' -and $Correction.Description -eq 'Il totale ignora le righe scontate.' }
                    @((Get-FinalState $script:Data)['22']['doneCorrections']) | Should -Contain '55'
                    Should -Invoke Add-AdoComment -Times 0 -Exactly -ParameterFilter { $Id -eq 300 }
                    Should -Invoke Start-RoleSession -Times 0 -Exactly
                    (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 22: .*correzione.*Bug 300'
                }

                It 'appena la Bug esiste scrive sulla card di chiusura il commento con la marca (Correzione #<commento> -> Bug <id>), con la configurazione data da lui' {
                    $global:World.Comments['22'] = @(New-CorrectionComment 55 'tecnico')
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $Text -eq '[smistatore] Correzione #55 -> Bug 300' }
                    Should -Invoke New-FeatureGroupCorrectionCard -Times 1 -Exactly -ParameterFilter { $null -ne $Config -and $Config.States.tagAgents -eq 'agents' }
                }

                It 'stato locale vuoto con i commenti storici (la correzione e la marca della sua Bug): nessuna Bug nuova' {
                    $global:World.Comments['22'] = @((New-CorrectionComment 55 'tecnico'), [pscustomobject]@{ Id = 56; Author = 'Titolare'; When = '2026-11-02T11:31:00Z'; Text = '[smistatore] Correzione #55 -> Bug 300' })
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-FeatureGroupCorrectionCard -Times 0 -Exactly
                }

                It 'una correzione, una Bug: il giro dopo non la rifa' {
                    $global:World.Comments['22'] = @(New-CorrectionComment 55 'tecnico')
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-FeatureGroupCorrectionCard -Times 1 -Exactly
                }

                It 'la correzione di prodotto resta in Draft (lo decide la card creata) e la Bug porta un commento che menziona Titolare' {
                    $global:World.Comments['22'] = @(New-CorrectionComment 56 'prodotto' 'Quale arrotondamento')
                    Mock New-FeatureGroupCorrectionCard { [pscustomobject]@{ Id = 301 } }
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-FeatureGroupCorrectionCard -Times 1 -Exactly -ParameterFilter { $Correction.Type -eq 'prodotto' }
                    Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 301 -and $Mention -eq 'u-ric' -and $Text -like '[[]smistatore]*#22*' }
                    @((Get-FinalState $script:Data)['22']['doneCorrections']) | Should -Contain '56'
                }

                It 'se la Bug non si crea la card va in on-hold con il motivo e la chiave non si ricorda: si riprova quando la persona toglie il tag' {
                    Mock New-FeatureGroupCorrectionCard { throw 'ADO non risponde' }
                    $global:World.Comments['22'] = @(New-CorrectionComment 55 'tecnico')
                    & $script:CorrectionDeparture
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $AddTag -contains 'on-hold' }
                    @(@((Get-FinalState $script:Data)['22']['doneCorrections']) | Where-Object { $null -ne $_ }).Count | Should -Be 0
                }

                It 'la CI rossa con errori di codice lancia il responsabile con gli errori in allegato e ricorda la build' {
                    $global:Fx.ClosingState = (St 'readyToDevelop')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                    $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'https://ado/58'; LastCommit = 'c1' }
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
                        $Role -eq 'responsabile' -and $Attachment -like '*errori della build*' -and $Attachment -like '*https://ado/58*' -and $Message -like '*ciRossa*' }
                    (Get-FinalState $script:Data)['22']['handledCiFailure'] | Should -Be 58
                    (Get-FinalState $script:Data)['22']['consecutiveCiFailures'] | Should -Be 1
                    Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
                }

                It 'il collaudo respinto conta in acceptanceCycles anche sulla card di chiusura' {
                    $global:World.Comments['22'] = @()
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ runId = 555; runAfterRevision = 20; lastRole = 'collaudatore'
                        lastSession = @{ collaudatore = @{ id = 'c1'; role = 'collaudatore'; start = '2026-11-02T09:00:00Z'; end = '2026-11-02T10:00:00Z'; outcome = 'respinta'; text = 'il filtro non somma'; error = $false } } }) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Message -like '*collaudoRespinto*' }
                    (Get-FinalState $script:Data)['22']['acceptanceCycles'] | Should -Be 1
                }

                It 'PR in conflitto con develop: lo smistatore crea da se la Bug allinea-develop, senza responsabile, e ricorda il commit' {
                    $global:Fx.ClosingState = (St 'readyToDevelop')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                    $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'conflitti'; BuildId = 58; UrlLog = $null; LastCommit = 'c1' }
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-CardAlignDevelop -Times 1 -Exactly -ParameterFilter { $Feature.Id -eq 7 -and $Branch -eq 'feature/f7-la-funzione' }
                    @((Get-FinalState $script:Data)['22']['doneAlignments']) | Should -Contain 'c1'
                    Should -Invoke Start-RoleSession -Times 0 -Exactly
                    (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 22: .*allinea-develop.*Bug 400'
                }

                It 'la Bug allinea-develop scrive la sua marca con il commit di testa sulla card di chiusura' {
                    $global:Fx.ClosingState = (St 'readyToDevelop')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                    $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'conflitti'; BuildId = 58; UrlLog = $null; LastCommit = 'c1' }
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $Text -eq '[smistatore] Allinea-develop @c1 -> Bug 400' }
                }

                It 'la CI verde azzera i giri del responsabile per la CI rossa (consecutiveCiFailures)' {
                    $global:Fx.ClosingState = (St 'readyToDevelop')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                    $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null; LastCommit = 'c1' }
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ consecutiveCiFailures = 2 }) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    (Get-FinalState $script:Data)['22']['consecutiveCiFailures'] | Should -Be 0
                }

                It 'PR ancora in conflitto al giro dopo (stesso commit): non crea una seconda Bug' {
                    $global:Fx.ClosingState = (St 'readyToDevelop')
                    $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToDevelop')
                    $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'active'; Validation = 'conflitti'; BuildId = 58; UrlLog = $null; LastCommit = 'c1' }
                    Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState) }
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke New-CardAlignDevelop -Times 1 -Exactly
                }

                It 'dev di una card con il tag allinea-develop parte con un messaggio che lo dice; una card qualunque no' {
                    $global:WtFolder = $script:OkFolder
                    $c = New-FakeFeatureGroup 5 'readyToDevelop'; $c.Tag = @('agents', 'allinea-develop')
                    $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'
                    $global:World.Cards = @($c)
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Message -like '*allinea-develop*origin/develop*' }
                }

                It 'dev di una card senza il tag allinea-develop non riceve la riga' {
                    $global:WtFolder = $script:OkFolder
                    $global:Fx.Branch = 'feature/f7-la-funzione'; $global:Fx.Feature = 'Active'
                    $global:World.Cards = @(New-FakeFeatureGroup 5 'readyToDevelop')
                    Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                    Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Message -notlike '*allinea-develop*' }
                }
            }

            It 'Ready to release con il worktree in sola lettura: lo toglie (Remove-WorktreeCard) e tiene il ramo salvato, che serve a leggere la PR' {
                $global:Fx.Branch = $null; $global:Fx.Feature = 'Resolved'; $global:Fx.ClosingState = (St 'readyToRelease')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToRelease')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ prId = 9; featureToClose = 7; folder = 'C:/wt/Acme.AI/card-22' }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Remove-WorktreeCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 -and $Branch -eq 'feature/f7-la-funzione' -and $Folder -eq 'C:/wt/Acme.AI/card-22' }
                $st = (Get-FinalState $script:Data)['22']
                $st['folder'] | Should -BeNullOrEmpty
                $st['branch'] | Should -Be 'feature/f7-la-funzione'
            }

            It 'Ready to release con la PR completata e il ramo della funzionalita cancellato dal merge: niente worktree da togliere, niente errori, niente on-hold' {
                $global:Fx.Branch = $null; $global:Fx.Feature = 'Resolved'; $global:Fx.ClosingState = (St 'readyToRelease')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToRelease')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ prId = 9; featureToClose = 7 }) }
                $out = Invoke-Cycle $script:Data @{ Root = $script:RootF }
                Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
                Should -Invoke New-WorktreeFromRemote -Times 0 -Exactly
                Should -Invoke Set-AdoCard -Times 0 -Exactly
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                $log = Join-Path $script:Data 'log'
                $text = if (Test-Path $log) { (Get-ChildItem $log -Filter 'smistatore-*.log' | Get-Content -Raw) } else { '' }
                $text | Should -Not -Match 'ERRORE|WARN'
            }

            It 'Feature Closed: con la card di chiusura Closed (non piu fra le attive) la Feature si chiude e esce dall elenco' {
                $closed = New-FakeCard 22 'closed'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $closed } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ prId = 9; featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Get-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 }
                Should -Invoke Set-AdoFeatureState -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 7 -and $State -eq 'Closed' }
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -BeNullOrEmpty
                # il giro dopo non legge piu niente
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Get-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 22 }
            }

            It 'Feature Closed: una card di chiusura ne Closed ne attiva (Draft) lascia una riga di log, una volta sola, e il ricordo resta' {
                $draft = New-FakeCard 22 'draft'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $draft } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                $log = Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw
                ([regex]::Matches($log, 'card 22: .*Draft.*Feature 7')).Count | Should -Be 1
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
            }

            It 'Feature Closed: una Feature gia Removed non si rimette Closed, e smette di aspettare' {
                $closed = New-FakeCard 22 'closed'
                $global:Fx.Feature = 'Removed'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $closed } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -BeNullOrEmpty
            }

            It 'Feature Closed: una Feature gia Closed non si riscrive, e smette di aspettare' {
                $closed = New-FakeCard 22 'closed'
                $global:Fx.Feature = 'Closed'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $closed } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -BeNullOrEmpty
            }

            It 'Ready to release senza stato locale (presa in carico): il ramo e la PR si prendono dalla PR collegata, e il giro dopo la Feature passa Resolved e nasce featureToClose' {
                Mock Get-LinkedAdoPr { [pscustomobject]@{ Id = 9; State = 'completed'; Branch = 'feature/f7-la-funzione'; Project = 'P'; Repo = 'R'; Title = 't' } }
                $global:Fx.Branch = $null; $global:Fx.Feature = 'Active'; $global:Fx.ClosingState = (St 'readyToRelease')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToRelease')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                $st = (Get-FinalState $script:Data)['22']
                $st['branch'] | Should -Be 'feature/f7-la-funzione'
                $st['destination'] | Should -Be 'develop'
                $st['folder'] | Should -BeNullOrEmpty
                Should -Invoke New-WorktreeFromRemote -Times 0 -Exactly
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoFeatureState -Times 1 -Exactly -ParameterFilter { $FeatureId -eq 7 -and $State -eq 'Resolved' }
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
            }

            It 'Feature Closed: se la card di chiusura e ancora fra le attive (Ready to release) non si legge niente in piu e la Feature resta Resolved' {
                $global:Fx.Feature = 'Resolved'; $global:Fx.ClosingState = (St 'readyToRelease')
                $global:World.Cards = @(New-FakeFeatureGroup 22 'readyToRelease')
                $global:World.Pr['feature/f7-la-funzione'] = [pscustomobject]@{ Id = 9; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 'c1' }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ prId = 9; featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Get-AdoCard -Times 0 -Exactly
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
            }

            It 'Feature Closed: una card di chiusura Removed smette di aspettare la chiusura senza chiudere la Feature' {
                $removed = New-FakeCard 22 'removed'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $removed } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -BeNullOrEmpty
            }

            It 'Feature Closed: in -WhatIf non scrive niente' {
                $closed = New-FakeCard 22 'closed'
                $global:World.Cards = @()
                Mock Get-AdoCard { param($Id) if ($Id -eq 22) { $closed } }
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ featureToClose = 7 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF; WhatIf = $true } | Out-Null
                Should -Invoke Set-AdoFeatureState -Times 0 -Exactly
                (Get-FinalState $script:Data)['22']['featureToClose'] | Should -Be 7
            }

            It 'la card di chiusura ceduta a un altro non prova a togliere un worktree: lo stato si dimentica e basta' {
                $c = New-FakeFeatureGroup 22 'automatedTest'; $c.AssignedTo = [pscustomobject]@{ Id = 'u-altro'; Name = 'Un collega' }
                $global:World.Cards = @($c)
                Set-DepartureState $script:Data @{ '22' = (& $script:ClosingState @{ prId = 9 }) }
                Invoke-Cycle $script:Data @{ Root = $script:RootF } | Out-Null
                Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
                (Get-FinalState $script:Data).ContainsKey('22') | Should -BeFalse
            }
        }
    }
}

Describe 'Smistatore: lastComment' {
    BeforeEach {
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Data | Out-Null
        $global:World = @{ Cards = @(); Comments = @{}; History = @{}; Pr = @{}; Run = @{}; Outcomes = @{}; Task = @{} }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { @($global:World.Cards | ForEach-Object { if (-not $_.PSObject.Properties['ParentId']) { $_ | Add-Member -NotePropertyName ParentId -NotePropertyValue 1 }; $_ }) }; Mock Get-OpenAdoFeatures { @([pscustomobject]@{ Id = 1; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; Rank = $null }) }; Mock Get-AdoFeature { [pscustomobject]@{ Id = 1; Type = 'Feature'; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @() } } -ParameterFilter { $Id -eq 1 }; Mock Get-AdoFeatureChildren { @() } -ParameterFilter { @($ChildrenIds).Count -eq 0 }
        Mock Get-AdoCard { param($Id) $global:World.Cards | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
        Mock Get-AdoComments { param($Id, $DopoId = 0) @($global:World.Comments["$Id"] | Where-Object { $null -ne $_ -and $_.Id -gt $DopoId }) }
        Mock Get-AdoStateHistory { param($Id) @($global:World.History["$Id"]) }
        Mock Get-AdoTaskChildren { param($CardId) @($global:World.Task["$CardId"] | Where-Object { $null -ne $_ }) }
        Mock Get-AdoCardPredecessors { param($CardId) if ($global:World.ContainsKey('Predecessors')) { @($global:World.Predecessors["$CardId"] | Where-Object { $null -ne $_ }) } else { @() } }
        Mock Get-AdoPr { $null }
        Mock Get-AdoRun { $null }
        Mock Set-AdoCard { 55 }
        Mock Add-AdoComment { 900 }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false } }
        Mock Get-SessionOutcome { param($Id) $global:World.Outcomes[$Id] }
        Mock Stop-Session { }
        Mock New-WorktreeCard { [pscustomobject]@{ Folder = $global:WtFolder; Branch = 'feature/5-titolo-della-card' } }
        Mock Remove-WorktreeCard { [pscustomobject]@{ DeletedBranch = $true } }
        Mock Start-AdoDeployTest { 555 }
        Mock Get-AdoDeployParameters { param($Project, $PipelineId, $Branch) @($global:World.DeployParameters) }
        Mock Complete-AdoPr { }
        Mock Test-AliveSession { $true }
        Mock Send-TelegramNotice { $true }
        $global:World.Cards = @(New-FakeCard 5 'needsClarification')
        $global:World.History['5'] = New-FakeHistory 'needsClarification'
    }

    It 'avanza quando una sessione e stata lanciata sulla card' {
        $global:World.Comments['5'] = @(
            [pscustomobject]@{ Id = 11; Author = 'Mario'; Text = 'Ecco la risposta'; When = '2026-11-01T10:00:00Z' }
            [pscustomobject]@{ Id = 12; Author = 'Mario'; Text = 'e un altra cosa'; When = '2026-11-01T10:01:00Z' })
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Message -match 'Motivo: commento' }
        (Get-FinalState $script:Data)['5']['lastComment'] | Should -Be 12
    }

    It 'avanza quando i commenti nuovi sono tutti di agenti' {
        $global:World.Comments['5'] = @(
            [pscustomobject]@{ Id = 11; Author = 'Titolare'; Text = '[responsabile] Domanda aperta'; When = '2026-11-01T10:00:00Z' }
            [pscustomobject]@{ Id = 13; Author = 'Titolare'; Text = '[smistatore] Sessione avviata'; When = '2026-11-01T10:01:00Z' })
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['lastComment'] | Should -Be 13
    }

    It 'NON avanza se un limite blocca l azione: il commento di una persona resta nuovo' {
        $global:World.Comments['5'] = @([pscustomobject]@{ Id = 11; Author = 'Mario'; Text = 'Ecco la risposta'; When = '2026-11-01T10:00:00Z' })
        # un altra card ha gia la sessione attiva e il limite e 1: limite di sessioni raggiunto
        $root = New-TestRoot -Folder $TestDrive -Limits @{ activeSessions = 1 }
        Set-DepartureState $script:Data @{ '9' = @{ session = (New-SessionInProgress 'dev' 'sid-altra'); lastRole = 'dev' } }
        $global:World.Cards += New-FakeCard 9 'inDevelopment'
        $global:World.History['9'] = New-FakeHistory 'inDevelopment'
        $global:World.Outcomes['sid-altra'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-1))
        Invoke-Cycle $script:Data @{ Root = $root } | Out-Null
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        $s = Get-FinalState $script:Data
        $s['5']['lastComment'] | Should -Be 0
        # liberato il posto, al giro dopo il commento e ancora nuovo e parte la sessione
        $global:World.Outcomes['sid-altra'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data @{ Root = $root } | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Card -eq 5 }
        (Get-FinalState $script:Data)['5']['lastComment'] | Should -Be 11
    }
}

Describe 'Smistatore: avvisi' {
    BeforeEach {
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Data | Out-Null
        $global:World = @{ Cards = @(); Comments = @{}; History = @{}; Pr = @{}; Run = @{}; Outcomes = @{}; Task = @{} }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { @($global:World.Cards | ForEach-Object { if (-not $_.PSObject.Properties['ParentId']) { $_ | Add-Member -NotePropertyName ParentId -NotePropertyValue 1 }; $_ }) }; Mock Get-OpenAdoFeatures { @([pscustomobject]@{ Id = 1; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; Rank = $null }) }; Mock Get-AdoFeature { [pscustomobject]@{ Id = 1; Type = 'Feature'; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @() } } -ParameterFilter { $Id -eq 1 }; Mock Get-AdoFeatureChildren { @() } -ParameterFilter { @($ChildrenIds).Count -eq 0 }
        Mock Get-AdoCard { param($Id) $global:World.Cards | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { param($Id) @($global:World.History["$Id"]) }
        Mock Get-AdoTaskChildren { param($CardId) @($global:World.Task["$CardId"] | Where-Object { $null -ne $_ }) }
        Mock Get-AdoCardPredecessors { param($CardId) if ($global:World.ContainsKey('Predecessors')) { @($global:World.Predecessors["$CardId"] | Where-Object { $null -ne $_ }) } else { @() } }
        Mock Get-AdoPr { $null }
        Mock Get-AdoRun { param($Project, $RunId) $global:World.Run["$RunId"] }
        Mock Set-AdoCard { 55 }
        Mock Add-AdoComment { 900 }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false } }
        Mock Get-SessionOutcome { $null }
        Mock Stop-Session { }
        Mock New-WorktreeCard { [pscustomobject]@{ Folder = $global:WtFolder; Branch = 'feature/5-titolo-della-card' } }
        Mock Remove-WorktreeCard { [pscustomobject]@{ DeletedBranch = $true } }
        Mock Start-AdoDeployTest { 555 }
        Mock Get-AdoDeployParameters { param($Project, $PipelineId, $Branch) @($global:World.DeployParameters) }
        Mock Complete-AdoPr { }
        Mock Test-AliveSession { $true }
        Mock Send-TelegramNotice { $true }
        # Human test, deploy riuscito, card con prova umana: Avvisa il richiedente che puo provare
        $global:World.Cards = @(New-FakeCard 5 'humanTest' -Tag @($script:Cfg.States.tagAgents, $script:Cfg.States.tagHumanTest))
        $global:World.History['5'] = New-FakeHistory 'humanTest'
        $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; runId = 300; runAfterRevision = 20; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z'; text = 'ok' } } } }
    }

    It 'Avvisa: commento [smistatore] con menzione e avviso segnato, una volta sola, senza Telegram' {
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match '^\[smistatore\]' -and $Mention -eq 'u-rich' }
        @((Get-FinalState $script:Data)['5']['notices']) | Should -Contain 'testPronto@20'
        # al giro dopo l avviso non si ripete
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
    }

    It 'D42: la prima attesa lancia il responsabile e ricorda cosa ha evitato: nessun on-hold' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; reviewCycles = 2; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'bloccante'; end = '2026-11-01T10:00:00Z'; text = 'rilievi' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Attachment -match 'troppi giri di revisione' -and $Attachment -match 'rilievi' }
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag -contains 'on-hold' }
        $sc = (Get-FinalState $script:Data)['5']
        $sc['holdUnderConsideration']['target'] | Should -Be 'limite'
        $sc['holdUnderConsideration']['role'] | Should -Be 'reviewer'
        $sc['holdUnderConsideration']['reason'] | Should -Match 'troppi giri di revisione'
        $sc['holdUnderConsideration']['key'] | Should -Be 'troppi giri di revisione'
        @($sc['donePasses']) | Should -Be @('troppi giri di revisione')
        $sc['lastSession']['responsabile']['reason'] | Should -Be 'attesa'
    }

    It 'D42: se il responsabile della passata non parte la passata non conta: al giro dopo riparte' {
        Mock Start-RoleSession { throw 'claude non trovato' } -ParameterFilter { $Role -eq 'responsabile' }
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; reviewCycles = 2; donePasses = @('un altra attesa'); lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'bloccante'; end = '2026-11-01T10:00:00Z'; text = 'rilievi' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match 'LanciaSessione e fallita' }
        $sc = (Get-FinalState $script:Data)['5']
        $sc['holdUnderConsideration'] | Should -BeNullOrEmpty
        @($sc['donePasses']) | Should -Be @('un altra attesa')
        $sc['lastRole'] | Should -Be 'reviewer'
    }

    It 'D42: il responsabile chiude bloccato: on-hold con il motivo di prima, il ruolo di prima torna ultimo, la passata resta fatta' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; reviewCycles = 2; donePasses = @('troppi giri di revisione'); lastRole = 'responsabile'
            holdUnderConsideration = @{ reason = 'troppi giri di revisione'; target = 'limite'; role = 'reviewer'; key = 'troppi giri di revisione' }
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'bloccante'; end = '2026-11-01T10:00:00Z'; text = 'rilievi' }
                responsabile = @{ id = 'r2'; outcome = 'bloccato'; end = '2026-11-01T11:00:00Z'; reason = 'attesa' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match 'troppi giri di revisione \(il responsabile ha guardato' -and $Mention -eq 'u-ric' }
        Should -Invoke Start-RoleSession -Times 0 -Exactly
        $sc = (Get-FinalState $script:Data)['5']
        $sc['onHoldFor'] | Should -Be 'limite'
        $sc['lastRole'] | Should -Be 'reviewer'
        $sc['holdUnderConsideration'] | Should -BeNullOrEmpty
        # l'on-hold non svuota l'elenco: lo svuota la persona quando toglie il tag
        @($sc['donePasses']) | Should -Be @('troppi giri di revisione')
    }

    It 'D42: la passata chiusa senza un ruolo di prima lascia la card senza ultimo ruolo' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; donePasses = @('x'); lastRole = 'responsabile'
            holdUnderConsideration = @{ reason = 'x'; target = 'limite'; role = $null; key = 'x' }
            lastSession = @{ responsabile = @{ id = 'r2'; outcome = 'bloccato'; end = '2026-11-01T11:00:00Z'; reason = 'attesa' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        (Get-FinalState $script:Data)['5']['lastRole'] | Should -BeNullOrEmpty
    }

    It 'D42: la passata finita senza ESITO va in on-hold ma resta aperta: la ripresa la chiude' {
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; reviewCycles = 2; donePasses = @('troppi giri di revisione'); lastRole = 'responsabile'
            holdUnderConsideration = @{ reason = 'troppi giri di revisione'; target = 'limite'; role = 'reviewer'; key = 'troppi giri di revisione' }
            lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'bloccante'; end = '2026-11-01T10:00:00Z'; text = 'rilievi' }
                responsabile = @{ id = 'r2'; outcome = $null; end = '2026-11-01T11:00:00Z'; reason = 'attesa' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        $sc = (Get-FinalState $script:Data)['5']
        $sc['onHoldFor'] | Should -Be 'sessione'
        $sc['holdUnderConsideration']['reason'] | Should -Be 'troppi giri di revisione'
        # tolto il tag riparte il responsabile, con il motivo della passata
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'responsabile' -and $Resume -eq 'r2' }
        $sc = (Get-FinalState $script:Data)['5']
        $sc['session']['reason'] | Should -Be 'attesa'
        $sc['holdUnderConsideration']['reason'] | Should -Be 'troppi giri di revisione'
        @($sc['donePasses']).Count | Should -Be 0
    }

    It 'D42: una persona toglie l on-hold: l elenco delle passate si svuota' {
        $wt = New-Item -ItemType Directory (Join-Path $TestDrive 'wt-d42') -Force
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ onHoldFor = 'sessione'; donePasses = @('senzaEsito', 'troppi giri di revisione'); branch = 'feature/5-x'; folder = $wt.FullName
            lastRole = 'dev'; lastSession = @{ dev = @{ id = 'd1'; outcome = 'bloccato'; end = '2026-11-01T10:00:00Z' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and $Resume -eq 'd1' -and $Message -match "ha tolto l'on-hold" }
        @((Get-FinalState $script:Data)['5']['donePasses']).Count | Should -Be 0
    }

    It 'D42: la ripresa dopo il fatto del responsabile dice che il responsabile ha esaminato l attesa, non che una persona ha tolto l on-hold' {
        $wt = New-Item -ItemType Directory (Join-Path $TestDrive 'wt-d42') -Force
        Mock Get-WorktreeFingerprint { @{ branch = 'feature/5-x'; head = 'aaa1111aaa'; state = ''; diff = '' } }
        $global:World.Cards = @(New-FakeCard 5 'automatedTest')
        $global:World.History['5'] = New-FakeHistory 'automatedTest'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; donePasses = @('il collaudatore non riesce a provare: il suo resoconto e nel commento sulla card'); lastRole = 'responsabile'
            branch = 'feature/5-x'; folder = $wt.FullName
            holdUnderConsideration = @{ reason = 'il collaudatore non riesce a provare: il suo resoconto e nel commento sulla card'; target = 'sessione'; role = 'collaudatore'; key = 'il collaudatore non riesce a provare: il suo resoconto e nel commento sulla card' }
            lastSession = @{ collaudatore = @{ id = 'c1'; outcome = 'bloccato'; start = '2026-11-01T09:30:00Z'; end = '2026-11-01T10:00:00Z'; reason = 'collaudo' }
                responsabile = @{ id = 'r2'; outcome = 'fatto'; end = '2026-11-01T11:00:00Z'; reason = 'attesa' } } } }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter {
            $Role -eq 'collaudatore' -and $Resume -eq 'c1' -and $Message -match 'responsabile ha esaminato' -and $Message -match 'commento' -and $Message -notmatch "ha tolto l'on-hold"
        }
        $sc = (Get-FinalState $script:Data)['5']
        $sc['holdUnderConsideration'] | Should -BeNullOrEmpty
        $sc['lastRole'] | Should -Be 'collaudatore'
    }

    It 'MettiInAttesa non manda Telegram: restano il commento con la menzione e la riga di log' {
        # reviewer bloccante con giriRevisione al limite
        $global:World.Cards = @(New-FakeCard 5 'inReview')
        $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ prId = 9; reviewCycles = 2; donePasses = @('troppi giri di revisione'); lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'bloccante'; end = '2026-11-01T10:00:00Z'; text = 'rilievi' } } } }   # passata del responsabile gia fatta
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match '^\[smistatore\]' -and $Text -match 'revisione' -and $Mention -eq 'u-ric' }
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'card 5: on-hold: .*revisione.*\(per limite\)'
        (Get-FinalState $script:Data)['5']['onHoldFor'] | Should -Be 'limite'
    }
}

Describe 'Smistatore: sessioni morte, orfane e comportamenti di contorno' {
    BeforeEach {
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Data | Out-Null
        $global:World = @{ Cards = @(); Comments = @{}; History = @{}; Pr = @{}; Run = @{}; Outcomes = @{}; Active = $null; Task = @{} }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { if ($null -ne $global:World.Active) { @($global:World.Active | ForEach-Object { if (-not $_.PSObject.Properties['ParentId']) { $_ | Add-Member -NotePropertyName ParentId -NotePropertyValue 1 }; $_ }) } else { @($global:World.Cards | ForEach-Object { if (-not $_.PSObject.Properties['ParentId']) { $_ | Add-Member -NotePropertyName ParentId -NotePropertyValue 1 }; $_ }) } }; Mock Get-OpenAdoFeatures { @([pscustomobject]@{ Id = 1; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; Rank = $null }) }; Mock Get-AdoFeature { [pscustomobject]@{ Id = 1; Type = 'Feature'; Title = 'Raggruppa'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @() } } -ParameterFilter { $Id -eq 1 }; Mock Get-AdoFeatureChildren { @() } -ParameterFilter { @($ChildrenIds).Count -eq 0 }
        Mock Get-AdoCard { param($Id) $global:World.Cards | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
        Mock Get-AdoComments { param($Id, $DopoId = 0) @($global:World.Comments["$Id"] | Where-Object { $null -ne $_ -and $_.Id -gt $DopoId }) }
        Mock Get-AdoStateHistory { param($Id) @($global:World.History["$Id"]) }
        Mock Get-AdoTaskChildren { param($CardId) @($global:World.Task["$CardId"] | Where-Object { $null -ne $_ }) }
        Mock Get-AdoCardPredecessors { param($CardId) if ($global:World.ContainsKey('Predecessors')) { @($global:World.Predecessors["$CardId"] | Where-Object { $null -ne $_ }) } else { @() } }
        Mock Get-AdoPr { $null }
        Mock Get-AdoRun { param($Project, $RunId) $global:World.Run["$RunId"] }
        Mock Set-AdoCard { 55 }
        Mock Add-AdoComment { 900 }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = [bool]$Resume } }
        Mock Get-SessionOutcome { param($Id) $global:World.Outcomes[$Id] }
        Mock Get-SessionErrors { 'ultima riga dal file degli errori' }
        Mock Stop-Session { }
        Mock New-WorktreeCard { [pscustomobject]@{ Folder = $global:WtFolder; Branch = 'feature/5-titolo-della-card' } }
        Mock Remove-WorktreeCard { [pscustomobject]@{ DeletedBranch = $true } }
        Mock Start-AdoDeployTest { 555 }
        Mock Get-AdoDeployParameters { param($Project, $PipelineId, $Branch) @($global:World.DeployParameters) }
        Mock Complete-AdoPr { }
        Mock Test-AliveSession { $true }
        Mock Send-TelegramNotice { $true }
    }

    # I2: un claude che muore senza result
    It 'un processo morto senza result chiude subito la sessione come errore, senza aspettare il silenzio' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        # secondo fermo (ripreseAutomatiche 1): la prima volta non c'e on-hold, la sessione si riprende da sola (D51)
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive; automaticResumes = 1 } }
        Mock Test-AliveSession { $false }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-1))   # scritto un minuto fa: non e silenzio
        $out = Invoke-Cycle $script:Data
        Should -Invoke Test-AliveSession -ParameterFilter { $ProcessId -eq 4242 -and (ConvertTo-DataUtc $Startup) -eq (ConvertTo-DataUtc '2026-11-16T08:00:00.0000000Z') }
        Should -Invoke Stop-Session -Times 0 -Exactly   # non c'e piu niente da uccidere
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Text -match '^\[smistatore\]' -and $Text -match 'dev' -and $Text -notmatch 'file degli errori' }
        # le righe degli errori vanno nel log, non nel commento
        Should -Invoke Send-TelegramNotice -Times 0 -Exactly
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'ultima riga dal file degli errori'
        $r = (Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json)
        $r.outcome | Should -Be 'errore'
        $s = (Get-FinalState $script:Data)['5']
        $s['session'] | Should -BeNullOrEmpty
        $s['onHoldFor'] | Should -Be 'sessione'
        $s['lastSession']['dev']['error'] | Should -BeTrue
        $s['lastSession']['dev']['id'] | Should -Be 'sid-d'   # ha scritto eventi: la sessione esiste e si puo riprendere
    }

    It 'se la sessione non ha scritto nessun evento non esiste: togliendo il tag ne parte una nuova, non un --resume' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        # secondo fermo: la prima volta non c'e on-hold (D51)
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive; automaticResumes = 1 } }
        Mock Test-AliveSession { $false }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false $null 'x' 0
        Invoke-Cycle $script:Data | Out-Null
        $s = (Get-FinalState $script:Data)['5']
        $s['session'] | Should -BeNullOrEmpty
        $s['lastSession']['dev']['id'] | Should -BeNullOrEmpty
        # Titolare toglie il tag di attesa (la card ora non lo ha): riparte dev, nuova
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Role -eq 'dev' -and -not $Resume }
    }

    It 'un processo vivo senza result e senza silenzio non si tocca' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress 'dev' 'sid-d'); lastRole = 'dev'; folder = $TestDrive } }
        $global:World.Outcomes['sid-d'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-1))
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-d'
    }

    # M7: il ripiego sull'inizio quando non c'e il file di uscita
    It 'senza file di uscita il silenzio si conta dall inizio della sessione' {
        $global:World.Cards = @(New-FakeCard 5 'inDevelopment'; New-FakeCard 6 'inDevelopment')
        $global:World.History['5'] = New-FakeHistory 'inDevelopment'; $global:World.History['6'] = New-FakeHistory 'inDevelopment'
        $old = New-SessionInProgress 'dev' 'sid-v'; $old['start'] = (Get-Date).ToUniversalTime().AddMinutes(-60).ToString('o')
        $recent = New-SessionInProgress 'dev' 'sid-n'; $recent['start'] = (Get-Date).ToUniversalTime().AddMinutes(-2).ToString('o')
        Set-DepartureState $script:Data @{ '5' = @{ session = $old; lastRole = 'dev' }; '6' = @{ session = $recent; lastRole = 'dev' } }
        $global:World.Outcomes['sid-v'] = $null; $global:World.Outcomes['sid-n'] = $null
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 1 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $AddTag -contains 'on-hold' }
        $s = Get-FinalState $script:Data
        $s['5']['session'] | Should -BeNullOrEmpty
        $s['6']['session']['id'] | Should -Be 'sid-n'
    }

    # I5: sessioni orfane
    It 'una sessione finita su una card la cui area e uscita dalla mappa si chiude lo stesso: registro con repo nullo e nessuna scrittura sulla card' {
        $global:World.Cards = @(New-FakeCard 8 'inDevelopment' -Area $script:UnknownArea)
        $global:World.History['8'] = New-FakeHistory 'inDevelopment'
        Set-DepartureState $script:Data @{ '8' = @{ session = (New-SessionInProgress 'dev' 'sid-o'); lastRole = 'dev' } }
        $global:World.Outcomes['sid-o'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        $r = (Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json)
        $r.card | Should -Be 8
        $r.repo | Should -BeNullOrEmpty
        $r.outcome | Should -Be 'fatto'
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        (Get-FinalState $script:Data)['8']['session'] | Should -BeNullOrEmpty
    }

    It 'una sessione finita su una card cancellata (404) si chiude lo stesso e libera il posto per le altre' {
        Mock Get-AdoCard { throw 'Chiamata ad Azure DevOps fallita (Get .../workitems/9): 404 Not Found' }
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        Set-DepartureState $script:Data @{ '9' = @{ session = (New-SessionInProgress 'dev' 'sid-x'); lastRole = 'dev' } }
        $global:World.Outcomes['sid-x'] = New-FakeOutcome $true 'fatto'
        Invoke-Cycle $script:Data | Out-Null
        $r = (Get-Content (Join-Path $script:Data 'registro-sessioni.jsonl') | ConvertFrom-Json)
        $r.card | Should -Be 9
        $r.repo | Should -BeNullOrEmpty
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $Id -eq 9 }
        $s = Get-FinalState $script:Data
        $s['9']['session'] | Should -BeNullOrEmpty
        # con il limite di una sola sessione attiva, la card 5 ora parte
        Should -Invoke Start-RoleSession -Times 1 -Exactly -ParameterFilter { $Card -eq 5 }
    }

    It 'una sessione silenziosa su una card cancellata si chiude: log e stato, niente scritture sulla card' {
        Mock Get-AdoCard { throw '404' }
        $global:World.Cards = @()
        Set-DepartureState $script:Data @{ '9' = @{ session = (New-SessionInProgress 'dev' 'sid-x'); lastRole = 'dev' } }
        $global:World.Outcomes['sid-x'] = New-FakeOutcome $false $null $false ((Get-Date).ToUniversalTime().AddMinutes(-60))
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Stop-Session -Times 1 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly
        Should -Invoke Add-AdoComment -Times 0 -Exactly
        (Get-FinalState $script:Data)['9']['session'] | Should -BeNullOrEmpty
    }

    # M7: la chiusura di una sessione su una card che non e tra le attive
    It 'una sessione finita su una card fuori dalle attive (letta a parte) si chiude e somma i consumi' {
        $global:World.Cards = @(New-FakeCard 5 'needsClarification' -Tokens 100 -Minutes 5)
        $global:World.Active = @()
        $global:World.History['5'] = New-FakeHistory 'needsClarification'
        Set-DepartureState $script:Data @{ '5' = @{ session = (New-SessionInProgress); lastRole = 'responsabile' } }
        $global:World.Outcomes['sid-1'] = New-FakeOutcome $true 'domande'
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Get-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 }
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Fields['Custom.TotalTokens'] -eq 3710 }
        (Get-FinalState $script:Data)['5']['session'] | Should -BeNullOrEmpty
    }

    # M1: il commento "Sessione avviata" che fallisce non mette in on-hold una sessione che lavora
    It 'se il commento Sessione avviata fallisce, la sessione resta in corso e la card non va in on-hold' {
        Mock Add-AdoComment { throw 'ADO non risponde' } -ParameterFilter { $Text -match 'Sessione sid-nuova' }
        $global:World.Cards = @(New-FakeCard 5 'new')
        $global:World.History['5'] = New-FakeHistory 'new'
        $out = Invoke-Cycle $script:Data
        Should -Invoke Start-RoleSession -Times 1 -Exactly
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        (Get-FinalState $script:Data)['5']['session']['id'] | Should -Be 'sid-nuova'
        (Get-ChildItem (Join-Path $script:Data 'log') -Filter 'smistatore-*.log' | Get-Content -Raw) | Should -Match 'ADO non risponde'
    }

    # M7: Avvisa richiedente
    It 'Avvisa richiedente menziona chi ha creato la card; senza creatore, Titolare' {
        $global:World.Cards = @(New-FakeCard 5 'humanTest' -Tag @($script:Cfg.States.tagAgents, $script:Cfg.States.tagHumanTest))
        $global:World.History['5'] = New-FakeHistory 'humanTest'
        $global:World.Run['300'] = [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded' }
        $state = @{ prId = 9; lastRole = 'reviewer'; runId = 300; runAfterRevision = 20; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } }
        Set-DepartureState $script:Data @{ '5' = $state }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'deploy in Test e riuscito' -and $Mention -eq 'u-rich' }
        @((Get-FinalState $script:Data)['5']['notices']) | Should -Contain 'testPronto@20'
        # senza creatore
        $c = New-FakeCard 6 'humanTest' -Tag @($script:Cfg.States.tagAgents, $script:Cfg.States.tagHumanTest); $c.CreatedBy = $null
        $global:World.Cards = @($c)
        $global:World.History['6'] = New-FakeHistory 'humanTest'
        Set-DepartureState $script:Data @{ '6' = $state }
        Invoke-Cycle $script:Data | Out-Null
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 6 -and $Mention -eq 'u-ric' }
    }
}

Describe 'Smistatore: gli ambienti di collaudo Docker (D59)' {
    BeforeAll {
        # una radice di prova in cui il componente stime ha la voce collaudo
        function New-AcceptanceRoot {
            $r = New-TestRoot -Folder $TestDrive -Limits @{ activeFeatureGroups = $true }
            $f = Join-Path $r 'config/mappa.json'
            $m = Get-Content $f -Raw | ConvertFrom-Json
            $m.areas[0] | Add-Member -NotePropertyName acceptance -NotePropertyValue ([pscustomobject]@{ compose = 'collaudo/stime/compose.yaml'; ports = @('WEB', 'API'); url = [pscustomobject]@{ WebApp = 'WEB'; Api = 'API' } })
            $m | ConvertTo-Json -Depth 8 | Set-Content $f
            $r
        }
        function Get-CycleLog($Data) { (Get-ChildItem (Join-Path $Data 'log') -Filter 'smistatore-*.log' -ErrorAction SilentlyContinue | Get-Content -Raw) }
    }
    BeforeEach {
        $script:Data = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:Data | Out-Null
        $script:OkFolder = Join-Path $TestDrive 'wt-coll'
        New-Item -ItemType Directory $script:OkFolder -Force | Out-Null
        $script:RootC = New-AcceptanceRoot
        $global:World = @{ Cards = @(); Comments = @{}; History = @{}; Pr = @{}; Run = @{}; Outcomes = @{}; Task = @{}; DeployParameters = @() }
        Mock Get-AdoCurrentUser { [pscustomobject]@{ Id = 'u-ric'; Name = 'Titolare' } }
        Mock Get-ActiveAdoCards { @($global:World.Cards) }
        Mock Get-AdoCard { param($Id) $global:World.Cards | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
        Mock Get-AdoComments { param($Id, $DopoId = 0) @($global:World.Comments["$Id"] | Where-Object { $null -ne $_ -and $_.Id -gt $DopoId }) }
        Mock Get-AdoStateHistory { param($Id) @($global:World.History["$Id"]) }
        Mock Get-AdoTaskChildren { @() }
        Mock Get-AdoCardPredecessors { @() }
        # le funzionalita' aperte: la radice di prova ha activeFeatureGroups, senza questo mock il giro le chiede ad Azure DevOps con il PAT
        # della macchina che lo lancia (sull'agente della pipeline non c'e' e il giro si ferma prima del collaudo)
        Mock Get-OpenAdoFeatures { @() }
        Mock Get-AdoPr { param($Project, $Repo, $Branch, [switch]$AlsoCompleted) $global:World.Pr[$Branch] }
        Mock Get-AdoRun { throw 'un componente con collaudo non ha run di deploy' }
        Mock Set-AdoCard { 55 }
        Mock Add-AdoComment { 900 }
        Mock Start-RoleSession { [pscustomobject]@{ Id = 'sid-nuova'; Pid = 5151; Startup = '2026-11-16T09:00:00.0000000Z'; IsResumed = $false } }
        Mock Get-SessionOutcome { $null }
        Mock Stop-Session { }
        Mock Start-AdoDeployTest { throw 'non si accoda nessun deploy' }
        Mock Test-AliveSession { $true }
        Mock Send-TelegramNotice { $true }
        Mock Get-WorktreeFingerprint { @{ branch = 'x'; head = 'a'; state = ''; diff = '' } }
        # docker non si lancia mai: i punti che lo toccano sono sostituiti
        Mock Start-AcceptanceEnvironment { [pscustomobject]@{ Project = "card-$($Request.Card)"; Pid = 999; Startup = '2026-11-26T10:00:00.0000000Z'; Log = 'C:\dati\collaudo\log.log'
                Url = [ordered]@{ WebApp = 'http://localhost:21100'; Api = 'http://localhost:21101' } } }
        Mock Remove-AcceptanceEnvironment { $true }
        Mock Get-AcceptanceProjects { @() }
        Mock Get-AcceptanceEnvironmentOutcome { [pscustomobject]@{ State = 'inProgress'; Outcome = $null; Log = 'C:\dati\collaudo\card-5.log'; Url = $null } }
        $script:InTestC = @{ branch = 'feature/5-x'; folder = $script:OkFolder; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } }
    }

    It 'Deploying to test: crea l ambiente dal worktree della card nello slot 1, salva lo stato e commenta senza accodare nessun deploy' {
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        Set-DepartureState $script:Data @{ '5' = $script:InTestC }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Start-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter {
            $Request.Card -eq 5 -and $Request.Slot -eq 1 -and $Request.Folder -eq $script:OkFolder -and $Request.Compose -eq 'collaudo/stime/compose.yaml' -and $Request.CredentialsFile -like '*collaudo*Acme.AI.json' }
        Should -Invoke Start-AdoDeployTest -Times 0 -Exactly
        $s = (Get-FinalState $script:Data)['5']
        $s['acceptanceSlot'] | Should -Be 1
        $s['acceptanceProject'] | Should -Be 'card-5'
        $s['acceptancePid'] | Should -Be 999
        $s['acceptanceStartup'] | Should -Not -BeNullOrEmpty
        $s['runAfterRevision'] | Should -Be 20
        $s['acceptanceUrl']['WebApp'] | Should -Be 'http://localhost:21100'
        Should -Invoke Add-AdoComment -Times 1 -Exactly -ParameterFilter { $Id -eq 5 -and $Text -match 'Ambiente di collaudo in creazione' }
    }

    It 'lo slot e il piu piccolo non usato dalle altre card nello stato' {
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        Set-DepartureState $script:Data @{ '5' = $script:InTestC; '6' = @{ acceptanceSlot = 1; acceptanceProject = 'card-6' }; '7' = @{ acceptanceSlot = 3; acceptanceProject = 'card-7' } }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Start-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Request.Slot -eq 2 }
        (Get-FinalState $script:Data)['5']['acceptanceSlot'] | Should -Be 2
    }

    It 'una card che ha gia uno slot lo tiene quando l ambiente si ricrea' {
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        $st = [hashtable]::new($script:InTestC); $st['acceptanceSlot'] = 3; $st['acceptanceProject'] = 'card-5'; $st['runAfterRevision'] = 12
        Set-DepartureState $script:Data @{ '5' = $st }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Start-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Request.Slot -eq 3 }
    }

    It 'senza worktree utilizzabile la creazione fallisce e la card va in on-hold (nessun processo avviato)' {
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        $st = [hashtable]::new($script:InTestC); $st['folder'] = Join-Path $TestDrive 'non-esiste'
        Set-DepartureState $script:Data @{ '5' = $st }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Start-AcceptanceEnvironment -Times 0 -Exactly
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $AddTag }
    }

    It 'ambiente pronto: la card passa in Automated test e il commento ha gli URL e i nomi (mai i valori) delle COLLAUDO_*' {
        Mock Get-AcceptanceEnvironmentOutcome { [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded'; Log = 'C:\dati\collaudo\card-5.log'; Url = $null } }
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        $st = [hashtable]::new($script:InTestC); $st['acceptanceSlot'] = 1; $st['acceptanceProject'] = 'card-5'; $st['runAfterRevision'] = 20; $st['acceptancePid'] = 999; $st['acceptanceStartup'] = '2026-11-26T10:00:00Z'
        $st['acceptanceUrl'] = @{ WebApp = 'http://localhost:21100' }
        Set-DepartureState $script:Data @{ '5' = $st }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $State -eq (St 'automatedTest') }
        Should -Invoke Add-AdoComment -Times 1 -ParameterFilter { $Id -eq 5 -and $Text -match 'WebApp: http://localhost:21100' -and $Text -match 'COLLAUDO_' -and $Text -match 'Acme\.AI\.json' }
        Should -Invoke Start-AcceptanceEnvironment -Times 0 -Exactly
    }

    It 'ambiente non creato: on-hold con il log nel commento' {
        Mock Get-AcceptanceEnvironmentOutcome { [pscustomobject]@{ State = 'completed'; Outcome = 'failed'; Log = 'C:\dati\collaudo\card-5.log'; Url = $null } }
        $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
        $st = [hashtable]::new($script:InTestC); $st['acceptanceSlot'] = 1; $st['acceptanceProject'] = 'card-5'; $st['runAfterRevision'] = 20; $st['acceptancePid'] = 999; $st['acceptanceStartup'] = '2026-11-26T10:00:00Z'
        $st['donePasses'] = @('deployFallito')
        Set-DepartureState $script:Data @{ '5' = $st }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $AddTag }
        Should -Invoke Add-AdoComment -Times 1 -ParameterFilter { $Text -match 'ambiente di collaudo non creato, log: C:\\dati\\collaudo\\card-5\.log' }
    }

    It 'la card che esce dal Test butta l ambiente, azzera i campi e commenta' {
        $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; acceptanceSlot = 2; acceptanceProject = 'card-5'; acceptancePid = 1; runAfterRevision = 20; acceptanceUrl = @{ WebApp = 'x' } } }
        Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
        Should -Invoke Remove-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Project -eq 'card-5' }
        $s = (Get-FinalState $script:Data)['5']
        $s['acceptanceSlot'] | Should -BeNullOrEmpty; $s['acceptanceProject'] | Should -BeNullOrEmpty; $s['acceptanceUrl'] | Should -BeNullOrEmpty; $s['runAfterRevision'] | Should -BeNullOrEmpty
        Should -Invoke Add-AdoComment -Times 1 -ParameterFilter { $Id -eq 5 -and $Text -match 'Ambiente di collaudo buttato' }
    }

    It 'se docker non riesce a buttare l ambiente i campi restano (si riprova al giro dopo) e il giro non va in on-hold' {
        Mock Remove-AcceptanceEnvironment { $false }
        $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
        Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; acceptanceSlot = 2; acceptanceProject = 'card-5' } }
        $out = Invoke-Cycle $script:Data @{ Root = $script:RootC }
        (Get-FinalState $script:Data)['5']['acceptanceProject'] | Should -Be 'card-5'
        Should -Invoke Set-AdoCard -Times 0 -Exactly -ParameterFilter { $AddTag }
        $out | Should -Match 'WARN card 5: .*ambiente di collaudo'
    }

    Context 'correzioni: stato senza contenitori, processo di creazione, card ceduta' {
        It 'una card chiusa con un ambiente nello stato ma senza contenitori in docker: lo slot si libera' {
            $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '40' = @{ acceptanceSlot = 2; acceptanceProject = 'card-40'; acceptancePid = 321; acceptanceStartup = '2026-11-26T10:00:00Z'; runAfterRevision = 4; branch = 'x' } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Remove-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Project -eq 'card-40' -and $ProcessId -eq 321 -and (ConvertTo-DataUtc $Startup).Hour -eq 10 }
            $s = (Get-FinalState $script:Data)['40']
            $s['acceptanceSlot'] | Should -BeNullOrEmpty; $s['acceptanceProject'] | Should -BeNullOrEmpty
        }
        It 'una card in Test con l ambiente nello stato non e un orfano' {
            $global:World.Cards = @(New-FakeCard 5 'automatedTest'); $global:World.History['5'] = New-FakeHistory 'automatedTest'
            Set-DepartureState $script:Data @{ '5' = @{ acceptanceSlot = 1; acceptanceProject = 'card-5'; branch = 'x'; folder = $script:OkFolder; runAfterRevision = 20; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Remove-AcceptanceEnvironment -Times 0 -Exactly
        }
        It 'se docker non butta l ambiente dello stato i campi restano e il giro non fallisce' {
            Mock Remove-AcceptanceEnvironment { $false }
            $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '40' = @{ acceptanceSlot = 2; acceptanceProject = 'card-40' } }
            $out = Invoke-Cycle $script:Data @{ Root = $script:RootC }
            (Get-FinalState $script:Data)['40']['acceptanceSlot'] | Should -Be 2
            $out | Should -Match 'WARN .*card-40 non buttato'
        }
        It 'la card che esce dal Test ferma il processo di creazione prima del down (pid e avvio dello stato)' {
            $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = $script:OkFolder; acceptanceSlot = 2; acceptanceProject = 'card-5'; acceptancePid = 777; acceptanceStartup = '2026-11-26T10:00:00Z' } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Remove-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Project -eq 'card-5' -and $ProcessId -eq 777 -and (ConvertTo-DataUtc $Startup).Hour -eq 10 }
        }
        It 'una card ceduta a un collega: l ambiente si butta prima di togliere il worktree' {
            $global:OrderS = [System.Collections.Generic.List[string]]::new()
            Mock Remove-AcceptanceEnvironment { $global:OrderS.Add("ambiente $Project"); $true }
            Mock Remove-WorktreeCard { $global:OrderS.Add('worktree'); [pscustomobject]@{ DeletedBranch = $true } }
            $global:World.Cards = @(New-FakeCard 5 'automatedTest' -Assigned 'u-collega'); $global:World.History['5'] = New-FakeHistory 'automatedTest'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; acceptanceSlot = 1; acceptanceProject = 'card-5' } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            @($global:OrderS)[0..1] | Should -Be @('ambiente card-5', 'worktree')
            (Get-FinalState $script:Data).Contains('5') | Should -BeFalse
            Remove-Variable OrderS -Scope Global
        }
        It 'una card ceduta il cui ambiente non si butta resta segnata come ceduta, con lo slot ancora suo e il worktree al suo posto' {
            Mock Remove-AcceptanceEnvironment { $false }
            Mock Remove-WorktreeCard { throw 'non doveva toccarlo' }
            $global:World.Cards = @(New-FakeCard 5 'automatedTest' -Assigned 'u-collega'); $global:World.History['5'] = New-FakeHistory 'automatedTest'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; folder = 'C:/wt/card-5'; acceptanceSlot = 1; acceptanceProject = 'card-5' } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Remove-WorktreeCard -Times 0 -Exactly
            $s = (Get-FinalState $script:Data)['5']
            $s['handedOver'] | Should -BeTrue; $s['acceptanceSlot'] | Should -Be 1
        }
    }

    Context 'orfani' {
        It 'butta i progetti di card che non sono in uno stato di Test (o non esistono piu) e lascia quelli in Test' {
            Mock Get-AcceptanceProjects { @('card-5', 'card-9', 'card-11') }
            $global:World.Cards = @((New-FakeCard 5 'automatedTest'), (New-FakeCard 9 'inReview'))
            $global:World.History['5'] = New-FakeHistory 'automatedTest'; $global:World.History['9'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ acceptanceSlot = 1; acceptanceProject = 'card-5'; branch = 'x'; folder = $script:OkFolder; runAfterRevision = 20; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } }
                '9' = @{ branch = 'y'; folder = $script:OkFolder } }
            $out = Invoke-Cycle $script:Data @{ Root = $script:RootC }
            Should -Invoke Remove-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Project -eq 'card-9' }
            Should -Invoke Remove-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Project -eq 'card-11' }
            Should -Invoke Remove-AcceptanceEnvironment -Times 0 -Exactly -ParameterFilter { $Project -eq 'card-5' }
            (Get-CycleLog $script:Data) | Should -Match 'ambiente di collaudo orfano card-9'
        }
        It 'docker che non risponde non ferma il giro: un avviso nel log e le card avanzano' {
            Mock Get-AcceptanceProjects { throw 'docker non risponde' }
            $global:World.Cards = @(New-FakeCard 5 'deployingToTest'); $global:World.History['5'] = New-FakeHistory 'deployingToTest'
            Set-DepartureState $script:Data @{ '5' = $script:InTestC }
            $out = Invoke-Cycle $script:Data @{ Root = $script:RootC }
            $out | Should -Match 'WARN .*orfani.*docker non risponde'
            Should -Invoke Start-AcceptanceEnvironment -Times 1 -Exactly
            Should -Invoke Remove-AcceptanceEnvironment -Times 0 -Exactly
        }
        It 'senza nessuna voce collaudo nella mappa non chiede niente a docker' {
            $global:World.Cards = @(New-FakeCard 5 'inReview'); $global:World.History['5'] = New-FakeHistory 'inReview'
            Invoke-Cycle $script:Data @{ Root = (New-TestRoot -Folder $TestDrive) } | Out-Null
            Should -Invoke Get-AcceptanceProjects -Times 0 -Exactly
        }
    }

    Context 'la card di chiusura di una funzionalita (D52)' {
        BeforeEach {
            $global:FxC = @{ InFeature = (St 'inFeatureBranch'); DeployingToTest = (St 'deployingToTest'); TagClosing = $script:Cfg.States.tagClosing }
            Mock Get-AdoFeature { [pscustomobject]@{ Id = 7; Type = 'Feature'; Title = 'La funzione'; State = 'Active'; Tag = @(); Area = 'x'; ChildrenIds = @(5, 22) } }
            Mock Get-AdoFeatureChildren { @(
                    [pscustomobject]@{ Id = 5; State = $global:FxC.InFeature; Tag = @(); Type = 'User Story' }
                    [pscustomobject]@{ Id = 22; State = $global:FxC.DeployingToTest; Tag = @($global:FxC.TagClosing); Type = 'User Story' }) }
            Mock Get-AdoCardBranch { 'feature/f7-la-funzione' }
            $global:ClosingFolder = Join-Path $TestDrive 'wt-chiusura'
            New-Item -ItemType Directory $global:ClosingFolder -Force | Out-Null
            Mock Update-ClosingWorktree { [pscustomobject]@{ Folder = $global:ClosingFolder; Branch = $null } }
        }
        It 'l ambiente si crea dal worktree della chiusura aggiornato al ramo della funzionalita' {
            $c = New-FakeCard 22 'deployingToTest'; $c | Add-Member -NotePropertyName ParentId -NotePropertyValue 7
            $global:World.Cards = @($c); $global:World.History['22'] = New-FakeHistory 'deployingToTest'
            Set-DepartureState $script:Data @{ '22' = @{ branch = 'feature/f7-la-funzione'; destination = 'develop'; folder = $null } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Update-ClosingWorktree -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/f7-la-funzione' -and $Card.Id -eq 22 }
            Should -Invoke Start-AcceptanceEnvironment -Times 1 -Exactly -ParameterFilter { $Request.Card -eq 22 -and $Request.Folder -eq $global:ClosingFolder }
        }
        It 'una card figlia della funzionalita con la voce collaudo non crea nessun ambiente: va in Ready to merge come prima' {
            $c = New-FakeCard 5 'inReview'; $c | Add-Member -NotePropertyName ParentId -NotePropertyValue 7
            $global:World.Cards = @($c); $global:World.History['5'] = New-FakeHistory 'inReview'
            Set-DepartureState $script:Data @{ '5' = @{ branch = 'feature/5-x'; destination = 'feature/f7-la-funzione'; folder = $script:OkFolder; lastRole = 'reviewer'; lastSession = @{ reviewer = @{ id = 'r1'; outcome = 'superata'; end = '2026-11-01T10:00:00Z' } } } }
            Invoke-Cycle $script:Data @{ Root = $script:RootC } | Out-Null
            Should -Invoke Start-AcceptanceEnvironment -Times 0 -Exactly
            Should -Invoke Set-AdoCard -Times 1 -Exactly -ParameterFilter { $State -eq (St 'readyToMerge') }
        }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
