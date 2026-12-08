BeforeAll {
    # D53: Get-Config e Get-ConfigSupervisore leggono impostazioni.json dalla cartella dati: i test non devono vedere quella vera di chi li lancia.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    # I moduli si caricano prima, nello stesso modo dello script, cosi i Mock trovano i comandi da sostituire.
    foreach ($m in 'Config', 'Ado', 'Stato', 'Decisioni', 'Sessioni', 'Memoria', 'MemoriaRepo') {
        Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -Global
    }
    . (Join-Path $PSScriptRoot '../src/Istantanea.ps1')
    $script:Cfg = Get-Config
    $script:States = $script:Cfg.States
    # l'interruttore di D52 e spento in config/limiti.json fino al gruppo 4: i test della funzionalita lo accendono
    $script:Cfg.Limits.activeFeatureGroups = $true

    # il log dello script che carica Istantanea.ps1: qui raccoglie le righe
    function Write-Log([string]$Level, [string]$Message) { $global:FxLog += "$Level $Message" }

    function script:New-CardEntry([int]$Id, [string]$Key = 'inReview', $ParentId = $null) {
        [pscustomobject]@{ Id = $Id; Revision = 3; Type = 'User Story'; Title = "Card $Id"; State = $script:States.$Key; Tag = @($script:States.tagAgents); Area = 'DevOps.Agents\AI\Stime'; ParentId = $ParentId }
    }
    function script:New-Child([int]$Id, [string]$Key = 'inDevelopment', [string[]]$Tag = @()) {
        [pscustomobject]@{ Id = $Id; State = $script:States.$Key; Tag = @($Tag); Type = 'User Story' }
    }
    function script:New-Parent([int]$Id = 7, [string]$Type = 'Feature') {
        [pscustomobject]@{ Id = $Id; Type = $Type; Title = 'Una funzionalita'; State = 'New'; Tag = @(); Area = 'DevOps.Agents\AI\Stime'; ChildrenIds = @(20, 21, 22) }
    }
    # Il mondo finto: i padri (id -> padre) e le figlie di ogni padre (id -> figlie). Le chiamate si contano sui mock.
    function script:Set-World($Parents, $Children) {
        # le figlie che il padre elenca sono quelle che il mondo finto ha (un padre che ne elenca di piu e un caso a parte)
        foreach ($k in @($Parents.Keys)) { if ($Children.ContainsKey($k)) { $Parents[$k].ChildrenIds = @($Children[$k] | ForEach-Object { $_.Id }) } }
        $global:FxParents = $Parents
        $global:FxChildren = $Children
        $global:FxLog = @()
        Mock Get-AdoFeature { $global:FxParents[[int]$Id] }
        Mock Get-AdoFeatureChildren { @($global:FxChildren[7]) }
    }
    function script:New-Context { New-CycleContext $script:Cfg @() 'u-ric' (Join-Path $TestDrive 'quota-inesistente.json') }
    $script:WithClosing = {
        @{ 7 = @((script:New-Child 20), (script:New-Child 21 'inFeatureBranch'), (script:New-Child 22 'draft' @($script:States.tagClosing, $script:States.tagAgents))) }
    }
}

Describe 'Get-CardFeatureGroup' {
    It 'una card senza padre e isolata: null e nessuna chiamata in piu' {
        script:Set-World @{} @{}
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20) (script:New-Context) | Should -BeNullOrEmpty
        Should -Invoke Get-AdoFeature -Times 0 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 0 -Exactly
    }

    It 'una Feature senza card di chiusura non e una funzionalita D52: la card e isolata' {
        script:Set-World @{ 7 = (script:New-Parent) } @{ 7 = @((script:New-Child 20), (script:New-Child 21)) }
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) | Should -BeNullOrEmpty
    }

    It 'una card della funzionalita: Feature, chiusura, sorelle senza la chiusura, Ramo nullo, non e la chiusura' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $f.Feature.Id | Should -Be 7
        $f.Closing | Should -Be 22
        @($f.Siblings | ForEach-Object Id) | Should -Be @(20, 21)
        $f.Branch | Should -BeNullOrEmpty
        $f.IsClosing | Should -BeFalse
    }

    It 'la card di chiusura sa di esserlo' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 22 'draft' 7) (script:New-Context)
        $f.IsClosing | Should -BeTrue
        $f.Closing | Should -Be 22
        @($f.Siblings | ForEach-Object Id) | Should -Be @(20, 21)
    }

    It 'una sorella Removed non e fra le sorelle' {
        script:Set-World @{ 7 = (script:New-Parent) } @{ 7 = @(
            (script:New-Child 20), (script:New-Child 21 'removed'), (script:New-Child 22 'draft' @($script:States.tagClosing))) }
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        @($f.Siblings | ForEach-Object Id) | Should -Be @(20)
    }

    It 'due card della stessa Feature nello stesso giro: due chiamate in totale (il padre e le figlie), nessuna per card' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $ctx = script:New-Context
        $a = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx
        $b = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 1 -Exactly
        $a.Closing | Should -Be 22
        $b.Closing | Should -Be 22
    }

    It 'un padre che non e una Feature: la card e isolata, il padre si legge una volta sola, le figlie mai' {
        script:Set-World @{ 7 = (script:New-Parent 7 'Epic') } @{}
        $ctx = script:New-Context
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx | Should -BeNullOrEmpty
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx | Should -BeNullOrEmpty
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 0 -Exactly
    }

    It 'un giro nuovo (contesto nuovo) rilegge il padre e le figlie' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        Should -Invoke Get-AdoFeature -Times 2 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 2 -Exactly
    }

    It 'la lettura del padre che fallisce da Errore (non null), un WARN nel log, una lettura sola per il giro' {
        script:Set-World @{} @{}
        Mock Get-AdoFeature { throw 'ADO non risponde' }
        $ctx = script:New-Context
        $a = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx
        $b = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx
        $a | Should -Not -BeNullOrEmpty
        $a.Error | Should -BeLike '*ADO non risponde*'
        $b.Error | Should -BeLike '*ADO non risponde*'
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        $global:FxLog.Count | Should -Be 1
        $global:FxLog[0] | Should -BeLike 'WARN*7*ADO non risponde*'
    }

    It 'la lettura delle figlie che fallisce da Errore, non una card isolata' {
        script:Set-World @{ 7 = (script:New-Parent) } @{}
        Mock Get-AdoFeatureChildren { throw 'figlie illeggibili' }
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $f.Error | Should -BeLike '*figlie illeggibili*'
        $global:FxLog.Count | Should -Be 1
    }
}

Describe 'Get-FunzionalitaCard: il ramo della funzionalita' {
    BeforeEach {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $global:FxBranch = 'feature/f7-una-funzionalita'
        Mock Get-AdoCardBranch { $global:FxBranch }
        $script:RepoEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P' }
    }

    It 'riempie Ramo con il ramo trovato su origin per id della Feature, via REST nel progetto e nel repo della Voce' {
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry
        $f.Branch | Should -Be 'feature/f7-una-funzionalita'
        Should -Invoke Get-AdoCardBranch -Times 1 -Exactly -ParameterFilter { $Project -eq 'P' -and $Repo -eq 'Repo.Prova' -and $FeatureId -eq 7 }
    }

    It 'un ramo non ancora pubblicato e Ramo nullo, non un errore' {
        $global:FxBranch = $null
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry
        $f.Error | Should -BeNullOrEmpty
        $f.Branch | Should -BeNullOrEmpty
        $f.Closing | Should -Be 22
    }

    It 'una ricerca sola per Feature in un giro con due card (e con la chiusura), nella stessa cache' {
        $ctx = script:New-Context
        $a = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx $script:RepoEntry
        $b = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx $script:RepoEntry
        $c = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 22 'draft' 7) $ctx $script:RepoEntry
        Should -Invoke Get-AdoCardBranch -Times 1 -Exactly
        $a.Branch | Should -Be $b.Branch
        $c.Branch | Should -Be 'feature/f7-una-funzionalita'
    }

    It 'un ramo nullo resta in cache per il giro: una sola ricerca anche se non c e' {
        $global:FxBranch = $null
        $ctx = script:New-Context
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx $script:RepoEntry
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx $script:RepoEntry
        Should -Invoke Get-AdoCardBranch -Times 1 -Exactly
    }

    It 'un giro nuovo cerca di nuovo il ramo' {
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry
        $null = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry
        Should -Invoke Get-AdoCardBranch -Times 2 -Exactly
    }

    It 'una card isolata non costa nessuna ricerca, ne una Feature senza chiusura, ne un padre che non e una Feature' {
        $ctx = script:New-Context
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 30) $ctx $script:RepoEntry | Should -BeNullOrEmpty
        script:Set-World @{ 7 = (script:New-Parent) } @{ 7 = @((script:New-Child 20)) }
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry | Should -BeNullOrEmpty
        script:Set-World @{ 7 = (script:New-Parent 7 'Epic') } @{}
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry | Should -BeNullOrEmpty
        Should -Invoke Get-AdoCardBranch -Times 0 -Exactly
    }

    It 'una Feature Removed e come una card isolata: null, e nessuna ricerca' {
        $parent = script:New-Parent; $parent.State = $script:States.featureRemoved
        script:Set-World @{ 7 = $parent } (& $script:WithClosing)
        Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) $script:RepoEntry | Should -BeNullOrEmpty
        Should -Invoke Get-AdoCardBranch -Times 0 -Exactly
    }

    It 'senza Voce non si cerca e Ramo resta nullo' {
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $f.Branch | Should -BeNullOrEmpty
        Should -Invoke Get-AdoCardBranch -Times 0 -Exactly
    }

    It 'se la ricerca fallisce da Errore (mai Ramo nullo: vorrebbe dire da creare), un WARN, una ricerca sola per il giro' {
        Mock Get-AdoCardBranch { throw 'ADO non risponde' }
        $ctx = script:New-Context
        $a = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) $ctx $script:RepoEntry
        $b = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 21 'inReview' 7) $ctx $script:RepoEntry
        $a.Error | Should -BeLike '*ADO non risponde*'
        $b.Error | Should -BeLike '*ADO non risponde*'
        Should -Invoke Get-AdoCardBranch -Times 1 -Exactly
        $global:FxLog.Count | Should -Be 1
        $global:FxLog[0] | Should -BeLike 'WARN*7*ADO non risponde*'
    }

    It 'Get-IstantaneaCard passa la Voce: Funzionalita.Ramo e quello trovato' {
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        Mock Get-OurReviews { @() }
        $i = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview' 7) $script:RepoEntry @{} @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        $i.FeatureGroup.Branch | Should -Be 'feature/f7-una-funzionalita'
    }
}

Describe 'Get-IstantaneaCard: la funzionalita' {
    BeforeEach {
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        Mock Get-OurReviews { @() }
    }

    It 'mette Funzionalita nell istantanea: la funzionalita per una card della Feature, null per una isolata' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $ctx = script:New-Context
        $i = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview' 7) $null @{} @{} (Join-Path $TestDrive 'stato.json') $ctx
        $i.FeatureGroup.Closing | Should -Be 22
        $j = Get-CardSnapshot $script:Cfg (script:New-CardEntry 30) $null @{} @{} (Join-Path $TestDrive 'stato.json') $ctx
        $j.ContainsKey('FeatureGroup') | Should -BeTrue
        $j.FeatureGroup | Should -BeNullOrEmpty
    }

    It 'il contesto del giro e la cache: due card della stessa Feature attraverso Get-IstantaneaCard, due chiamate in totale' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $ctx = script:New-Context
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview' 7) $null @{} @{} (Join-Path $TestDrive 'stato.json') $ctx
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 21 'inReview' 7) $null @{} @{} (Join-Path $TestDrive 'stato.json') $ctx
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 1 -Exactly
    }

    It 'una lettura che fallisce non fa cadere l istantanea: Funzionalita porta l errore' {
        script:Set-World @{} @{}
        Mock Get-AdoFeature { throw 'rete giu' }
        $i = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview' 7) $null @{} @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        $i.FeatureGroup.Error | Should -BeLike '*rete giu*'
        $i.Card.Id | Should -Be 20
    }

    It 'Get-RigaCoda passa a Get-IstantaneaCard il contesto del giro' {
        $global:FxCtx = script:New-Context
        Mock Get-CardSnapshot { $null }
        $null = Get-QueueLine $script:Cfg (script:New-CardEntry 20) $null @{} @{} (Join-Path $TestDrive 'stato.json') $global:FxCtx
        Should -Invoke Get-CardSnapshot -Times 1 -Exactly -ParameterFilter { [object]::ReferenceEquals($Ctx, $global:FxCtx) }
    }
}

Describe 'Get-PredecessoriCard: il padre del predecessore' {
    It 'porta PadreId del predecessore (nullo senza padre) e i tag come elenco' {
        Mock Get-AdoCardPredecessors { @(
            [pscustomobject]@{ Id = 30; State = 'In review'; Tag = @('agents'); ParentId = 7 }
            [pscustomobject]@{ Id = 31; State = 'Closed'; Tag = @(); ParentId = $null }) }
        $p = @(Get-CardPredecessors ([pscustomobject]@{ Id = 42 }) @{})
        $p[0].ParentId | Should -Be 7
        $p[1].ParentId | Should -BeNullOrEmpty
        @($p[0].Tag) | Should -Be @('agents')
        @($p[1].Tag).Count | Should -Be 0
    }
}

Describe 'Get-FunzionalitaCard: lo stato della card di chiusura (D52, gruppo 3)' {
    It 'porta StatoChiusura, il nome ADO dello stato della chiusura, senza chiamate in piu' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $f.ClosingState | Should -Be $script:States.draft
        Should -Invoke Get-AdoFeature -Times 1 -Exactly
        Should -Invoke Get-AdoFeatureChildren -Times 1 -Exactly
    }
}

Describe 'Get-IstantaneaCard: la PR verso la destinazione e In feature branch (D52, gruppo 3)' {
    BeforeEach {
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        Mock Get-OurReviews { @() }
        Mock Get-AdoTaskChildren { @() }
        Mock Get-AdoPr { $null }
        script:Set-World @{} @{}
        $script:RepoEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P' }
    }

    It 'legge la PR con la destinazione salvata nello stato della card' {
        $sc = @{ branch = 'feature/20-x'; destination = 'feature/f7-la-funzione' }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/20-x' -and $Destination -eq 'feature/f7-la-funzione' }
    }

    It 'senza destinazione salvata (card isolata, stato di prima) la PR si cerca verso develop' {
        $sc = @{ branch = 'feature/20-x' }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $Destination -eq 'develop' }
    }

    It 'In feature branch la PR si cerca anche fra le completate (e quella che ha portato la card li)' {
        $sc = @{ branch = 'feature/20-x'; destination = 'feature/f7-la-funzione' }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inFeatureBranch') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $AlsoCompleted -and $Destination -eq 'feature/f7-la-funzione' }
    }

    It 'In review la PR si cerca solo fra le attive' {
        $sc = @{ branch = 'feature/20-x' }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inReview') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { -not $AlsoCompleted }
    }

    It 'In feature branch i task si leggono solo finche c e il worktree, come negli altri stati' {
        $sc = @{ branch = 'feature/20-x'; folder = 'C:/wt/card-20'; prId = 9 }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inFeatureBranch') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoTaskChildren -Times 1 -Exactly
    }

    It 'In feature branch senza il worktree i task non si leggono' {
        $sc = @{ branch = $null; folder = $null; prId = 9 }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'inFeatureBranch') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoTaskChildren -Times 0 -Exactly
    }

    It 'In Ready to release senza worktree i task non si leggono, come prima' {
        $sc = @{ branch = $null; folder = $null; prId = 9 }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'readyToRelease') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoTaskChildren -Times 0 -Exactly
    }
}

Describe 'Get-FunzionalitaCard: l interruttore activeFeatureGroups (D52)' {
    It 'con l interruttore spento da null e non legge niente: una chiusura taggata a mano in ADO non accende niente' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $script:Cfg.Limits.activeFeatureGroups = $false
        try {
            Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context) | Should -BeNullOrEmpty
            Should -Invoke Get-AdoFeature -Times 0 -Exactly
            Should -Invoke Get-AdoFeatureChildren -Times 0 -Exactly
        }
        finally { $script:Cfg.Limits.activeFeatureGroups = $true }
    }
}

Describe 'Get-IstantaneaCard: la card di chiusura (D52, gruppo 4)' {
    BeforeEach {
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        Mock Get-OurReviews { @() }
        Mock Get-AdoTaskChildren { @() }
        # nessun predecessore: senza questo mock il test chiamava Azure DevOps con il PAT della macchina che lo lancia
        Mock Get-AdoCardPredecessors { @() }
        Mock Get-AdoPr { $null }
        Mock Get-AdoCardBranch { 'feature/f7-una-funzionalita' }
        Mock Get-AdoBuildErrors { "Passo 'Run tests' fallito.`nFailed A.Test_due" }
        Mock Get-AdoRun { [pscustomobject]@{ State = 'completed'; Outcome = 'failed'; Url = 'https://ado/9'; SourceVersion = 'c1' } }
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $script:RepoEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P' }
        $script:ClosingSc = { @{ branch = 'feature/f7-una-funzionalita'; destination = 'develop'; folder = $null } }
        $script:Snap = { param($Id, $Key, $Sc) Get-CardSnapshot $script:Cfg (script:New-CardEntry $Id $Key 7) $script:RepoEntry $Sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context) }
    }

    It 'in Ready to develop con il ramo salvato legge la PR verso develop: la chiusura la apre da li, e ci segue la validazione' {
        $null = & $script:Snap 22 'readyToDevelop' (& $script:ClosingSc)
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $Branch -eq 'feature/f7-una-funzionalita' -and $Destination -eq 'develop' }
    }

    It 'una card della funzionalita (non la chiusura) in Ready to develop non legge nessuna PR, come prima' {
        $null = & $script:Snap 20 'readyToDevelop' @{ branch = 'feature/20-x'; destination = 'feature/f7-una-funzionalita' }
        Should -Invoke Get-AdoPr -Times 0 -Exactly
    }

    It 'PR rossa: ErroriBuild sono gli errori della build della PR' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $i = & $script:Snap 22 'readyToDevelop' (& $script:ClosingSc)
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $Project -eq 'P' -and $BuildId -eq 58 }
        $i.BuildErrors | Should -BeLike '*Failed A.Test_due*'
    }

    It 'PR rossa: gli errori si chiedono con -SoloCodice (test falliti e compilazione, non l infrastruttura)' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $null = & $script:Snap 22 'readyToDevelop' (& $script:ClosingSc)
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $OnlyCode }
    }

    It 'PR rossa e log che non si legge: nel dubbio e infrastruttura, ErroriBuild nullo' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        Mock Get-AdoBuildErrors { throw 'timeline non disponibile' }
        (& $script:Snap 22 'readyToDevelop' (& $script:ClosingSc)).BuildErrors | Should -BeNullOrEmpty
    }

    It 'D52, gruppo 5: Ready to merge con la PR rossa (dopo un rilancio di scadute): gli errori della build della PR, come in Ready to develop' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $i = & $script:Snap 22 'readyToMerge' (& $script:ClosingSc)
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $Project -eq 'P' -and $BuildId -eq 58 -and $OnlyCode }
        $i.BuildErrors | Should -BeLike '*Failed A.Test_due*'
    }

    It 'D52, gruppo 5: Ready to merge con la PR verde o in conflitto: nessuna lettura degli errori' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $null = & $script:Snap 22 'readyToMerge' (& $script:ClosingSc)
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $null = & $script:Snap 22 'readyToMerge' (& $script:ClosingSc)
        Should -Invoke Get-AdoBuildErrors -Times 0 -Exactly
    }

    It 'gli errori si leggono una volta per build: dal giro dopo vengono dallo stato della card, con la stessa build' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $sc = & $script:ClosingSc
        $a = & $script:Snap 22 'readyToDevelop' $sc
        $b = & $script:Snap 22 'readyToDevelop' $sc
        $c = & $script:Snap 22 'readyToDevelop' $sc
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly
        $b.BuildErrors | Should -Be $a.BuildErrors
        $c.BuildErrors | Should -BeLike '*Failed A.Test_due*'
    }

    It 'anche l assenza di errori di codice si ricorda: nessuna rilettura per una build che e solo infrastruttura' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        Mock Get-AdoBuildErrors { $null }
        $sc = & $script:ClosingSc
        $null = & $script:Snap 22 'readyToDevelop' $sc
        $null = & $script:Snap 22 'readyToDevelop' $sc
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly
    }

    It 'una build nuova (altro BuildId) si rilegge' {
        $sc = & $script:ClosingSc
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $null = & $script:Snap 22 'readyToDevelop' $sc
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 59; UrlLog = 'u'; LastCommit = 'c2' } }
        $null = & $script:Snap 22 'readyToDevelop' $sc
        Should -Invoke Get-AdoBuildErrors -Times 2 -Exactly
    }

    It 'una lettura fallita non si ricorda: si riprova al giro dopo' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        Mock Get-AdoBuildErrors { throw 'rete giu' }
        $sc = & $script:ClosingSc
        $null = & $script:Snap 22 'readyToDevelop' $sc
        $null = & $script:Snap 22 'readyToDevelop' $sc
        Should -Invoke Get-AdoBuildErrors -Times 2 -Exactly
    }

    It 'PR verde o in corso: nessuna lettura degli errori' {
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = 'u'; LastCommit = 'c1' } }
        $i = & $script:Snap 22 'readyToDevelop' (& $script:ClosingSc)
        Should -Invoke Get-AdoBuildErrors -Times 0 -Exactly
        $i.BuildErrors | Should -BeNullOrEmpty
    }

    It 'run del deploy fallito in Deploying to test: gli errori del run, letti con -SoloCodice' {
        $sc = & $script:ClosingSc; $sc.runId = 9
        $i = & $script:Snap 22 'deployingToTest' $sc
        Should -Invoke Get-AdoBuildErrors -Times 1 -Exactly -ParameterFilter { $BuildId -eq 9 -and $OnlyCode }
        $i.BuildErrors | Should -BeLike '*Run tests*'
    }

    It 'run fallito senza passi falliti: ErroriBuild nullo, e il deploy fallito di sempre' {
        Mock Get-AdoBuildErrors { $null }
        $sc = & $script:ClosingSc; $sc.runId = 9
        (& $script:Snap 22 'deployingToTest' $sc).BuildErrors | Should -BeNullOrEmpty
    }

    It 'run riuscito o in corso: nessuna lettura' {
        Mock Get-AdoRun { [pscustomobject]@{ State = 'completed'; Outcome = 'succeeded'; Url = 'u'; SourceVersion = 'c1' } }
        $sc = & $script:ClosingSc; $sc.runId = 9
        $null = & $script:Snap 22 'deployingToTest' $sc
        Mock Get-AdoRun { [pscustomobject]@{ State = 'inProgress'; Outcome = $null; Url = 'u'; SourceVersion = 'c1' } }
        $null = & $script:Snap 22 'deployingToTest' $sc
        Should -Invoke Get-AdoBuildErrors -Times 0 -Exactly
    }

    It 'una card isolata con un run fallito non costa nessuna lettura degli errori' {
        $sc = @{ branch = 'feature/30-x'; runId = 9 }
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 30 'deployingToTest') $script:RepoEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoBuildErrors -Times 0 -Exactly
    }
}

Describe 'Get-FunzionalitaCard: le figlie lette e i tipi (D52, correzioni)' {
    It 'se le figlie lette sono meno di quelle che la Feature elenca: Errore, non una funzionalita senza quella figlia' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        $global:FxParents[7].ChildrenIds = @(20, 21, 22, 23)
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        $f.Error | Should -BeLike '*figlie*'
        $f.ContainsKey('Closing') | Should -BeFalse
    }

    It 'con tutte le figlie lette la funzionalita c e' {
        script:Set-World @{ 7 = (script:New-Parent) } (& $script:WithClosing)
        (Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)).Closing | Should -Be 22
    }

    It 'le sorelle sono solo User Story e Bug: una figlia di un altro tipo non e una sorella' {
        script:Set-World @{ 7 = (script:New-Parent) } @{ 7 = @(
            (script:New-Child 20), (script:New-Child 21), [pscustomobject]@{ Id = 23; State = 'Active'; Tag = @(); Type = 'Task' },
            (script:New-Child 22 'draft' @($script:States.tagClosing, $script:States.tagAgents))) }
        $f = Get-CardFeatureGroup $script:Cfg (script:New-CardEntry 20 'inReview' 7) (script:New-Context)
        @($f.Siblings | ForEach-Object Id) | Should -Be @(20, 21)
    }
}

Describe 'Get-RigaCoda: AspettaFunzionalita (D52, correzioni)' {
    BeforeAll {
        function script:New-LineWithFeature([string]$Key, $FeatureGroup) {
            $global:FxFeatureGroup = $FeatureGroup
            Get-QueueLine $script:Cfg (script:New-CardEntry 20 $Key 7) $null @{} @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        }
        function script:New-FakeFeatureGroupEntry([bool]$IsClosing) {
            @{ Feature = [pscustomobject]@{ Id = 7; Title = 'F'; State = 'Active' }; Closing = 22; IsClosing = $IsClosing; ClosingState = 'Draft'; Siblings = @() }
        }
    }
    BeforeEach {
        Mock Get-Decision { @{ Actions = @(); Reason = $null } }
        Mock Get-ExpectedManualAction { $null }
        Mock Get-OperatorActivity { $null }
        Mock Get-CardSnapshot {
            @{ Task = @(); Pr = $null; History = @(); Predecessors = @(); FeatureGroup = $global:FxFeatureGroup }
        }
    }
    It 'una card della funzionalita In feature branch aspetta la funzionalita' {
        (script:New-LineWithFeature 'inFeatureBranch' (script:New-FakeFeatureGroupEntry $false)).WaitForFeatureGroup | Should -BeTrue
    }
    It 'la card di chiusura in <K> no: senza un motivo deve restare segnalabile come ferma' -ForEach @(
        @{ K = 'draft' }, @{ K = 'new' }, @{ K = 'readyToDevelop' }
    ) {
        (script:New-LineWithFeature $K (script:New-FakeFeatureGroupEntry $true)).WaitForFeatureGroup | Should -BeFalse
    }
    It 'una card della funzionalita fuori da In feature branch no' {
        (script:New-LineWithFeature 'inReview' (script:New-FakeFeatureGroupEntry $false)).WaitForFeatureGroup | Should -BeFalse
    }
    It 'una card isolata In feature branch no (non e della funzionalita)' {
        (script:New-LineWithFeature 'inFeatureBranch' $null).WaitForFeatureGroup | Should -BeFalse
    }
    It 'la riga porta la funzionalita per la vista e il supervisore' {
        $r = script:New-LineWithFeature 'inFeatureBranch' (script:New-FakeFeatureGroupEntry $false)
        $r.FeatureGroup.Feature | Should -Be 7
        $r.FeatureGroup.Closing | Should -Be 22
    }
}

Describe 'D59: l ambiente di collaudo nel contesto e nell istantanea' {
    BeforeAll {
        $script:AcceptanceEntry = [pscustomobject]@{ area = 'DevOps.Agents\AI\Stime'; repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P'; component = 'stime'
            acceptance = [pscustomobject]@{ compose = 'c.yaml'; ports = @('WEB'); url = [pscustomobject]@{ Web = 'WEB' } } }
        $script:EntryWithout = [pscustomobject]@{ area = 'DevOps.Agents\AI\Ordini'; repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P'; component = 'ordini'; pipelineDeploy = 5 }
        $script:AcceptanceCfg = @{ States = $script:Cfg.States; Limits = $script:Cfg.Limits; Roles = $script:Cfg.Roles; Map = [pscustomobject]@{ areas = @($script:AcceptanceEntry, $script:EntryWithout) } }
        function script:New-CardInState([int]$Id, [string]$Key, [string]$Area) {
            $c = script:New-CardEntry $Id $Key; $c.Area = $Area; $c
        }
    }

    It 'AmbientiCollaudo conta le card in uno stato di Test il cui componente ha la voce collaudo, di qualunque componente' {
        $activeSessions = @((script:New-CardInState 1 'deployingToTest' $script:AcceptanceEntry.area), (script:New-CardInState 2 'automatedTest' $script:AcceptanceEntry.area), (script:New-CardInState 3 'humanTest' $script:AcceptanceEntry.area),
            (script:New-CardInState 4 'inReview' $script:AcceptanceEntry.area), (script:New-CardInState 5 'automatedTest' $script:EntryWithout.area))
        $ctx = New-CycleContext $script:AcceptanceCfg $activeSessions 'u-ric' (Join-Path $TestDrive 'quota-inesistente.json')
        @($ctx.AcceptanceEnvironments | Sort-Object) | Should -Be @(1, 2, 3)
        @($ctx.InTestByComponent['ordini']) | Should -Be @(5)
    }
    It 'Add-CardAlContestoTest e il punto che usano anche il giro e lo smistatore: aggiunge una volta sola' {
        $ctx = New-CycleContext $script:AcceptanceCfg @() 'u-ric' (Join-Path $TestDrive 'quota-inesistente.json')
        Add-CardToTestContext $ctx $script:AcceptanceEntry 9
        Add-CardToTestContext $ctx $script:AcceptanceEntry 9
        Add-CardToTestContext $ctx $script:EntryWithout 10
        @($ctx.AcceptanceEnvironments) | Should -Be @(9)
        @($ctx.InTestByComponent['stime']) | Should -Be @(9)
        @($ctx.InTestByComponent['ordini']) | Should -Be @(10)
    }
    Context 'Get-CardSnapshot' {
        BeforeEach {
            Mock Get-AdoComments { @() }; Mock Get-AdoStateHistory { @() }; Mock Get-OurReviews { @() }; Mock Get-AdoTaskChildren { @() }
            Mock Get-AdoPr { $null }; Mock Get-AdoRun { throw 'non deve leggere un run' }
            Mock Get-AcceptanceEnvironmentOutcome { [pscustomobject]@{ State = 'completed'; Outcome = 'failed'; Log = 'C:\x.log'; Url = $null } }
            Mock Get-AdoDeployParameters { throw 'non deve leggere lo YAML' }
            $script:Sn = { param($Sc) Get-CardSnapshot $script:AcceptanceCfg (script:New-CardInState 7 'deployingToTest' $script:AcceptanceEntry.area) $script:AcceptanceEntry $Sc @{} (Join-Path $TestDrive 'stato.json') (New-CycleContext $script:AcceptanceCfg @() 'u-ric' (Join-Path $TestDrive 'q.json')) }
        }
        It 'con un ambiente salvato il Run e l esito dell ambiente (stessa forma del run), letto con pid e avvio dello stato, senza run di Azure DevOps' {
            $i = & $script:Sn @{ acceptanceProject = 'card-7'; acceptanceSlot = 1; acceptancePid = 321; acceptanceStartup = '2026-11-26T10:00:00Z'; runAfterRevision = 3 }
            $i.Run.State | Should -Be 'completed'; $i.Run.Outcome | Should -Be 'failed'; $i.Run.Log | Should -Be 'C:\x.log'
            Should -Invoke Get-AcceptanceEnvironmentOutcome -Times 1 -Exactly -ParameterFilter { $Card -eq 7 -and $ProcessId -eq 321 -and $Startup -eq '2026-11-26T10:00:00Z' }
            Should -Invoke Get-AdoRun -Times 0 -Exactly
        }
        It 'senza ambiente salvato non c e nessun run' {
            (& $script:Sn @{}).Run | Should -BeNullOrEmpty
            Should -Invoke Get-AcceptanceEnvironmentOutcome -Times 0 -Exactly
        }
        It 'per la voce collaudo non si leggono la scelta del deploy ne lo YAML' {
            (& $script:Sn @{}).Deploy | Should -BeNullOrEmpty
            Should -Invoke Get-AdoDeployParameters -Times 0 -Exactly
        }
    }
    It 'Get-RigaCoda non conta la ButtaAmbienteCollaudo fra i lavori pronti (come il mentore: non muove la card)' {
        Mock Get-CardSnapshot { @{ Card = $null } }
        Mock Get-Decision { @{ Actions = @([ordered]@{ Type = 'ButtaAmbienteCollaudo' }); Reason = $null } }
        Mock Get-ExpectedManualAction { $null }; Mock Get-OperatorActivity { $null }
        $r = Get-QueueLine $script:AcceptanceCfg (script:New-CardInState 7 'inReview' $script:AcceptanceEntry.area) $script:AcceptanceEntry @{} @{} (Join-Path $TestDrive 's.json') @{}
        $r.Actions | Should -Be 0
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }

Describe 'Get-IstantaneaCard: il deploy di develop in Test (D61)' {
    BeforeEach {
        Mock Get-AdoComments { @() }
        Mock Get-AdoStateHistory { @() }
        Mock Get-OurReviews { @() }
        Mock Get-AdoTaskChildren { @() }
        Mock Get-AdoPr { [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null; LastCommit = 's1'; CommitMerge = 'm1' } }
        Mock Get-AdoLastSuccessfulRun { [pscustomobject]@{ Id = 900; Commit = 'd9'; Url = 'https://x/900' } }
        Mock Test-AdoCommitContained { $true }
        script:Set-World @{} @{}
        $script:DeployEntry = [pscustomobject]@{ repo = 'Repo.Prova'; folder = 'C:\principale'; adoProject = 'P'; pipelineDeploy = 115 }
    }
    It 'in Ready to deploy (test) ricorda il commit di merge e dice se l ultimo deploy di develop lo contiene' {
        $sc = @{ branch = 'feature/20-x'; folder = 'C:/wt/x' }
        $i = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'readyToDeployTest') $script:DeployEntry $sc @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        $sc['commitMerge'] | Should -Be 'm1'
        $i.DeployDevelop.Content | Should -BeTrue; $i.DeployDevelop.RunId | Should -Be 900
        Should -Invoke Get-AdoPr -Times 1 -Exactly -ParameterFilter { $AlsoCompleted }
        Should -Invoke Get-AdoLastSuccessfulRun -Times 1 -Exactly -ParameterFilter { $DefinitionId -eq 115 -and $Branch -eq 'develop' }
        Should -Invoke Test-AdoCommitContained -Times 1 -Exactly -ParameterFilter { $Commit -eq 'm1' -and $In -eq 'd9' }
    }
    It 'senza pipelineDeploy, senza commit di merge o in un altro stato non legge nessun deploy' {
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'readyToDeployTest') ([pscustomobject]@{ repo = 'Repo.Prova'; adoProject = 'P' }) @{ commitMerge = 'm1' } @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        $null = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'readyToRelease') $script:DeployEntry @{ commitMerge = 'm1' } @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        Should -Invoke Get-AdoLastSuccessfulRun -Times 0 -Exactly
    }
    It 'Azure DevOps che non risponde: nessun deploy letto, la card aspetta' {
        Mock Get-AdoLastSuccessfulRun { throw 'rete giu' }
        $i = Get-CardSnapshot $script:Cfg (script:New-CardEntry 20 'readyToDeployTest') $script:DeployEntry @{ commitMerge = 'm1' } @{} (Join-Path $TestDrive 'stato.json') (script:New-Context)
        $i.DeployDevelop | Should -BeNullOrEmpty
    }
}
