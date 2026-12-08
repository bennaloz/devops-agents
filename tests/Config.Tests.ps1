BeforeAll {
    # D53: Get-Config e Get-ConfigSupervisore leggono impostazioni.json dalla cartella dati: i test non devono vedere quella vera di chi li lancia.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Config.psm1') -Force
    $script:Repo = Split-Path -Parent $PSScriptRoot

    # Copia dei file di config in una radice temporanea, con brief fittizi.
    function New-TestRoot {
        $r = Join-Path ([IO.Path]::GetTempPath()) ("cfg-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path "$r/config", "$r/ruoli" | Out-Null
        Copy-Item "$script:Repo/config/*.json" "$r/config"
        foreach ($n in 'responsabile', 'dev', 'reviewer', 'collaudatore', 'mentore', 'supervisore') { Set-Content "$r/ruoli/$n.md" 'brief di prova' }
        $r
    }
}

Describe 'Get-Config' {
    BeforeEach { $script:R = New-TestRoot }
    AfterEach { Remove-Item $script:R -Recurse -Force -ErrorAction SilentlyContinue }

    It 'carica i quattro file' {
        $c = Get-Config -Root $script:R
        $c.States.deployingToTest | Should -Be 'Deploying to test'
        $c.States.automatedTest | Should -Be 'Automated test'
        $c.States.humanTest | Should -Be 'Human test'
        $c.States.PSObject.Properties.Name | Should -Not -Contain 'inTest'
        $c.Roles.dev.model | Should -Be 'opus'
        $c.Roles.dev.effort | Should -Be 'medium'
        $c.Limits.reviewCycles | Should -Be 2
        $c.Map.areas.Count | Should -BeGreaterThan 0
        $c.Map.boardProject | Should -Be 'DevOps.Agents'
    }

    It 'la shell dei ruoli e PowerShell, non Bash' {
        $c = Get-Config -Root $script:R
        foreach ($r in $c.Roles.PSObject.Properties) {
            $r.Value.tools | Should -Contain 'PowerShell'
            $r.Value.tools | Should -Not -Contain 'Bash'
        }
    }

    It 'ogni ruolo ha lo strumento Skill: senza, --tools gli toglie la skill regole-sviluppo' {
        $c = Get-Config -Root $script:R
        # il supervisore e di sola lettura e non carica le regole di sviluppo: non ha Skill (D51)
        foreach ($r in $c.Roles.PSObject.Properties | Where-Object Name -ne 'supervisore') {
            $r.Value.tools | Should -Contain 'Skill' -Because "il ruolo $($r.Name) deve poter caricare regole-sviluppo"
        }
    }

    It 'il ruolo supervisore (D51): sonnet, medium, sola lettura, nessuna transizione, senza Skill ne scrittura' {
        $r = (Get-Config -Root $script:R).Roles.supervisore
        $r.model | Should -Be 'sonnet'
        $r.effort | Should -Be 'medium'
        $r.brief | Should -Be 'ruoli/supervisore.md'
        @($r.tools) | Should -Be @('Read', 'Grep', 'Glob', 'PowerShell')
        @($r.transitions).Count | Should -Be 0
        Test-ReadOnlyRole $r | Should -BeTrue
    }

    It 'errore se una transizione usa una chiave assente da stati.json' {
        $p = "$script:R/config/ruoli.json"
        (Get-Content $p -Raw).Replace('"readyToMerge"', '"inventata"') | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*inventata*'
    }

    It 'errore se manca boardProject in mappa.json' {
        $p = "$script:R/config/mappa.json"
        (Get-Content $p -Raw) -replace '"boardProject":\s*"[^"]*",?', '' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*boardProject*'
    }

    It 'la sorgente del codice (github) vuole githubRepo nella forma owner/repo; ado o assente va bene' {
        $p = "$script:R/config/mappa.json"
        $m = Get-Content $p -Raw | ConvertFrom-Json
        $m.areas[0] | Add-Member source 'github' -Force
        $m | ConvertTo-Json -Depth 10 | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw "*githubRepo*"
        $m.areas[0] | Add-Member githubRepo 'acme/web' -Force
        $m | ConvertTo-Json -Depth 10 | Set-Content $p
        (Get-Config -Root $script:R).Map.areas[0].githubRepo | Should -Be 'acme/web'
        $m.areas[0].source = 'gitlab'
        $m | ConvertTo-Json -Depth 10 | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw "*ado o github*"
    }

    It 'i limiti della quota (D51) si leggono' {
        $c = Get-Config -Root $script:R
        $c.Limits.weeklyQuotaThreshold | Should -Be 0.70
        $c.Limits.quotaMarginMinutes | Should -Be 5
    }

    It 'errore se manca weeklyQuotaThreshold o e fuori da 0..1' {
        $p = "$script:R/config/limiti.json"
        $orig = Get-Content $p -Raw
        $orig -replace '"weeklyQuotaThreshold":\s*[0-9.]+,?', '' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*weeklyQuotaThreshold*'
        $orig -replace '"weeklyQuotaThreshold":\s*[0-9.]+', '"weeklyQuotaThreshold": 1.5' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*weeklyQuotaThreshold*'
    }

    It 'errore se quotaMarginMinutes e negativo' {
        $p = "$script:R/config/limiti.json"
        (Get-Content $p -Raw) -replace '"quotaMarginMinutes":\s*[0-9]+', '"quotaMarginMinutes": -1' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*quotaMarginMinutes*'
    }

    It 'D52: activeFeatureGroups e accesa nel file che si spedisce (gruppo 5)' {
        $v = (Get-Config -Root $script:R).Limits.activeFeatureGroups
        $v | Should -BeOfType [bool]
        $v | Should -BeTrue
    }

    It 'D52: errore se activeFeatureGroups manca o non e vero/falso' {
        $p = "$script:R/config/limiti.json"
        $orig = Get-Content $p -Raw
        $orig -replace '"activeFeatureGroups":\s*(true|false),?', '' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*activeFeatureGroups*'
        $orig -replace '"activeFeatureGroups":\s*(true|false)', '"activeFeatureGroups": "no"' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*activeFeatureGroups*'
    }

    It 'D59: collaudo.json si legge: comando docker, host, porta base, minuti' {
        $c = (Get-Config -Root $script:R).Acceptance
        @($c.dockerCommand).Count | Should -BeGreaterThan 0
        @($c.dockerCommand) | Should -Contain '{cartella}'
        $c.host | Should -Be 'localhost'
        $c.basePort | Should -Be 21000
        $c.creationMinutes | Should -Be 30
        $c.commandsMinutes | Should -Be 3
    }

    It 'D59: errore se collaudo.json manca o ha un comando vuoto o una porta base non numerica' {
        $p = "$script:R/config/collaudo.json"
        $orig = Get-Content $p -Raw
        $orig -replace '"dockerCommand":\s*\[[^\]]*\]', '"dockerCommand": []' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*dockerCommand*'
        $orig -replace '"basePort":\s*[0-9]+', '"basePort": "x"' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*basePort*'
        $orig -replace '"commandsMinutes":\s*[0-9]+', '"commandsMinutes": 0' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*commandsMinutes*'
        Remove-Item $p
        { Get-Config -Root $script:R } | Should -Throw '*collaudo*'
    }

    It 'D59: acceptanceEnvironments e un numero di almeno 1 in limiti.json' {
        (Get-Config -Root $script:R).Limits.acceptanceEnvironments | Should -Be 3
        $p = "$script:R/config/limiti.json"
        (Get-Content $p -Raw) -replace '"acceptanceEnvironments":\s*[0-9]+', '"acceptanceEnvironments": 0' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw '*acceptanceEnvironments*'
    }

    It 'D52: gli stati della Feature sono in stati.json' {
        $c = Get-Config -Root $script:R
        $c.States.featureNew | Should -Be 'New'
        $c.States.featureActive | Should -Be 'Active'
        $c.States.featureResolved | Should -Be 'Resolved'
        $c.States.featureClosed | Should -Be 'Closed'
        $c.States.featureRemoved | Should -Be 'Removed'
    }

    It 'D52: errore se manca uno stato della Feature' -ForEach 'featureNew', 'featureActive', 'featureResolved', 'featureClosed', 'featureRemoved' {
        $p = "$script:R/config/stati.json"
        (Get-Content $p -Raw) -replace "`"$_`":\s*`"[^`"]*`",?", '' | Set-Content $p
        { Get-Config -Root $script:R } | Should -Throw "*$_*"
    }

    It 'errore se un brief non esiste' {
        Remove-Item "$script:R/ruoli/dev.md"
        { Get-Config -Root $script:R } | Should -Throw '*dev*brief*'
    }
}

Describe 'Get-MapEntry' {
    It 'restituisce la riga giusta' {
        $v = Get-MapEntry -Area 'DevOps.Agents\AI\Stime'
        $v.repo | Should -Be 'Acme.AI'
        $v.pipelineDeploy | Should -Be 115
    }

    It 'errore con area sconosciuta' {
        { Get-MapEntry -Area 'Non\Esiste' } | Should -Throw '*sconosciuta*'
    }
}

Describe 'Find-MapEntry' {
    It 'cerca nella mappa gia letta e restituisce null se l area non c e' {
        $map = Get-Content (Join-Path $script:Repo 'config/mappa.json') -Raw | ConvertFrom-Json
        (Find-MapEntry -Map $map -Area 'DevOps.Agents\AI\Stime').repo | Should -Be 'Acme.AI'
        Find-MapEntry -Map $map -Area 'Non\Esiste' | Should -BeNullOrEmpty
    }
    It 'Get-VoceMappa con la mappa gia letta non rilegge il file' {
        $map = [pscustomobject]@{ areas = @([pscustomobject]@{ area = 'A\B'; repo = 'R' }) }
        (Get-MapEntry -Area 'A\B' -Map $map).repo | Should -Be 'R'
        { Get-MapEntry -Area 'X' -Map $map } | Should -Throw '*sconosciuta*'
    }
}

Describe 'Il ruolo collaudatore' {
    It 'esiste, con Opus medio, il suo brief, senza strumenti di scrittura e senza transizioni' {
        $r = (Get-Content (Join-Path $PSScriptRoot '../config/ruoli.json') -Raw | ConvertFrom-Json).collaudatore
        $r | Should -Not -BeNullOrEmpty
        $r.model | Should -Be 'opus'
        $r.effort | Should -Be 'medium'
        $r.brief | Should -Be 'ruoli/collaudatore.md'
        Test-Path (Join-Path $PSScriptRoot "../$($r.brief)") | Should -BeTrue
        @($r.tools) | Should -Not -Contain 'Write'
        @($r.tools) | Should -Not -Contain 'Edit'
        @($r.transitions).Count | Should -Be 0
    }
}

Describe 'Il ruolo mentore (D46)' {
    It 'e valido: Opus a sforzo alto, il suo brief, solo lettura e shell, nessuna transizione' {
        $c = Get-Config -Root $script:Repo
        $r = $c.Roles.mentore
        $r | Should -Not -BeNullOrEmpty
        $r.model | Should -Be 'opus'
        $r.effort | Should -Be 'high'
        $r.brief | Should -Be 'ruoli/mentore.md'
        Test-Path (Join-Path $script:Repo $r.brief) | Should -BeTrue
        (@($r.tools) -join ',') | Should -Be 'Read,Grep,Glob,PowerShell,Skill'
        @($r.transitions).Count | Should -Be 0
        Test-ReadOnlyRole -ConfigRole $r | Should -BeTrue
    }
}

Describe 'Test-ReadOnlyRole' {
    BeforeAll { $script:Roles = Get-Content (Join-Path $PSScriptRoot '../config/ruoli.json') -Raw | ConvertFrom-Json }

    It 'dev scrive i file: non e in sola lettura' {
        Test-ReadOnlyRole -ConfigRole $script:Roles.dev | Should -BeFalse
    }

    It '<_> non ha strumenti che scrivono file: e in sola lettura' -ForEach 'responsabile', 'reviewer', 'collaudatore' {
        Test-ReadOnlyRole -ConfigRole $script:Roles.$_ | Should -BeTrue
    }

    It 'basta uno strumento che scrive perche il ruolo non sia in sola lettura' {
        Test-ReadOnlyRole -ConfigRole ([pscustomobject]@{ tools = @('Read', 'Edit') }) | Should -BeFalse
    }
}

Describe 'Get-Config con gli override di impostazioni.json (D53)' {
    BeforeEach {
        $script:R = New-TestRoot
        $script:Data = Join-Path ([IO.Path]::GetTempPath()) ("dati-" + [guid]::NewGuid())
        New-Item -ItemType Directory $script:Data | Out-Null
    }
    AfterEach { Remove-Item $script:R, $script:Data -Recurse -Force -ErrorAction SilentlyContinue }

    It 'senza impostazioni.json vale il file del repo' {
        (Get-Config -Root $script:R -DataFolder $script:Data).Limits.weeklyQuotaThreshold | Should -Be 0.70
    }
    It 'un override sostituisce la chiave del file e lascia le altre' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "limits": { "weeklyQuotaThreshold": 0.85 } }'
        $l = (Get-Config -Root $script:R -DataFolder $script:Data).Limits
        $l.weeklyQuotaThreshold | Should -Be 0.85
        $l.activeSessions | Should -Be 3
    }
    It 'senza -CartellaDati legge quella di ATTREZZI_DATI' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "limits": { "weeklyQuotaThreshold": 0.55 } }'
        $prima = $env:ATTREZZI_DATI
        try { $env:ATTREZZI_DATI = $script:Data; (Get-Config -Root $script:R).Limits.weeklyQuotaThreshold | Should -Be 0.55 }
        finally { $env:ATTREZZI_DATI = $prima }
    }
    It 'un override invalido e un errore chiaro che dice da dove viene (come per il file)' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "limits": { "weeklyQuotaThreshold": 1.5 } }'
        { Get-Config -Root $script:R -DataFolder $script:Data } | Should -Throw "*'weeklyQuotaThreshold' deve essere fra 0 (escluso) e 1*impostazioni.json*weeklyQuotaThreshold*"
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "limits": { "activeFeatureGroups": "no" } }'
        { Get-Config -Root $script:R -DataFolder $script:Data } | Should -Throw "*activeFeatureGroups*vero/falso*impostazioni.json*"
    }
    It 'un override con una chiave che limiti.json non ha e un errore' {
        Set-Content (Join-Path $script:Data 'impostazioni.json') '{ "limits": { "sogliaQuotaSetimanale": 0.8 } }'
        { Get-Config -Root $script:R -DataFolder $script:Data } | Should -Throw "*'limiti.sogliaQuotaSetimanale' non esiste*"
    }
    It 'un file di config del repo invalido resta un errore senza il suffisso degli override' {
        $f = Join-Path $script:R 'config/limiti.json'
        $l = Get-Content $f -Raw | ConvertFrom-Json; $l.weeklyQuotaThreshold = 2; $l | ConvertTo-Json | Set-Content $f
        try { Get-Config -Root $script:R -DataFolder $script:Data; throw 'doveva fallire' } catch { $_.Exception.Message | Should -Not -Match 'impostazioni.json' }
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
