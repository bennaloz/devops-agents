BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Ado.psm1') -Force

    # Una risposta di GitHub come la restituisce Invoke-RestMethod: oggetti, non testo.
    function global:New-GhResponse([string]$Json) { $Json | ConvertFrom-Json }
    function global:New-GhPrFixture([int]$Number, [string]$State = 'open', [string]$Sha = 'HEAD1', $Merged = $null, $Mergeable = $true, [string]$MergeableState = 'clean', [string]$Branch = 'feature/42-x') {
        [pscustomobject]@{ number = $Number; state = $State; merged_at = $Merged; title = "PR $Number"; html_url = "https://github.com/acme/web/pull/$Number"
            mergeable = $Mergeable; mergeable_state = $MergeableState; body = 'descrizione'
            head = [pscustomobject]@{ sha = $Sha; ref = $Branch } }
    }
    function global:New-GhCheck([string]$Status = 'completed', [string]$Conclusion = 'success', [string]$Url = 'https://github.com/acme/web/actions/runs/77/job/1') {
        [pscustomobject]@{ status = $Status; conclusion = $Conclusion; details_url = $Url }
    }
}

Describe 'GitHub: gli esiti dei controlli' {
    It 'un check run concluso diventa verde o rosso, uno in corso inCorso' {
        Get-GhCheckOutcome (New-GhCheck 'completed' 'success') | Should -Be 'verde'
        Get-GhCheckOutcome (New-GhCheck 'completed' 'skipped') | Should -Be 'verde'
        Get-GhCheckOutcome (New-GhCheck 'completed' 'failure') | Should -Be 'rossa'
        Get-GhCheckOutcome (New-GhCheck 'completed' 'timed_out') | Should -Be 'rossa'
        Get-GhCheckOutcome (New-GhCheck 'in_progress' $null) | Should -Be 'inCorso'
        Get-GhCheckOutcome (New-GhCheck 'queued' $null) | Should -Be 'inCorso'
    }

    It 'uno status classico segue il suo state' {
        Get-GhCheckOutcome ([pscustomobject]@{ state = 'success' }) | Should -Be 'verde'
        Get-GhCheckOutcome ([pscustomobject]@{ state = 'error' }) | Should -Be 'rossa'
        Get-GhCheckOutcome ([pscustomobject]@{ state = 'pending' }) | Should -Be 'inCorso'
    }

    It "l'origine: un run di Azure Pipelines porta il buildId, uno di Actions il run" {
        $ado = Get-GhCheckOrigin (New-GhCheck -Url 'https://dev.azure.com/acme/0000/_build/results?buildId=4321&view=logs')
        $ado.BuildIdAdo | Should -Be 4321
        $ado.RunActions | Should -BeNullOrEmpty
        $gh = Get-GhCheckOrigin (New-GhCheck -Url 'https://github.com/acme/web/actions/runs/987/job/5')
        $gh.RunActions | Should -Be 987
        $gh.BuildIdAdo | Should -BeNullOrEmpty
    }

    It 'lo stato della PR con i nomi di Azure DevOps' {
        ConvertTo-GhPrState (New-GhPrFixture 1 'open') | Should -Be 'active'
        ConvertTo-GhPrState (New-GhPrFixture 1 'closed' -Merged '2026-11-20T10:00:00Z') | Should -Be 'completed'
        ConvertTo-GhPrState (New-GhPrFixture 1 'closed') | Should -Be 'abandoned'
    }

    It 'il link di una PR sulla card si riconosce, un altro link no' {
        $l = ConvertFrom-GhPrUrl 'https://github.com/acme/web/pull/12'
        $l.RepoGh | Should -Be 'acme/web'
        $l.Id | Should -Be 12
        ConvertFrom-GhPrUrl 'https://github.com/acme/web/issues/12' | Should -BeNullOrEmpty
        ConvertFrom-GhPrUrl 'https://acme.visualstudio.com/P/_git/R/pullrequest/12' | Should -BeNullOrEmpty
    }
}

Describe 'GitHub: chiamate' {
    BeforeEach {
        Mock Get-GhHeader -ModuleName GitHub { @{ Authorization = 'Bearer SEGRETO-FINTO'; Accept = 'application/vnd.github+json' } }
    }

    It 'Get-GhPr: PR attiva con controlli verdi sul commit di testa' {
        Mock Invoke-RestMethod -ModuleName GitHub {
            switch -Wildcard ([string]$Uri) {
                '*/pulls?head=*' { @(New-GhPrFixture 7) }
                '*/pulls/7' { New-GhPrFixture 7 }
                '*/commits/HEAD1/check-runs*' { [pscustomobject]@{ check_runs = @(New-GhCheck) } }
                '*/commits/HEAD1/status' { [pscustomobject]@{ statuses = @() } }
                default { throw "chiamata inattesa $Uri" }
            }
        }
        $pr = Get-GhPr 'acme/web' 'feature/42-x' -Destination 'develop'
        $pr.Id | Should -Be 7
        $pr.State | Should -Be 'active'
        $pr.Validation | Should -Be 'verde'
        $pr.LastCommit | Should -Be 'HEAD1'
        $pr.RunActions | Should -Be 77
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter {
            $Uri -like 'https://api.github.com/repos/acme/web/pulls?head=acme%3Afeature%2F42-x&base=develop&state=open*' }
    }

    It 'Get-GhPr: un controllo in corso vince su uno rosso, uno rosso su uno verde' {
        $global:FxCheck = @((New-GhCheck 'completed' 'failure' 'https://dev.azure.com/acme/x/_build/results?buildId=55'), (New-GhCheck))
        Mock Invoke-RestMethod -ModuleName GitHub {
            switch -Wildcard ([string]$Uri) {
                '*/pulls?head=*' { @(New-GhPrFixture 7) }
                '*/pulls/7' { New-GhPrFixture 7 }
                '*/check-runs*' { [pscustomobject]@{ check_runs = $global:FxCheck } }
                '*/status' { [pscustomobject]@{ statuses = @() } }
            }
        }
        $failed = Get-GhPr 'acme/web' 'feature/42-x'
        $failed.Validation | Should -Be 'rossa'
        $failed.BuildId | Should -Be 55
        $global:FxCheck += New-GhCheck 'in_progress' $null
        (Get-GhPr 'acme/web' 'feature/42-x').Validation | Should -Be 'inCorso'
    }

    It 'Get-GhPr: conflitti, e unione ancora da calcolare' {
        $global:FxPr = New-GhPrFixture 7 -Mergeable $false -MergeableState 'dirty'
        Mock Invoke-RestMethod -ModuleName GitHub {
            switch -Wildcard ([string]$Uri) {
                '*/pulls?head=*' { @(New-GhPrFixture 7) }
                '*/pulls/7' { $global:FxPr }
                '*/check-runs*' { [pscustomobject]@{ check_runs = @(New-GhCheck) } }
                '*/status' { [pscustomobject]@{ statuses = @() } }
            }
        }
        (Get-GhPr 'acme/web' 'feature/42-x').Validation | Should -Be 'conflitti'
        $global:FxPr = New-GhPrFixture 7 -Mergeable $null -MergeableState 'unknown'
        (Get-GhPr 'acme/web' 'feature/42-x').Validation | Should -Be 'inCorso'
    }

    It 'Get-GhPr: senza PR attiva, con -AncheCompletate, la PR unita' {
        Mock Invoke-RestMethod -ModuleName GitHub { @(New-GhPrFixture 9 'closed' 'HEAD9' '2026-11-20T10:00:00Z') }
        Get-GhPr 'acme/web' 'feature/42-x' | Should -BeNullOrEmpty
        $pr = Get-GhPr 'acme/web' 'feature/42-x' -AlsoCompleted
        $pr.Id | Should -Be 9
        $pr.State | Should -Be 'completed'
        $pr.Validation | Should -Be 'assente'
        $pr.LastCommit | Should -Be 'HEAD9'
    }

    It 'Get-GhPr: la PR unita porta il commit di merge (D61); null se GitHub non lo da' {
        Mock Invoke-RestMethod -ModuleName GitHub { $p = New-GhPrFixture 9 'closed' 'HEAD9' '2026-11-20T10:00:00Z'; $p | Add-Member merge_commit_sha 'M9'; @($p) }
        (Get-GhPr 'acme/web' 'feature/42-x' -AlsoCompleted).CommitMerge | Should -Be 'M9'
        Mock Invoke-RestMethod -ModuleName GitHub { @(New-GhPrFixture 9 'closed' 'HEAD9' '2026-11-20T10:00:00Z') }
        (Get-GhPr 'acme/web' 'feature/42-x' -AlsoCompleted).CommitMerge | Should -BeNullOrEmpty
    }

    It 'Get-GhFilePr: i file della PR pagina per pagina, con il nome di prima dei rinominati, senza doppioni (D62)' {
        Mock Invoke-RestMethod -ModuleName GitHub {
            if ($Uri -like '*page=1') { return @(1..100 | ForEach-Object { [pscustomobject]@{ filename = "src/f$_.cs" } }) }
            @([pscustomobject]@{ filename = 'src/nuovo.cs'; previous_filename = 'src/vecchio.cs' }, [pscustomobject]@{ filename = 'src/f1.cs' })
        }
        $f = Get-GhPrFiles 'acme/web' 7
        $f.Count | Should -Be 102
        $f | Should -Contain 'src/vecchio.cs'
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 2 -Exactly -ParameterFilter { $Uri -like '*/repos/acme/web/pulls/7/files?per_page=100&page=*' }
    }

    It 'Test-GhCommitContenuto: vero se il deploy e avanti o uguale al commit, falso se e indietro o divergente' {
        Mock Invoke-RestMethod -ModuleName GitHub { [pscustomobject]@{ status = 'ahead' } }
        Test-GhCommitContained 'acme/web' 'm1' 'd9' | Should -BeTrue
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter { $Uri -like '*/repos/acme/web/compare/m1...d9' }
        Mock Invoke-RestMethod -ModuleName GitHub { [pscustomobject]@{ status = 'identical' } }
        Test-GhCommitContained 'acme/web' 'm1' 'd9' | Should -BeTrue
        Mock Invoke-RestMethod -ModuleName GitHub { [pscustomobject]@{ status = 'diverged' } }
        Test-GhCommitContained 'acme/web' 'm1' 'd9' | Should -BeFalse
        Mock Invoke-RestMethod -ModuleName GitHub { [pscustomobject]@{ status = 'behind' } }
        Test-GhCommitContained 'acme/web' 'm1' 'd9' | Should -BeFalse
    }

    It 'New-GhPr apre la PR verso la destinazione con AB#<card> nella descrizione' {
        Mock Invoke-RestMethod -ModuleName GitHub { [pscustomobject]@{ number = 15; html_url = 'https://github.com/acme/web/pull/15' } }
        $r = New-GhPr 'acme/web' 'feature/42-x' 'Titolo' 'Testo' 42 'develop'
        $r.Id | Should -Be 15
        $r.Url | Should -Be 'https://github.com/acme/web/pull/15'
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and $Uri -eq 'https://api.github.com/repos/acme/web/pulls' -and
            ($Body | ConvertFrom-Json).head -eq 'feature/42-x' -and ($Body | ConvertFrom-Json).base -eq 'develop' -and ($Body | ConvertFrom-Json).body -match 'AB#42$' }
    }

    It 'Complete-GhPr unisce con merge commit sul commit verificato e cancella il ramo' {
        Mock Invoke-RestMethod -ModuleName GitHub { if ($Method -eq 'Get') { New-GhPrFixture 7 -Sha 'NUOVO' } }
        Complete-GhPr 'acme/web' 7 'VERIFICATO'
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Put' -and $Uri -like '*/pulls/7/merge' -and ($Body | ConvertFrom-Json).sha -eq 'VERIFICATO' -and ($Body | ConvertFrom-Json).merge_method -eq 'merge' }
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter { $Method -eq 'Delete' -and $Uri -like '*/git/refs/heads/feature/42-x' }
    }

    It 'Complete-GhPr: un ramo gia cancellato da GitHub non e un errore' {
        Mock Invoke-RestMethod -ModuleName GitHub {
            if ($Method -eq 'Get') { return New-GhPrFixture 7 }
            if ($Method -eq 'Delete') { throw 'Reference does not exist' }
        }
        { Complete-GhPr 'acme/web' 7 } | Should -Not -Throw
    }

    It 'Start-GhRivalutazione rilancia una volta per run i job falliti di Actions e restituisce le build di Azure Pipelines' {
        Mock Invoke-RestMethod -ModuleName GitHub {
            switch -Wildcard ([string]$Uri) {
                '*/pulls?head=*' { @(New-GhPrFixture 7) }
                '*/check-runs*' { [pscustomobject]@{ check_runs = @(
                            (New-GhCheck 'completed' 'failure' 'https://github.com/acme/web/actions/runs/77/job/1'),
                            (New-GhCheck 'completed' 'failure' 'https://github.com/acme/web/actions/runs/77/job/2'),
                            (New-GhCheck 'completed' 'failure' 'https://dev.azure.com/acme/x/_build/results?buildId=55'),
                            (New-GhCheck 'completed' 'success' 'https://github.com/acme/web/actions/runs/78/job/1')) } }
                '*/status' { [pscustomobject]@{ statuses = @() } }
                '*/rerun-failed-jobs' { $null }
            }
        }
        $r = Start-GhReevaluation 'acme/web' 'feature/42-x'
        $r.Actions | Should -Be 1
        $r.BuildAdo | Should -Be @(55)
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' -and $Uri -like '*/actions/runs/77/rerun-failed-jobs' }
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -Times 0 -Exactly -ParameterFilter { $Uri -like '*/actions/runs/78/*' }
    }

    It 'Start-GhRivalutazione -Scadute non fa niente: su GitHub non ci sono validazioni scadute' {
        Mock Invoke-RestMethod -ModuleName GitHub { throw 'nessuna chiamata' }
        $r = Start-GhReevaluation 'acme/web' 'feature/42-x' -Expired
        $r.Actions | Should -Be 0
        @($r.BuildAdo).Count | Should -Be 0
    }

    It 'Get-GhRami: i nomi dei rami con il prefisso' {
        Mock Invoke-RestMethod -ModuleName GitHub { @([pscustomobject]@{ ref = 'refs/heads/feature/42-x' }, [pscustomobject]@{ ref = 'refs/heads/feature/420-y' }) }
        Get-GhBranches 'acme/web' 'feature/42' | Should -Be @('feature/42-x', 'feature/420-y')
        Should -Invoke Invoke-RestMethod -ModuleName GitHub -ParameterFilter { $Uri -eq 'https://api.github.com/repos/acme/web/git/matching-refs/heads/feature/42' }
    }

    It 'un errore di GitHub non mostra il token' {
        Mock Invoke-RestMethod -ModuleName GitHub { throw 'Unauthorized: Bearer SEGRETO-FINTO' }
        $msg = try { Get-GhBranches 'acme/web' 'feature/1'; '' } catch { $_.Exception.Message }
        $msg | Should -BeLike 'Chiamata a GitHub fallita*'
        $msg | Should -Not -BeLike '*SEGRETO-FINTO*'
    }

    It 'un githubRepo sbagliato si ferma prima della chiamata' {
        Mock Invoke-RestMethod -ModuleName GitHub { throw 'nessuna chiamata' }
        { Get-GhBranches 'acme' 'feature/1' } | Should -Throw '*<owner>/<repo>*'
    }
}

Describe 'Ado: il codice di un area su GitHub' {
    BeforeEach {
        Mock Get-AdoHeader -ModuleName Ado { @{ Authorization = 'Basic SEGRETO-FINTO' } }
        Mock Read-AdoMap -ModuleName Ado {
            '{ "boardProject": "DevOps.Agents",
               "areas": [ { "area": "DevOps.Agents\\Web", "repo": "Acme.Web", "adoProject": "Acme.Web", "source": "github", "githubRepo": "acme/web" },
                         { "area": "DevOps.Agents\\AI", "repo": "Acme.AI", "adoProject": "Acme.AI" } ],
               "tools": { "repo": "DevOps.Agents", "source": "github", "githubRepo": "acme/devops-agents" } }' | ConvertFrom-Json
        }
    }

    It 'Get-SorgenteRepo: github per le aree che lo dicono e per gli attrezzi, ado per le altre e per i repo sconosciuti' {
        $g = Get-RepoSource -Project 'Acme.Web' -Repo 'Acme.Web'
        $g.Type | Should -Be 'github'
        $g.RepoGh | Should -Be 'acme/web'
        (Get-RepoSource -Project 'DevOps.Agents' -Repo 'DevOps.Agents').RepoGh | Should -Be 'acme/devops-agents'
        (Get-RepoSource -Project 'Acme.AI' -Repo 'Acme.AI').Type | Should -Be 'ado'
        (Get-RepoSource -Project 'Altro' -Repo 'Altro').Type | Should -Be 'ado'
    }

    It 'Get-AdoPr su un area GitHub passa da GitHub e apre il log di Azure Pipelines sulla pagina della build' {
        Mock Get-GhPr -ModuleName Ado { [pscustomobject]@{ Id = 7; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'x'; LastCommit = 'H'; RunActions = $null } }
        Mock Invoke-RestMethod -ModuleName Ado { throw 'nessuna chiamata ad Azure DevOps' }
        $pr = Get-AdoPr -Project 'Acme.Web' -Repo 'Acme.Web' -Branch 'feature/42-x'
        $pr.Validation | Should -Be 'rossa'
        $pr.UrlLog | Should -Be 'https://acme.visualstudio.com/Acme.Web/_build/results?buildId=55'
        Should -Invoke Get-GhPr -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $RepoGh -eq 'acme/web' -and $Branch -eq 'feature/42-x' }
    }

    It 'Get-AdoFilePr e Get-AdoFileRepo su un area GitHub chiedono a GitHub; un file che non c e vale null (D62)' {
        Mock Get-GhPrFiles -ModuleName Ado { @('a.cs', 'b.cs') }
        Mock Get-GhFile -ModuleName Ado { if ($Path -eq 'manca.json') { throw 'Chiamata a GitHub fallita: 404 (Not Found)' }; '{ }' }
        Mock Invoke-RestMethod -ModuleName Ado { throw 'nessuna chiamata ad Azure DevOps' }
        Get-AdoFilePr -Project 'Acme.Web' -Repo 'Acme.Web' -PrId 7 | Should -Be @('a.cs', 'b.cs')
        Get-AdoFileRepo -Project 'Acme.Web' -Repo 'Acme.Web' -Path 'build-paths.json' | Should -Be '{ }'
        Get-AdoFileRepo -Project 'Acme.Web' -Repo 'Acme.Web' -Path 'manca.json' | Should -BeNullOrEmpty
        Should -Invoke Get-GhFile -ModuleName Ado -ParameterFilter { $RepoGh -eq 'acme/web' -and $Branch -eq 'develop' }
    }

    It 'Test-AdoCommitContenuto su un area GitHub chiede a GitHub, non ad Azure DevOps (D61)' {
        Mock Test-GhCommitContained -ModuleName Ado { $true }
        Mock Invoke-RestMethod -ModuleName Ado { throw 'nessuna chiamata ad Azure DevOps' }
        Test-AdoCommitContained -Project 'Acme.Web' -Repo 'Acme.Web' -Commit 'm1' -In 'd9' | Should -BeTrue
        Should -Invoke Test-GhCommitContained -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $RepoGh -eq 'acme/web' -and $Commit -eq 'm1' -and $In -eq 'd9' }
    }

    It 'New-AdoPr su un area GitHub apre la PR su GitHub e mette il link sulla card' {
        Mock New-GhPr -ModuleName Ado { [pscustomobject]@{ Id = 15; Url = 'https://github.com/acme/web/pull/15' } }
        Mock Invoke-RestMethod -ModuleName Ado { if ($Method -eq 'Get') { [pscustomobject]@{ id = 42; relations = @() } } }
        $id = New-AdoPr -Project 'Acme.Web' -Repo 'Acme.Web' -Branch 'feature/42-x' -Title 'T' -Description 'D' -CardId 42
        $id | Should -Be 15
        Should -Invoke Invoke-RestMethod -ModuleName Ado -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Patch' -and $Uri -like '*/_apis/wit/workitems/42?*' -and $ContentType -eq 'application/json-patch+json' -and
            (@($Body | ConvertFrom-Json)[0].value.rel -eq 'Hyperlink') -and (@($Body | ConvertFrom-Json)[0].value.url -eq 'https://github.com/acme/web/pull/15') }
    }

    It 'New-AdoPr: un link che la card ha gia non si aggiunge' {
        Mock New-GhPr -ModuleName Ado { [pscustomobject]@{ Id = 15; Url = 'https://github.com/acme/web/pull/15' } }
        Mock Invoke-RestMethod -ModuleName Ado {
            if ($Method -eq 'Get') { [pscustomobject]@{ id = 42; relations = @([pscustomobject]@{ rel = 'Hyperlink'; url = 'https://github.com/acme/web/pull/15' }) } }
        }
        [void](New-AdoPr -Project 'Acme.Web' -Repo 'Acme.Web' -Branch 'feature/42-x' -Title 'T' -Description 'D' -CardId 42)
        Should -Invoke Invoke-RestMethod -ModuleName Ado -Times 0 -Exactly -ParameterFilter { $Method -eq 'Patch' }
    }

    It 'Get-AdoPrCollegata ritrova la PR di GitHub dal link sulla card, con progetto e repo della mappa' {
        Mock Invoke-RestMethod -ModuleName Ado { [pscustomobject]@{ id = 42; relations = @(
                    [pscustomobject]@{ rel = 'Hyperlink'; url = 'https://github.com/acme/web/pull/3' },
                    [pscustomobject]@{ rel = 'Hyperlink'; url = 'https://github.com/acme/web/pull/15' },
                    [pscustomobject]@{ rel = 'Hyperlink'; url = 'https://esempio.invalid/altro' }) } }
        Mock Get-GhPrById -ModuleName Ado { New-GhPrFixture 15 'closed' -Merged '2026-11-20T10:00:00Z' }
        $pr = Get-LinkedAdoPr -CardId 42
        $pr.Id | Should -Be 15
        $pr.State | Should -Be 'completed'
        $pr.Project | Should -Be 'Acme.Web'
        $pr.Repo | Should -Be 'Acme.Web'
        $pr.Branch | Should -Be 'feature/42-x'
        Should -Invoke Get-GhPrById -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $RepoGh -eq 'acme/web' -and $Id -eq 15 }
    }

    It 'Start-AdoRivalutazione su un area GitHub conta i run di Actions e rilancia le build di Azure Pipelines' {
        Mock Start-GhReevaluation -ModuleName Ado { [pscustomobject]@{ Actions = 1; BuildAdo = @(55, 56) } }
        Mock Invoke-RestMethod -ModuleName Ado { $null }
        Start-AdoReevaluation -Project 'Acme.Web' -Repo 'Acme.Web' -Branch 'feature/42-x' | Should -Be 3
        Should -Invoke Invoke-RestMethod -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' -and $Uri -like '*/Acme.Web/_apis/build/builds/55?retry=true*' }
        Should -Invoke Invoke-RestMethod -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $Method -eq 'Patch' -and $Uri -like '*/Acme.Web/_apis/build/builds/56?retry=true*' }
    }

    It 'Get-AdoRamoCard su un area GitHub filtra i rami come su Azure Repos' {
        Mock Get-GhBranches -ModuleName Ado { if ($Prefix -eq 'feature/42') { @('feature/42-x', 'feature/420-y') } else { @() } }
        Get-AdoCardBranch -Project 'Acme.Web' -Repo 'Acme.Web' -CardId 42 | Should -Be 'feature/42-x'
    }

    It 'Get-AdoUrlPr: il link alla PR su GitHub' {
        Get-AdoUrlPr -Project 'Acme.Web' -Repo 'Acme.Web' -Id 15 | Should -Be 'https://github.com/acme/web/pull/15'
        Get-AdoUrlPr -Project 'Acme.AI' -Repo 'Acme.AI' -Id 15 | Should -Be 'https://acme.visualstudio.com/Acme.AI/_git/Acme.AI/pullrequest/15'
    }

    It 'Get-AdoParametriDeploy legge lo YAML da GitHub quando la pipeline e su un repo GitHub' {
        Mock Invoke-RestMethod -ModuleName Ado {
            [pscustomobject]@{ configuration = [pscustomobject]@{ path = '/ci/deploy.yml'; repository = [pscustomobject]@{ id = 'acme/web'; type = 'gitHub' } } }
        }
        Mock Get-GhFile -ModuleName Ado { "parameters:`n- name: deployWeb`n  type: boolean`n  default: false`nsteps: []" }
        Get-AdoDeployParameters -Project 'Acme.Web' -PipelineId 9 -Branch 'feature/42-x' | Should -Be @('deployWeb')
        Should -Invoke Get-GhFile -ModuleName Ado -Times 1 -Exactly -ParameterFilter { $RepoGh -eq 'acme/web' -and $Path -eq '/ci/deploy.yml' -and $Branch -eq 'feature/42-x' }
    }
}
