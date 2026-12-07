BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Decisioni.psm1') -Force

    $script:States = Get-Content (Join-Path $PSScriptRoot '../config/stati.json') -Raw | ConvertFrom-Json
    $script:Limits = Get-Content (Join-Path $PSScriptRoot '../config/limiti.json') -Raw | ConvertFrom-Json
    # le sessioni attive che riempiono il limite configurato: i test del limite non dipendono dal suo valore
    $script:AtLimit = [int]$script:Limits.activeSessions

    function script:Name($key) { $script:States.$key }

    function script:New-Context {
        @{
            States = $script:States; Limits = $script:Limits; ActiveSessions = 0
            InDevelopmentByRepo = @{}; InTestByComponent = @{}; Titolare = 'u-titolare'
            # D60: la Feature padre delle card di prova (PadreId 1), aperta e non in pausa
            Feature = @{ '1' = @{ Rank = $null; Pause = $false; Title = 'Raggruppa' } }
        }
    }

    # Card valida con il tag agents, senza on-hold, senza sessione attiva, nello stato dato. L'ingresso nello stato e'
    # la revisione 7, fatta dal richiedente; Rev della card e' 10.
    function script:New-Snapshot([string]$Key, [string]$Da = 'inReview', [string]$Who = 'u-richiedente') {
        @{
            Card      = [pscustomobject]@{ Id = 100; Revision = 10; Type = 'User Story'; State = (script:Name $Key); Tag = @($script:States.tagAgents); ParentId = 1 }
            Comments  = @()
            History    = @([pscustomobject]@{ Revision = 7; From = (script:Name $Da); To = (script:Name $Key); Who = $Who; WhoName = 'x'; When = '2026-11-01T10:00:00Z' })
            Pr        = $null
            Run       = $null
            OwnRevisions = @()
            AreaEntry      = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime'; pipelineDeploy = 115; urlTest = 'https://test.example.invalid/stime' }
            # la scelta del deploy in Test del responsabile (D43) e i parametri deploy* che lo YAML della pipeline ha sul ramo
            Deploy    = @{ Choice = @('deployStime'); ReadAllowed = $true; Allowed = @('deployStime', 'deployDatabases') }
            CardState = [ordered]@{
                lastComment = 0; reviewCycles = 0; consecutiveFailures = 0; handledFailed = $null; onHoldFor = $null
                notices = @(); branch = 'feature/x'; folder = 'C:/wt/x'; prId = $null; runId = $null; runAfterRevision = $null
                session = $null; lastRole = $null; lastSession = @{}
            }
        }
    }

    function script:Set-State($i, [string]$Key) {
        $i.Card.State = script:Name $Key
        $i.History[0].To = script:Name $Key
    }

    function script:Set-Session($i, [string]$Role, $Outcome, [string]$Text = '', [string]$End = '2026-11-02T10:00:00Z', $Task = $null) {
        $i.CardState.lastRole = $Role
        $i.CardState.lastSession[$Role] = @{ id = "s-$Role"; end = $End; outcome = $Outcome; text = $Text; task = $Task }
    }

    # I task della card come li porta l'istantanea: id, titolo, stato. Il valore e 'aperto' (nome New di un task appena
    # creato, non e in stati.json perche il codice non lo usa), 'attivo' (taskAttivo), oppure una chiave di stati.json.
    function script:Set-Task($i, [hashtable]$Task) {
        $i.Task = @($Task.GetEnumerator() | Sort-Object Key | ForEach-Object {
            $v = $_.Value; $state = switch ($v) { 'aperto' { 'New' } 'attivo' { script:Name 'taskActive' } default { script:Name $v } }
            [pscustomobject]@{ Id = [int]$_.Key; Title = "Task $($_.Key)"; State = $state }
        })
    }

    function script:Set-Run($i, [string]$Outcome = 'succeeded', [string]$State = 'completed') {
        $i.CardState.runId = 9; $i.CardState.runAfterRevision = 7
        $i.Run = [pscustomobject]@{ State = $State; Outcome = $Outcome }
    }

    # Deploying to test per gesto di Titolare, con la revisione superata: la base dei casi 21-27. Gli altri stati di Test
    # (Automated test, Human test) si ottengono con Set-Stato: l'ingresso resta la revisione 7.
    function script:New-InTest {
        $i = script:New-Snapshot 'deployingToTest' 'inReview' -Who 'u-titolare'
        script:Set-Session $i 'dev' 'fatto' -End '2026-11-02T10:00:00Z'
        script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
        $i
    }

    # D42: segna come gia fatta la passata del responsabile per le attese che la card darebbe adesso, con la chiave che
    # Get-Decisione ne ricava: l'on-hold che ne segue e quello di sempre.
    function script:Set-PassDone($i, $c = (script:New-Context)) {
        $i.CardState.donePasses = @(@(Get-Actions -Snapshot $i -Context $c) | Where-Object { $_.Type -eq 'AvviaPassataAttesa' } | ForEach-Object { $_.Key })
    }

    # Il mentore (D46) ha i suoi test in fondo: qui si guarda il flusso della card, senza i suoi lanci.
    function script:Remove-MentorActions($Actions) { @(@($Actions) | Where-Object { $_.Type -ne 'LanciaMentore' }) }

    function script:Test-Actions($Real, $Holds) {
        $Real = @(script:Remove-MentorActions $Real)
        $Real.Count | Should -Be @($Holds).Count -Because "azioni reali: $(($Real | ForEach-Object { $_.Type }) -join ', ')"
        for ($n = 0; $n -lt @($Holds).Count; $n++) {
            foreach ($k in $Holds[$n].Keys) {
                $Real[$n][$k] | Should -Be $Holds[$n][$k] -Because "azione $n, campo $k"
            }
        }
    }
}

Describe 'Get-Azioni: tabella dei casi' {
    BeforeDiscovery {
        $script:Cases = @(
            @{ N = '1 Draft'; Mod = { param($i, $c) script:Set-State $i 'draft' }; Activity = @() }
            @{ N = '2 tag on-hold'; Mod = { param($i, $c) $i.Card.Tag += $script:States.tagOnHold }; Activity = @() }
            @{ N = '3 sessione attiva'; Mod = { param($i, $c) $i.CardState.session = @{ id = 's'; role = 'dev'; pid = 1 } }; Activity = @() }
            @{ N = '4 New'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile' })
               Mod = { param($i, $c) script:Set-State $i 'new' } }
            @{ N = '5 New, limite di sessioni'; Mod = { param($i, $c) script:Set-State $i 'new'; $c.ActiveSessions = $script:AtLimit }; Activity = @() }
            @{ N = '6 Needs clarification, commento di una persona'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile' })
               Mod = { param($i, $c) script:Set-State $i 'needsClarification'; $i.Comments = @([pscustomobject]@{ Id = 1; Author = 'Anna'; Text = 'Ecco le risposte' }) } }
            @{ N = '7 Needs clarification, commento [responsabile]'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'needsClarification'; $i.Comments = @([pscustomobject]@{ Id = 1; Author = 'Titolare'; Text = '[responsabile] Ho due domande' }) } }
            @{ N = '8 Ready to develop'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev' })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop' } }
            @{ N = '9 Ready to develop, un altro dello stesso repo in sviluppo'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; $c.InDevelopmentByRepo = @{ 'Acme.AI' = @(100, 200) } } }
            # D62: con il recinto il posto e del componente; postoSviluppoPerComponente e vero in config/limiti.json
            @{ N = '9b Ready to develop con il recinto, un altro componente dello stesso repo in sviluppo: parte'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev' })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; $i.CardState.folder = $null
                   $i.AreaEntry | Add-Member scope @('stime build-ci.yml')
                   $c.InDevelopmentByRepo = @{ 'Acme.AI/ordini' = @(200) } } }
            @{ N = '9c Ready to develop con il recinto, lo stesso componente in sviluppo: aspetta'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'
                   $i.AreaEntry | Add-Member scope @('stime build-ci.yml')
                   $c.InDevelopmentByRepo = @{ 'Acme.AI/stime' = @(200) } } }
            # i conflitti li risolve dev e li racconta sulla card; una scelta che non sa fare diventa un bivio per responsabile
            @{ N = '10c dev fatto, PR con conflitti verso develop: dev li risolve'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'conflitti' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null } } }
            @{ N = '10d dev ha gia provato a risolvere i conflitti e restano: on-hold'; Activity = @(@{ Type = 'MettiInAttesa' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                       $i.CardState.lastSession['dev']['reason'] = 'conflitti'
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null } } }
            # D49 (card 11, 20/11): il responsabile, nella passata prima dell'on-hold (D42), riporta la card In development e
            # aggiunge un task. La passata non cambia ultimoRuolo, che resta il collaudatore: la card restava ferma in silenzio.
            @{ N = '10f tornata In development dalla passata del responsabile dopo il collaudo: dev parte sulla sua decisione'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'decisione' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'collaudatore' 'bloccato' '' '2026-11-02T10:00:00Z'
                   $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-02T11:00:00Z'; outcome = 'fatto'; reason = 'attesa'; text = 'allinea il ramo'; task = $null }
                   script:Set-Task $i @{ 45 = 'aperto' } } }
            @{ N = '10g tornata In development a mano dopo il collaudo, con un task aperto: dev parte sul task'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'collaudatore' 'bloccato'
                   script:Set-Task $i @{ 45 = 'aperto' } } }
            @{ N = '10h tornata In development dopo il collaudo, senza task e senza indicazioni: on-hold con il motivo'
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'collaudatore' 'bloccato' } }
            @{ N = '10 dev fatto, PR assente'; Activity = @(@{ Type = 'ApriPr' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' } }
            @{ N = '11 dev bivio'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Attachment = 'Quale libreria?' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bivio' 'Quale libreria?' } }
            @{ N = '12 dev bloccato: prima guarda il responsabile (D40)'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Attachment = 'non posso rinominare la PR' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato' 'non posso rinominare la PR' } }
            @{ N = '12d dev di nuovo bloccato dopo la decisione su un suo blocco: decide una persona'; Direct = $true
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'
                   $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-02T09:00:00Z'; outcome = 'fatto'; reason = 'bloccato' }
                   script:Set-Session $i 'dev' 'bloccato'; $i.CardState.lastSession['dev'].reason = 'decisione' } }
            @{ N = '12f responsabile bloccato su un blocco o un bivio di dev: on-hold diretto, non resta ferma in silenzio'; Direct = $true
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'responsabile' 'bloccato' 'serve un permesso'
                   $i.CardState.lastSession['responsabile'].reason = 'bloccato' } }
            @{ N = '12e dev bloccato dopo una decisione su un bivio: guarda ancora il responsabile'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'
                   $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-02T09:00:00Z'; outcome = 'fatto'; reason = 'bivio' }
                   script:Set-Session $i 'dev' 'bloccato'; $i.CardState.lastSession['dev'].reason = 'decisione' } }
            # D38: dev partito per una rossa la giudica instabile (non si riproduce, non c'entra con la card): la validazione
            # si rilancia una volta, poi si segue la PR. Un secondo rilancio lo decide una persona.
            @{ N = '12b dev rilancia dopo una rossa: si rilancia la validazione'; Activity = @(@{ Type = 'RilanciaValidazione'; Session = 's-dev' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'rossa'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' }
                   $i.CardState.handledFailed = 55; $i.CardState.consecutiveFailures = 1 } }
            @{ N = '12c rilancio gia fatto per la sessione, validazione in corso: si aspetta'; Activity = @()
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'rossa'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 60; UrlLog = 'http://log/60' }
                   $i.CardState.handledFailed = 55; $i.CardState.retries = 1; $i.CardState.retryOf = 's-dev' } }
            @{ N = '12d rilancio gia fatto, validazione verde: va dal reviewer'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' }, @{ Type = 'LanciaSessione'; Role = 'reviewer' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'rossa'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 60; UrlLog = $null }
                   $i.CardState.handledFailed = 55; $i.CardState.retries = 1; $i.CardState.retryOf = 's-dev' } }
            @{ N = '12d2 PR verde con file fuori dal recinto: il reviewer li riceve'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' },
                   @{ Type = 'LanciaSessione'; Role = 'reviewer'; Attachment = "La PR tocca 1 file fuori dal recinto del componente stime (le glob in azure-pipelines/build-paths.json):`n- src/Altro/x.cs`n`nUn file fuori recinto e un rilievo, a meno che la card o la PR non dicano perche serve e chi ne risponde." })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 60; UrlLog = $null }
                   $i.OutsideScope = @{ File = @('src/Altro/x.cs') } } }
            @{ N = '12d3 PR verde, recinto rispettato: il reviewer parte senza allegato'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' }, @{ Type = 'LanciaSessione'; Role = 'reviewer'; Attachment = $null })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 60; UrlLog = $null }
                   $i.OutsideScope = @{ File = @() } } }
            @{ N = '12e rilancio gia fatto, rossa di nuovo: riparte dev con la rossa'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'rossa' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'rossa'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 60; UrlLog = 'http://log/60' }
                   $i.CardState.handledFailed = 55; $i.CardState.consecutiveFailures = 1; $i.CardState.retries = 1; $i.CardState.retryOf = 's-dev' } }
            @{ N = '12f secondo rilancio chiesto sulla card: on-hold'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'rossa'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 60; UrlLog = 'http://log/60' }
                   $i.CardState.handledFailed = 60; $i.CardState.retries = 1; $i.CardState.retryOf = 's-dev-prima' } }
            @{ N = '12g rilancia da una sessione che non era per una rossa: on-hold'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'rilancia'; $i.CardState.lastSession['dev'].reason = 'task'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' } } }
            @{ N = '13 rossa non gestita, consecutiveFailures 1'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Attachment = 'http://log/55' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' }
                   $i.CardState.handledFailed = 50; $i.CardState.consecutiveFailures = 1 } }
            @{ N = '13b rossa gia gestita'; Activity = @()
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' }
                   $i.CardState.handledFailed = 55; $i.CardState.consecutiveFailures = 1 } }
            @{ N = '14 rossa non gestita, consecutiveFailures 3'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 56; UrlLog = 'http://log/56' }
                   $i.CardState.handledFailed = 55; $i.CardState.consecutiveFailures = 3 } }
            @{ N = '15 validazione in corso'; Activity = @()
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 57; UrlLog = 'http://log/57' } } }
            # D47: una validazione scaduta (develop e cambiato) non e in corso: nessuno la rifarebbe. Qui serve per andare dal
            # reviewer, quindi lo smistatore la rilancia.
            @{ N = '15e validazione scaduta dopo dev: lo smistatore la rilancia'; Activity = @(@{ Type = 'RilanciaScadute' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'scaduta'; BuildId = 57; UrlLog = 'http://log/57' } } }
            # Contesto.Adesso: l'ora del giro. Una validazione in corso da troppo dopo la fine di dev (fine 2026-11-02T10:00Z)
            # e un segnale che qualcosa non va (build bloccata, esito non letto): un avviso, una volta per sessione di dev.
            @{ N = '15b validazione in corso da 90 minuti dopo la fine di dev: un avviso'
               Activity = @(@{ Type = 'Avvisa'; Who = 'titolare'; Key = 'validazioneLunga@s-dev' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'; $c.Now = '2026-11-02T11:30:00Z'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 57; UrlLog = 'http://log/57' } } }
            @{ N = '15c validazione in corso da 20 minuti: niente'; Activity = @()
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'; $c.Now = '2026-11-02T10:20:00Z'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 57; UrlLog = 'http://log/57' } } }
            @{ N = '15d validazione lunga, avviso gia mandato per questa sessione di dev: niente'; Activity = @()
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'; $c.Now = '2026-11-02T11:30:00Z'
                   $i.CardState.notices = @('validazioneLunga@s-dev')
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 57; UrlLog = 'http://log/57' } } }
            @{ N = '16 validazione verde'; Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' }, @{ Type = 'LanciaSessione'; Role = 'reviewer' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = 'http://log/58' } } }
            @{ N = '17 reviewer bloccante, reviewCycles 1'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Attachment = 'Manca il test' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'bloccante' 'Manca il test'; $i.CardState.reviewCycles = 1 } }
            @{ N = '18 reviewer bloccante, reviewCycles 2'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'bloccante' 'Manca il test'; $i.CardState.reviewCycles = 2 } }
            # revisione superata: la card passa da sola in Deploying to test, senza avviso e senza aspettare un gesto
            @{ N = '19 reviewer superata: la card passa in Deploying to test'; Activity = @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata' } }
            @{ N = '19b reviewer superata, un altra card dello stesso componente e in Test: resta In review'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'
                       $c.InTestByComponent = @{ stime = @(200) } } }
            @{ N = '19c reviewer superata, in Test c e un altro componente: passa in Deploying to test'; Activity = @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'
                       $c.InTestByComponent = @{ altro = @(200) } } }
            # niente da provare in Test (tag no-test-deploy, o componente senza deploy in Test): dalla revisione dritti a Ready to merge
            @{ N = '19d reviewer superata con il tag no-test-deploy: dritta in Ready to merge, niente deploy'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'; $i.Card.Tag += $script:States.tagNoTestDeploy } }
            @{ N = '19e reviewer superata, il componente non ha un deploy in Test: dritta in Ready to merge'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'; $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime' } } }
            @{ N = '19f reviewer superata con no-test-deploy: il posto in Test occupato da un altra card non conta'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'; $i.Card.Tag += $script:States.tagNoTestDeploy
                       $c.InTestByComponent = @{ stime = @(200) } } }
            @{ N = '20 reviewer superata ma dev ha rimesso mano al codice dopo: niente'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'
                       script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z' } }
            @{ N = '21 Deploying to test entrata dallo smistatore o da chiunque, nessun run'; Activity = @(@{ Type = 'AccodaDeployTest'; Revision = 7 })   # Rev: la revisione d'ingresso in Deploying to test, che diventa runDopoRev
               Mod = { param($i, $c) } }
            @{ N = '21 bis Deploying to test con il tag no-test-deploy messo dopo: niente deploy, passa in Ready to merge'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) $i.Card.Tag += $script:States.tagNoTestDeploy } }
            @{ N = '22 Deploying to test spostata da un altro utente: si accoda lo stesso il deploy'; Activity = @(@{ Type = 'AccodaDeployTest'; Revision = 7 })
               Mod = { param($i, $c) $i.History[0].Who = 'u-altro' } }
            @{ N = '23 Deploying to test, revisione non superata: stato precedente'; Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' })
               Mod = { param($i, $c) $i.History[0].From = (script:Name 'inDevelopment'); script:Set-Session $i 'reviewer' 'bloccante' } }
            @{ N = '24 Deploying to test, un altro dello stesso componente in test'; Activity = @(@{ Type = 'RiportaIndietro'; State = 'inReview' })
               Mod = { param($i, $c) $c.InTestByComponent = @{ stime = @(100, 200) } } }
            # a deploy riuscito la card va dal collaudatore (Automated test) o, con human-test, dalla persona (Human test)
            @{ N = '25 deploy riuscito: la card passa in Automated test'; Activity = @(@{ Type = 'SpostaCard'; State = 'automatedTest' })
               Mod = { param($i, $c) script:Set-Run $i } }
            @{ N = '25 bis deploy riuscito con il tag human-test: la card passa in Human test'; Activity = @(@{ Type = 'SpostaCard'; State = 'humanTest' })
               Mod = { param($i, $c) script:Set-Run $i; $i.Card.Tag += $script:States.tagHumanTest } }
            @{ N = '25 bis a deploy in corso si aspetta'; Activity = @()
               Mod = { param($i, $c) script:Set-Run $i 'succeeded' 'inProgress' } }
            @{ N = '25 bis b deploy riuscito dopo un ingresso piu recente del run: il run non vale, si riaccoda'; Activity = @(@{ Type = 'AccodaDeployTest'; Revision = 7 })
               Mod = { param($i, $c) script:Set-Run $i; $i.CardState.runAfterRevision = 5 } }
            # in Automated test prova un modello (spec, sezione 20)
            @{ N = '25 ter0 Automated test, nessun collaudo: parte il collaudatore, con l indirizzo dell ambiente di Test'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo'; Attachment = 'Ambiente di Test: https://test.example.invalid/stime' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest' } }
            @{ N = '25 ter collaudo superato: la card passa in Ready to merge'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'superata' 'Tutti i criteri verificati' -End '2026-11-04T10:00:00Z' } }
            @{ N = '25 quater collaudo respinto: il resoconto va a responsabile'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'collaudoRespinto'; Attachment = 'Il criterio 2 non e rispettato' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'respinta' 'Il criterio 2 non e rispettato' -End '2026-11-04T10:00:00Z' } }
            @{ N = '25 quinquies collaudo respinto per la terza volta: on-hold per limite'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'respinta' 'ancora' -End '2026-11-04T10:00:00Z'; $i.CardState.acceptanceCycles = 2 } }
            @{ N = '25 sexies collaudatore bloccato (ambiente giu, credenziali mancanti): on-hold, con un motivo corto'
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione'; Reason = 'il collaudatore non riesce a provare: il suo resoconto e nel commento sulla card' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'bloccato' 'Login rifiutato' -End '2026-11-04T10:00:00Z' } }
            @{ N = '25 septies responsabile ha letto il collaudo respinto ma la card e ancora In Automated test: on-hold'; Direct = $true; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'respinta' 'x' -End '2026-11-04T10:00:00Z'
                       script:Set-Session $i 'responsabile' 'fatto' 'ho creato i task' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'collaudoRespinto' } }
            # in Human test, dopo una verifica di responsabile su un commento, si aspetta la persona
            @{ N = '25 octies responsabile ha risposto a un commento e lascia la card In Human test: niente'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@7')
                       script:Set-Session $i 'responsabile' 'fatto' 'ho chiesto' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'verificaInTest' } }
            # un esito fuori dalla lista non lascia la card ferma in silenzio
            @{ N = '25 nonies collaudatore con un esito sconosciuto: on-hold con il motivo'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'superato' 'x' -End '2026-11-04T10:00:00Z' } }
            # Human test: l'avviso al richiedente va dato una volta per ingresso, con la revisione d'ingresso nella chiave
            @{ N = '25 decies Human test all ingresso: avviso al richiedente, anche senza il tag human-test'; Activity = @(@{ Type = 'Avvisa'; Who = 'richiedente'; Key = 'testPronto@7' })
               Mod = { param($i, $c) script:Set-State $i 'humanTest' } }
            @{ N = '25 decies bis Human test con l avviso gia dato per questo ingresso: niente'; Activity = @()
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@7') } }
            @{ N = '25 decies ter Human test con l avviso di un ingresso precedente: si avvisa di nuovo'; Activity = @(@{ Type = 'Avvisa'; Key = 'testPronto@7' })
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@3') } }
            # l'esito di un collaudo vale solo per l'ingresso in Automated test in cui e stato fatto
            @{ N = '25 undecies esito di un collaudo di prima del ritorno In Automated test: si rifa il collaudo'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'superata' 'x' -End '2026-10-30T10:00:00Z'
                       $i.CardState.lastSession['collaudatore']['start'] = '2026-10-30T09:00:00Z' } }
            # senza urlTest nella mappa il collaudatore non va a cercarlo nei file di configurazione
            @{ N = '25 duodecies la mappa non ha urlTest: il collaudatore si ferma, non lo cerca nei file del repo'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime'; pipelineDeploy = 115 } } }
            # togliere l'on-hold per limite azzera anche i collaudi respinti
            @{ N = '25 terdecies on-hold per troppi collaudi tolto: contatori azzerati, il resoconto va a responsabile'
               Activity = @(@{ Type = 'AzzeraContatori' }, @{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'collaudoRespinto' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'respinta' 'no' -End '2026-11-04T10:00:00Z'
                       $i.CardState.acceptanceCycles = 2; $i.CardState.onHoldFor = 'limite' } }
            # un commento di una persona in Automated test conta piu dell'esito del collaudo: prima responsabile
            @{ N = '25 vicies Automated test con un commento di persona non letto e nessun collaudo: parte responsabile'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'commentoInCollaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; $i.Comments = @([pscustomobject]@{ Id = 4; Author = 'Anna'; Text = 'Manca la colonna Totale' }) } }
            @{ N = '25 vicies bis Automated test, collaudo superato e un commento non letto: prima responsabile, non Ready to merge'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'commentoInCollaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'superata' 'ok' -End '2026-11-04T10:00:00Z'
                       $i.Comments = @([pscustomobject]@{ Id = 4; Author = 'Anna'; Text = 'Controlla anche il totale' }) } }
            @{ N = '25 vicies ter responsabile ha letto il commento e non ha trovato niente: vale il collaudo superato'
               Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'superata' 'ok' -End '2026-11-04T10:00:00Z'
                       script:Set-Session $i 'responsabile' 'fatto' 'nessun difetto' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'commentoInCollaudo' } }
            @{ N = '25 vicies quater responsabile ha letto il commento e non ha trovato niente: un collaudo respinto va a responsabile con collaudoRespinto'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'collaudoRespinto'; Attachment = 'Il criterio 2 no' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'respinta' 'Il criterio 2 no' -End '2026-11-04T10:00:00Z'
                       script:Set-Session $i 'responsabile' 'fatto' 'nessun difetto' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'commentoInCollaudo' } }
            @{ N = '25 vicies quinquies responsabile ha risposto a un commento prima del collaudo: parte il collaudatore, non resta ferma'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'
                       script:Set-Session $i 'responsabile' 'fatto' 'risposto' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'commentoInCollaudo' } }
            @{ N = '25 vicies sexies card portata a mano da Human test ad Automated test dopo verificaInTest: parte il collaudatore, non resta ferma'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'
                       script:Set-Session $i 'responsabile' 'fatto' 'ho chiesto' -End '2026-11-04T11:00:00Z'
                       $i.CardState.lastSession['responsabile']['reason'] = 'verificaInTest' } }
            # tornata In review per una revisione non piu superata, con la PR verde: riparte reviewer
            @{ N = 'R1 In review dopo il ritorno da Automated test: dev ha finito dopo la revisione e la PR e verde, riparte reviewer'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'reviewer'; Reason = 'verde' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
                       script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z'
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            # in tutti e tre gli stati: task aggiunto, revisione non piu superata, no-test-deploy
            @{ N = '25 quaterdecies Automated test con un task aggiunto: torna In development'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; script:Set-Task $i @{ 63 = 'aperto' } } }
            @{ N = '25 quindecies Human test con un task aggiunto: torna In development'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; script:Set-Task $i @{ 63 = 'aperto' } } }
            @{ N = '25 sedecies Deploying to test con un task aggiunto: torna In development'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c) script:Set-Task $i @{ 63 = 'aperto' } } }
            @{ N = '25 septdecies Automated test, revisione non piu superata: torna In review, non in Deploying to test'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inReview' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; $i.History[0].From = (script:Name 'deployingToTest'); script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z' } }
            @{ N = '25 duodevicies Human test, revisione non piu superata: torna In review'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inReview' })
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; $i.History[0].From = (script:Name 'deployingToTest'); script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z' } }
            @{ N = '25 undevicies Automated test con no-test-deploy messo dopo: passa in Ready to merge'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
               Mod = { param($i, $c) script:Set-State $i 'automatedTest'; $i.Card.Tag += $script:States.tagNoTestDeploy } }
            @{ N = '26 run fallito'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'deploy' })
               Mod = { param($i, $c) script:Set-Run $i 'failed' } }
            # togliere l'on-hold dopo un deploy fallito rilancia il deploy: rileggere lo stesso run fallito rimetterebbe l'on-hold
            @{ N = '26 bis on-hold per deploy fallito tolto: si dimentica il run e si riaccoda il deploy'
               Activity = @(@{ Type = 'AzzeraContatori' }, @{ Type = 'AzzeraDeploy' }, @{ Type = 'AccodaDeployTest'; Revision = 7 })
               Mod = { param($i, $c) script:Set-Run $i 'failed'; $i.CardState.onHoldFor = 'deploy' } }
            # le card messe in on-hold prima di questa regola hanno inAttesaPer = limite: vale lo stesso, conta il run fallito
            @{ N = '26 ter on-hold per limite tolto con il run fallito: si riaccoda il deploy'
               Activity = @(@{ Type = 'AzzeraContatori' }, @{ Type = 'AzzeraDeploy' }, @{ Type = 'AccodaDeployTest'; Revision = 7 })
               Mod = { param($i, $c) script:Set-Run $i 'failed'; $i.CardState.onHoldFor = 'limite' } }
            @{ N = '27 Human test, commento di una persona: verifica del responsabile'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'verificaInTest' })
               Mod = { param($i, $c) script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@7'); $i.Comments = @([pscustomobject]@{ Id = 4; Author = 'Anna'; Text = 'Confermo, funziona' }) } }
            # Card 23: la card passava in Ready to release insieme alla richiesta di completamento, e la PR restava aperta
            # per un conflitto. Ora si chiede il completamento e si sposta la card solo quando la PR risulta completata.
            @{ N = '28 Ready to merge, PR aperta: si chiede il completamento, la card resta qui'
               Activity = @(@{ Type = 'CompletaPr'; Revision = 7 })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = '28b Ready to merge, PR completata: la card passa in Ready to deploy (test) (D61)'
               Activity = @(@{ Type = 'SpostaCard'; State = 'readyToDeployTest' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null } } }
            @{ N = '28c Ready to merge, completamento gia chiesto e la PR e ancora aperta: on-hold con il motivo'
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null }
                       $i.CardState.completePr = '3@7' } }
            @{ N = '28d Ready to merge, completamento chiesto in un ingresso precedente: si richiede'
               Activity = @(@{ Type = 'CompletaPr'; Revision = 7 })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null }
                       $i.CardState.completePr = '3@2' } }
            @{ N = '28e Ready to merge, PR in conflitto con develop: torna In development e dev allinea il ramo'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'conflitti' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null } } }
            # D47: al merge le validazioni scadute si rilanciano e si aspetta il verde; prima (collaudo, Test) no, perche
            # develop cambia ancora e scadrebbero di nuovo.
            @{ N = '28f Ready to merge, validazione scaduta: si rilancia, niente completamento'
               Activity = @(@{ Type = 'RilanciaScadute' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'scaduta'; BuildId = 58; UrlLog = $null } } }
            @{ N = '28g Ready to merge, validazione in corso: si aspetta, niente completamento'; Activity = @()
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 58; UrlLog = $null } } }
            @{ N = '29 Ready to merge spostata a mano da un altro utente (salta il Test), PR aperta: stessa cosa'
               Activity = @(@{ Type = 'CompletaPr' })
               Mod = { param($i, $c) $i.History[0].Who = 'u-altro'
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = '30 Ready to release, PR completata, worktree presente'; Activity = @(@{ Type = 'RimuoviWorktree' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = '30b Ready to release, PR ancora aperta: nessun CompletaPr, si aspetta'; Activity = @()
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = '30c Ready to release, PR completata e worktree gia tolto: niente'; Activity = @()
               Mod = { param($i, $c) $i.CardState.folder = $null
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = '31 ultima sessione finita senza riga ESITO'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' $null } }
            @{ N = '32 New, responsabile finito e card ancora in New'; Direct = $true; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c) script:Set-State $i 'new'; script:Set-Session $i 'responsabile' 'fatto' -End '2026-11-01T10:05:00Z' } }
            @{ N = '33 In development, ultima sessione di responsabile fatto'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Attachment = '[responsabile] Decisione: usa la libreria A' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'responsabile' 'fatto' 'testo di sessione'
                   $i.Comments = @([pscustomobject]@{ Id = 9; Author = 'Titolare'; Text = '[responsabile] Decisione: usa la libreria A' }) } }
            @{ N = '34 on-hold tolto, onHoldFor sessione'; Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Resume = $true })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione' } }
            @{ N = '35 on-hold tolto, onHoldFor limite: contatori azzerati, poi le azioni normali'
               Activity = @(@{ Type = 'AzzeraContatori' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Attachment = 'http://log/56' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 56; UrlLog = 'http://log/56' }
                   $i.CardState.handledFailed = 55; $i.CardState.consecutiveFailures = 3; $i.CardState.onHoldFor = 'limite' } }
            @{ N = '36 Ready to merge, nessuna PR sul ramo: on-hold'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) $i.Pr = $null } }
            @{ N = '37 Ready to merge, PR abbandonata: on-hold'; Activity = @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
               Mod = { param($i, $c) $i.Pr = [pscustomobject]@{ Id = 3; State = 'abandoned'; Validation = 'assente'; BuildId = $null; UrlLog = $null } } }
            @{ N = '37b Ready to merge con un task aperto: torna In development, dev sul task'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto' })
               Mod = { param($i, $c) script:Set-Task $i @{ 63 = 'aperto' }
                       $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
        )
        $script:HoldCases = @($script:Cases | Where-Object { -not $_.Direct -and @($_.Activity | Where-Object { $_.Type -eq 'MettiInAttesa' }).Count -gt 0 })
    }

    # D42: i casi che finiscono in MettiInAttesa si provano due volte. Qui la passata del responsabile e gia stata fatta:
    # l'on-hold e quello di sempre. Sotto, la prima volta. I casi Diretta partono senza passata fatta: vanno dritti
    # alla persona per una ragione loro, che il test fissa.
    It 'caso <N>' -ForEach $script:Cases {
        $i = script:New-Snapshot 'inDevelopment'
        if ($N -match '^(2[1-7]) ') { $i = script:New-InTest }
        elseif ($N -match '^(28|29|36|37)') { $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare' }
        elseif ($N -match '^30') { $i = script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare' }
        $c = script:New-Context
        & $Mod $i $c
        if (-not $Direct -and @($Activity | Where-Object { $_.Type -eq 'MettiInAttesa' }).Count -gt 0) { script:Set-PassDone $i $c }
        script:Test-Actions @(Get-Actions -Snapshot $i -Context $c) $Activity
    }

    It 'caso <N>: la prima volta passa dal responsabile' -ForEach $script:HoldCases {
        $i = script:New-Snapshot 'inDevelopment'
        if ($N -match '^(2[1-7]) ') { $i = script:New-InTest }
        elseif ($N -match '^(28|29|36|37)') { $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare' }
        elseif ($N -match '^30') { $i = script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare' }
        $c = script:New-Context
        & $Mod $i $c
        $activity = @($Activity | Where-Object { $_.Type -eq 'MettiInAttesa' })[0]
        $r = @(Get-Actions -Snapshot $i -Context $c)
        @($r | Where-Object { $_.Type -eq 'MettiInAttesa' }).Count | Should -Be 0
        $launch = @($r | Where-Object { $_.Type -eq 'AvviaPassataAttesa' })
        $launch.Count | Should -Be 1
        "$($launch[0].Target)" | Should -Be "$($activity.Target)"
        $launch[0].Key | Should -Not -BeNullOrEmpty
        $launchAction = @($r | Where-Object { $_.Type -eq 'LanciaSessione' })
        $launchAction.Count | Should -Be 1
        $launchAction[0].Role | Should -Be 'responsabile'
        $launchAction[0].Reason | Should -Be 'attesa'
        $launchAction[0].Attachment | Should -Match ([regex]::Escape($launch[0].Reason))
        $r.IndexOf($launch[0]) | Should -BeLessThan $r.IndexOf($launchAction[0])
    }
}

Describe 'Get-Azioni: oltre la tabella' {
    It 'un run che vale non viene tolto da un altro della stessa componente arrivato dopo' {
        $i = script:New-InTest; script:Set-Run $i 'succeeded' 'inProgress'
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 200) }
        @(Get-Actions -Snapshot $i -Context $c).Count | Should -Be 0
    }
    It 'un run di una revisione precedente non vale: si accoda di nuovo' {
        $i = script:New-InTest; script:Set-Run $i; $i.CardState.runAfterRevision = 3
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('AccodaDeployTest')
    }
    It 'Deploying to test entrata dallo smistatore (revisione in RevNostre): si accoda il deploy, non si riporta indietro' {
        $i = script:New-InTest; $i.OwnRevisions = @(7)
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $r.Count | Should -Be 1
        $r[0].Type | Should -Be 'AccodaDeployTest'
    }
    It 'la revisione superata decade se dev rimette mano al codice' {
        $i = script:New-InTest; script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $r[0].Type | Should -Be 'RiportaIndietro'
    }
    It 'al limite di sessioni il caso 35 non parte e non azzera niente' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 56; UrlLog = 'u' }
        $i.CardState.consecutiveFailures = 3; $i.CardState.onHoldFor = 'limite'
        $c = script:New-Context; $c.ActiveSessions = $script:AtLimit
        @(Get-Actions -Snapshot $i -Context $c).Count | Should -Be 0
    }
    It 'la definizione dei tre stati di Test e una sola, in Comune' {
        @(Get-StatesInTest) | Should -Be @('deployingToTest', 'automatedTest', 'humanTest')
    }
    It 'e pura: non modifica lo StatoCard dell istantanea' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.CardState.consecutiveFailures = 3; $i.CardState.onHoldFor = 'limite'
        $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 56; UrlLog = 'u' }
        $null = Get-Actions -Snapshot $i -Context (script:New-Context)
        $i.CardState.consecutiveFailures | Should -Be 3
        $i.CardState.onHoldFor | Should -Be 'limite'
    }
    It 'senza il tag agents non fa nulla, in nessuno stato' {
        foreach ($k in 'new', 'readyToDevelop', 'inDevelopment', 'deployingToTest', 'automatedTest', 'humanTest') {
            $i = script:New-Snapshot $k; $i.Card.Tag = @()
            @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
        }
    }
    It 'un commento con involucro html e menzione davanti a [dev] non e di una persona' {
        $i = script:New-Snapshot 'needsClarification'
        $i.Comments = @([pscustomobject]@{ Id = 1; Author = 'x'; Text = '<div><a href="#" data-vss-mention="version:2.0,abc">@</a> [dev] fatto</div>' })
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }
    It 'il modulo esporta Get-Azioni, i predecessori in attesa la definizione di commento di una persona e quando leggere il deploy' {
        @((Get-Module Decisioni).ExportedFunctions.Keys | Sort-Object) | Should -Be (@('Format-OperatorQuestion', 'Format-QueueReason', 'Get-ReleasedHold', 'Get-OperatorActivity', 'Get-Actions', 'Get-QuotaBlock', 'Get-CounterFields', 'Get-Decision', 'Get-PriorityStop', 'Get-ExpectedManualAction', 'Get-FeatureMap', 'Get-CardOrder', 'Get-FeatureOrder', 'Get-QuotaThresholdOverride', 'Get-PredecessorsOnHold', 'Get-ReorderRank', 'Get-QuotaSummary', 'Get-FreeAcceptanceSlot', 'Get-Effective5HourThreshold', 'Get-EffectiveQuotaThreshold', 'Get-PrTitle', 'Get-LastRoleComment', 'Test-CardPaused', 'Test-PersonComment', 'Test-DeployToRead', 'Test-OnHoldForLimit', 'Test-MergedPredecessor') | Sort-Object)
    }
}

Describe 'Get-AttivitaOperatore: cosa aspetta da una persona una card che nessun agente prendera' {
    BeforeAll {
        function script:Activity($i, $c = $null) {
            if ($null -eq $c) { $c = script:New-Context }
            Get-OperatorActivity -Snapshot $i -Context $c -Decision (Get-Decision -Snapshot $i -Context $c)
        }
    }
    It 'on-hold: sblocca, con il testo del motivo, e ferma il flusso' {
        $i = script:New-Snapshot 'inDevelopment'; $i.Card.Tag = @($script:States.tagAgents, $script:States.tagOnHold); $i.CardState.onHoldFor = 'limite'
        $r = script:Activity $i
        $r.Activity | Should -Be 'sblocca'; $r.Stops | Should -BeTrue
        $r.Text | Should -Be 'in on-hold, togliendo il tag i contatori ripartono da zero'
    }
    It 'Human test con l avviso dato: prova, e ferma il flusso' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'; script:Set-Run $i; $i.Card.Tag += $script:States.tagHumanTest; $i.CardState.notices = @('testPronto@7')
        $r = script:Activity $i
        $r.Activity | Should -Be 'prova'; $r.Stops | Should -BeTrue
    }
    It 'Human test, avviso dato e un commento di persona: va al responsabile, non e una prova' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'; script:Set-Run $i; $i.Card.Tag += $script:States.tagHumanTest; $i.CardState.notices = @('testPronto@7')
        $i.Comments = @([pscustomobject]@{ Id = 9; Author = 'Titolare'; Text = 'provata, ok' })
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        $d.Actions[0].Role | Should -Be 'responsabile'
        script:Activity $i | Should -BeNullOrEmpty
    }
    It 'Human test con un task aggiunto: va a dev, non e una prova' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'; script:Set-Run $i; $i.Card.Tag += $script:States.tagHumanTest; $i.CardState.notices = @('testPronto@7')
        script:Set-Task $i @{ 61 = 'aperto' }
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' })[0].Role | Should -Be 'dev'
        script:Activity $i | Should -BeNullOrEmpty
    }
    It 'Da chiarire senza commenti di persona: rispondi; con un commento il responsabile parte e non e piu un tuo gesto' {
        $i = script:New-Snapshot 'needsClarification'
        $r = script:Activity $i
        $r.Activity | Should -Be 'rispondi'; $r.Stops | Should -BeTrue
        $i.Comments = @([pscustomobject]@{ Id = 9; Author = 'Titolare'; Text = 'ecco la risposta' })
        script:Activity $i | Should -BeNullOrEmpty
    }
    It 'Ready to release: rilascia, che non ferma nessuno' {
        $i = script:New-Snapshot 'readyToRelease'; $i.CardState.prId = 5
        $r = script:Activity $i
        $r.Activity | Should -Be 'rilascia'; $r.Stops | Should -BeFalse
    }
    It 'D61: Ready to deploy (test): aspetta il deploy di develop, che non ferma nessuno' {
        $i = script:New-Snapshot 'readyToDeployTest'; $i.CardState.prId = 5
        $r = script:Activity $i
        $r.Activity | Should -Be 'deployTest'; $r.Stops | Should -BeFalse
    }
    It 'D61: Ready to deploy (test) senza deploy in Test (nessuna pipeline): nessuna attivita, passa da sola' {
        $i = script:New-Snapshot 'readyToDeployTest'; $i.CardState.prId = 5; $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime' }
        script:Activity $i | Should -BeNullOrEmpty
    }
    It 'Ready to release con un task aggiunto: torna a dev, non e un rilascio' {
        $i = script:New-Snapshot 'readyToRelease'; $i.CardState.prId = 5; script:Set-Task $i @{ 61 = 'aperto' }
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' })[0].Role | Should -Be 'dev'
        script:Activity $i | Should -BeNullOrEmpty
    }
    It 'il limite di sessioni lascia la card all agente: nessuna attivita' {
        $c = script:New-Context; $c.Limits = $script:Limits.PSObject.Copy(); $c.Limits.activeSessions = 1; $c.ActiveSessions = 1; $c.WithSession = @(7)
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        $d.Reason.Type | Should -Be 'limiteSessioni'
        script:Activity (script:New-Snapshot 'new') $c | Should -BeNullOrEmpty
    }
    It 'una card senza il tag agents non aspetta niente da te' {
        $i = script:New-Snapshot 'readyToRelease'; $i.Card.Tag = @()
        script:Activity $i | Should -BeNullOrEmpty
    }
}

Describe 'Get-LastRoleComment' {
    It 'da l ultimo commento firmato dal ruolo come testo semplice, senza menzione ne html' {
        $c = @(
            [pscustomobject]@{ Id = 1; Text = '<div><a href="#" data-vss-mention="version:2.0,abc">@Titolare</a> [responsabile] Prima domanda?</div>' }
            [pscustomobject]@{ Id = 2; Text = 'una risposta di persona' }
            [pscustomobject]@{ Id = 3; Text = '<div>[responsabile] Quale  formato &amp; quale <b>lingua</b>?</div>' }
            [pscustomobject]@{ Id = 4; Text = '[dev] fatto' })
        Get-LastRoleComment $c 'responsabile' | Should -Be 'Quale formato & quale lingua?'
    }
    It 'senza commenti del ruolo da null' {
        Get-LastRoleComment @([pscustomobject]@{ Id = 1; Text = 'ciao' }) 'responsabile' | Should -BeNullOrEmpty
        Get-LastRoleComment @() 'responsabile' | Should -BeNullOrEmpty
    }
}

Describe 'Il testo del commento di responsabile e la parte di domande' {
    BeforeAll {
        # un commento come quello della card 11: le domande con le opzioni, poi un registro delle decisioni lungo
        function script:New-CardComment11([bool]$WithOptions = $true, [bool]$WithQuestions = $true) {
            $lines = [System.Collections.Generic.List[string]]::new()
            $lines.Add('[responsabile] Ho letto la card e il codice: prima di scrivere i criteri mi servono quattro risposte.')
            if ($WithQuestions) {
                $lines.Add('DOMANDE')
                foreach ($i in 1..4) {
                    $lines.Add("D$i. Domanda numero $i sul formato di export?")
                    if ($WithOptions) { $lines.Add("a) opzione A della D$i"); $lines.Add("b) opzione B della D$i") }
                }
            }
            $lines.Add('REGISTRO DELLE DECISIONI')
            foreach ($i in 1..40) { $lines.Add("Decisione ${i}: scelto il comportamento standard del modulo ${i} come da codice in src/modulo${i}.ps1:10") }
            @{ Id = 1; Text = '<div>' + (($lines | ForEach-Object { [System.Net.WebUtility]::HtmlEncode($_) }) -join '</div><div>') + '</div>' }
        }
    }
    It 'Get-UltimoCommentoDiRuolo tiene gli a capo dei blocchi HTML e toglie solo gli spazi in eccesso' {
        $c = @([pscustomobject]@{ Id = 1; Text = '<div>[responsabile] Prima  riga</div><div>seconda<br>terza &amp; ultima</div><ul><li>uno</li><li>due</li></ul><p>fine</p>' })
        Get-LastRoleComment $c 'responsabile' | Should -Be "Prima riga`nseconda`nterza & ultima`nuno`ndue`nfine"
    }
    It 'con una parte di domande mostra solo quella, una domanda per riga, con le opzioni sotto la loro domanda' {
        $t = Get-LastRoleComment @([pscustomobject](script:New-CardComment11)) 'responsabile'
        $r = Format-OperatorQuestion $t 20 2000
        $r | Should -Not -Match 'REGISTRO|Decisione 1:'
        $r | Should -Not -Match 'DOMANDE'
        $r | Should -Not -Match 'Ho letto la card'
        @($r -split "`n").Count | Should -Be 12
        @($r -split "`n")[0] | Should -Be 'D1. Domanda numero 1 sul formato di export?'
        @($r -split "`n")[1] | Should -Be 'a) opzione A della D1'
        @($r -split "`n")[3] | Should -Be 'D2. Domanda numero 2 sul formato di export?'
        $r | Should -Not -Match 'continua sulla card'
    }
    It 'oltre il limite di righe taglia e rimanda alla card' {
        $t = Get-LastRoleComment @([pscustomobject](script:New-CardComment11)) 'responsabile'
        $r = Format-OperatorQuestion $t 8 2000
        $lines = @($r -split "`n")
        $lines.Count | Should -Be 9
        $lines[8] | Should -Be ([string][char]0x2026 + ' continua sulla card')
        $lines[7] | Should -Be 'a) opzione A della D3'
    }
    It 'oltre il limite di caratteri taglia e rimanda alla card' {
        $t = Get-LastRoleComment @([pscustomobject](script:New-CardComment11)) 'responsabile'
        $r = Format-OperatorQuestion $t 50 100
        $r.Length | Should -BeLessOrEqual 130
        $r | Should -Match ([regex]::Escape([string][char]0x2026 + ' continua sulla card') + '$')
        $r | Should -Not -Match 'REGISTRO'
    }
    It 'le voci D1, D2... valgono anche senza l intestazione DOMANDE' {
        $t = Get-LastRoleComment @([pscustomobject](script:New-CardComment11 $false $false)) 'responsabile'
        $c = "Premessa`nD1. Una?`nD2. Due?`nREGISTRO DELLE DECISIONI`nx"
        Format-OperatorQuestion $c | Should -Be "D1. Una?`nD2. Due?"
    }
    It 'un elenco puntato sotto DOMANDE basta' {
        Format-OperatorQuestion "Premessa`nDomande aperte:`n- Quale formato?`n- Quale lingua?`nRegistro delle decisioni`nx" | Should -Be "- Quale formato?`n- Quale lingua?"
    }
    It 'senza una parte di domande mostra l inizio del commento con lo stesso limite e lo stesso rimando' {
        $t = Get-LastRoleComment @([pscustomobject](script:New-CardComment11 $true $false)) 'responsabile'
        $r = Format-OperatorQuestion $t 5 2000
        $lines = @($r -split "`n")
        $lines.Count | Should -Be 6
        $lines[0] | Should -Match '^Ho letto la card'
        $lines[5] | Should -Be ([string][char]0x2026 + ' continua sulla card')
    }
    It 'una domanda scritta sulla riga di intestazione non si perde' {
        $c = "Premessa lunga`nDomanda: l'export e in CSV o in PDF?`nIpotesi: CSV`nREGISTRO DELLE DECISIONI`nx"
        Format-OperatorQuestion $c | Should -Be "Domanda: l'export e in CSV o in PDF?`nIpotesi: CSV"
    }
    It 'l intestazione da sola, anche con un qualificatore o una parentesi, non e una domanda' {
        Format-OperatorQuestion "Premessa`nDOMANDE (4)`nD1. Una?`nD2. Due?`nREGISTRO`nx" | Should -Be "D1. Una?`nD2. Due?"
        Format-OperatorQuestion "Premessa`nDomande per te`nD1. Una?`nREGISTRO`nx" | Should -Be 'D1. Una?'
    }
    It 'le opzioni in maiuscolo (A) B)) restano sotto la domanda e non chiudono la parte di domande' {
        Format-OperatorQuestion "DOMANDE`nD1. Quale formato?`nA) CSV`nB) PDF`nD2. Quale lingua?`nA) it`nREGISTRO DELLE DECISIONI`nx" |
            Should -Be "D1. Quale formato?`nA) CSV`nB) PDF`nD2. Quale lingua?`nA) it"
    }
    It 'riconosce il Markdown: **D1.** e - D1, e toglie gli asterischi dal testo mostrato' {
        Format-OperatorQuestion "Premessa`n**D1.** Quale formato?`n- D2 Quale lingua?`nREGISTRO DELLE DECISIONI`nx" | Should -Be "D1. Quale formato?`n- D2 Quale lingua?"
        Format-OperatorQuestion "Solo testo con **grassetto** qui" | Should -Be 'Solo testo con grassetto qui'
    }
    It 'un commento corto resta com e, senza rimando' {
        Format-OperatorQuestion 'Quale formato di export?' | Should -Be 'Quale formato di export?'
    }
    It 'una riga sola piu lunga del limite si taglia lo stesso' {
        $r = Format-OperatorQuestion ('parola ' * 300) 8 600
        $r.Length | Should -BeLessOrEqual 640
        $r | Should -Match 'continua sulla card$'
    }
    It 'con la scelta proposta: per ogni domanda il titolo e la proposta, senza le altre opzioni e senza le motivazioni' {
        $c = @(
            'Criteri scritti. Restano quattro scelte di prodotto.', 'DOMANDE (per Titolare). Per ognuna indico l ipotesi che prenderei.',
            'D1. Creazione senza rete. Il legame con commessa o preventivo e obbligatorio, ma la ricerca commesse funziona solo online.',
            'a) La creazione richiede la rete; tutto il resto funziona offline. <- la mia scelta: la preparazione si fa prima, di solito da PC.',
            'b) Offline si crea scrivendo a mano il numero di commessa.', 'c) Offline si crea senza legame.',
            'D2. Chi scrive. La descrizione dice operatore/admin, ma oggi scrive anche amministrativo.',
            'a) Si riusa ModificaModulo. <- la mia scelta: chi scrive si decide in un posto solo.', 'b) Policy nuova, solo operatore e admin.',
            'D3. Nomi dei piani generati dal numero piani, che la descrizione non dice come si chiamano ne se si possono rinominare a mano.',
            'a) Piano 1 ... Piano N, rinominabili a mano (per esempio Interrato, Piano terra), che non presuppone come si contano i piani. <- la mia scelta',
            'b) Nomi fissi.',
            'D4. Campi obbligatori di Inizia sopralluogo?', 'a) Solo il tecnico.', 'b) Tutti.',
            'REGISTRO DELLE DECISIONI', 'Decisione: x'
        ) -join "`n"
        $lines = @((Format-OperatorQuestion $c) -split "`n")
        $lines[0] | Should -Be 'D1. Creazione senza rete.'
        $lines[1] | Should -Be 'proposta: a) La creazione richiede la rete; tutto il resto funziona offline.'
        $lines[2] | Should -Be 'D2. Chi scrive.'
        $lines[3] | Should -Be 'proposta: a) Si riusa ModificaModulo.'
        $lines[4] | Should -Match '^D3\. Nomi dei piani generati .{20,}…$'
        $lines[4].Length | Should -BeLessOrEqual 90
        $lines[5] | Should -Match '^proposta: a\) Piano 1 \.\.\. Piano N, .*…$'
        $lines[5].Length | Should -BeLessOrEqual 110
        # senza proposta restano le opzioni, una per riga
        $lines[6..8] | Should -Be @('D4. Campi obbligatori di Inizia sopralluogo?', 'a) Solo il tecnico.', 'b) Tutti.')
        $lines.Count | Should -Be 9
        ($lines -join ' ') | Should -Not -Match 'la mia scelta|Offline si crea|continua sulla card'
    }

    It 'testo vuoto o null da null' {
        Format-OperatorQuestion $null | Should -BeNullOrEmpty
        Format-OperatorQuestion '  ' | Should -BeNullOrEmpty
    }
}
Describe 'Get-Azioni: il collaudatore senza urlTest' {
    It 'l allegato dice di fermarsi con bloccato, non di cercare nei file di configurazione (ci sono password)' {
        $i = script:New-InTest; script:Set-State $i 'automatedTest'
        $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime'; pipelineDeploy = 115 }
        $az = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $az[0].Attachment | Should -Match 'ESITO=bloccato'
        $az[0].Attachment | Should -Not -Match 'configurazione'
    }
}

Describe 'Get-Azioni: card presa in carico da un altro PC (spec, sezione 19)' {
    BeforeDiscovery {
        # Senza stato locale: ne ramo, ne cartella, ne PR salvata. E una card riassegnata, o mai partita da qui.
        $script:TakenCases = @(
            @{ N = 'P1 In development senza stato locale: si prende in carico (worktree dal ramo remoto)'; Key = 'inDevelopment'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P2 In review senza stato locale: si prende in carico'; Key = 'inReview'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P3 Deploying to test senza stato locale: si prende in carico'; Key = 'deployingToTest'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P3b Automated test senza stato locale: si prende in carico'; Key = 'automatedTest'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P3c Human test senza stato locale: si prende in carico'; Key = 'humanTest'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P4 Ready to develop senza stato locale: il percorso di sempre, non una presa in carico'; Key = 'readyToDevelop'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard' }, @{ Type = 'LanciaSessione'; Role = 'dev' }); Mod = { param($i, $c) } }
            @{ N = 'P4b Ready to merge senza stato locale: si prende in carico (poi si trova la PR sul ramo)'; Key = 'readyToMerge'
               Activity = @(@{ Type = 'AdottaCard' }); Mod = { param($i, $c) } }
            @{ N = 'P5 Ready to release gia rilasciata (PR salvata, worktree tolto): niente'; Key = 'readyToRelease'
               Activity = @(); Mod = { param($i, $c) $i.CardState.prId = 9 } }
            @{ N = 'P6 presa in carico, In development con la PR verde: il percorso della PR, reviewer'; Key = 'inDevelopment'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' }, @{ Type = 'LanciaSessione'; Role = 'reviewer' })
               Mod = { param($i, $c)
                   $i.CardState.branch = 'feature/100-x'; $i.CardState.folder = 'C:/wt/card-100'; $i.CardState.prId = 3
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = 'P7 presa in carico, In development con la PR rossa: dev con il log'; Key = 'inDevelopment'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'rossa'; Attachment = 'http://log/55' })
               Mod = { param($i, $c)
                   $i.CardState.branch = 'feature/100-x'; $i.CardState.folder = 'C:/wt/card-100'; $i.CardState.prId = 3
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' } } }
            @{ N = 'P8 presa in carico, In review senza sessioni: reviewer rifa la revisione'; Key = 'inReview'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'reviewer'; Reason = 'presaInCarico' })
               Mod = { param($i, $c) $i.CardState.branch = 'feature/100-x'; $i.CardState.folder = 'C:/wt/card-100'; $i.CardState.prId = 3 } }
        )
    }

    It 'una card rilasciata qui (ramo e cartella tolti) che ha una storia di sessioni non si riprende in carico' {
        $i = script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare'
        $i.CardState.branch = $null; $i.CardState.folder = $null; $i.CardState.prId = $null
        script:Set-Session $i 'reviewer' 'superata'
        @(Get-Actions -Snapshot $i -Context (script:New-Context)) | Where-Object { $_.Type -eq 'AdottaCard' } | Should -BeNullOrEmpty
    }

    It 'una sessione avviata da poco dall altro smistatore fa aspettare la presa in carico: potrebbe essere ancora viva' {
        $i = script:New-Snapshot 'inDevelopment'
        $i.CardState.branch = $null; $i.CardState.folder = $null; $i.CardState.prId = $null
        $i.Comments = @([pscustomobject]@{ Id = 5; Author = 'Collega'; Text = '[smistatore] Sessione abc avviata: ruolo dev, cartella C:/x.'; When = '2026-11-02T10:00:00Z' })
        $c = script:New-Context; $c.Now = '2026-11-02T10:20:00Z'
        @(Get-Actions -Snapshot $i -Context $c).Count | Should -Be 0
        $c.Now = '2026-11-02T11:00:00Z'   # oltre silenzioMinuti: la sessione e morta o chiusa
        @(Get-Actions -Snapshot $i -Context $c)[0].Type | Should -Be 'AdottaCard'
    }

    It 'caso <N>' -ForEach $script:TakenCases {
        $i = script:New-Snapshot $Key
        $i.CardState.branch = $null; $i.CardState.folder = $null; $i.CardState.prId = $null
        $c = script:New-Context
        & $Mod $i $c
        script:Test-Actions @(Get-Actions -Snapshot $i -Context $c) $Activity
    }
}

Describe 'Test-CommentoDiPersona: la menzione davanti a un commento di agente' {
    It 'la menzione con la sola chiocciola o con il nome dentro l ancora non lo fa diventare un commento di persona' {
        Test-PersonComment ([pscustomobject]@{ Text = '<a href="#" data-vss-mention="version:2.0,u-ric">@</a> [smistatore] Sessione avviata' }) | Should -BeFalse
        Test-PersonComment ([pscustomobject]@{ Text = '<div><a href="#" data-vss-mention="version:2.0,u-ric">@Paolo Rossi</a> [smistatore] dev bloccato</div>' }) | Should -BeFalse
        Test-PersonComment ([pscustomobject]@{ Text = '<a href="#" data-vss-mention="version:2.0,u-ric">@Titolare</a>&nbsp;[reviewer] ok' }) | Should -BeFalse
        # la menzione in Markdown, come la scrive Add-AdoCommento
        Test-PersonComment ([pscustomobject]@{ Text = '@<35301cda-c28a-43af-b333-9f845966fcd3> [smistatore] dev bloccato' }) | Should -BeFalse
        # il collaudatore e un agente: il suo esito non e il commento di una persona
        Test-PersonComment ([pscustomobject]@{ Text = '[collaudatore] Collaudo superato' }) | Should -BeFalse
    }
    It 'il mentore e un agente: il commento di un conflitto (memoria.ps1 conflitto) non rilancia il mentore come se fosse una correzione' {
        Test-PersonComment ([pscustomobject]@{ Text = "[mentore] La correzione contraddice il brief`n`n— scritto da Claude (mentore)" }) | Should -BeFalse
    }
    It 'un commento di una persona resta tale, anche se cita un ruolo piu avanti' {
        Test-PersonComment ([pscustomobject]@{ Text = '<a href="#" data-vss-mention="x">@Mario</a> grazie, ho visto il [smistatore]' }) | Should -BeTrue
        Test-PersonComment ([pscustomobject]@{ Text = 'Una risposta' }) | Should -BeTrue
    }
}

Describe 'Get-Azioni: card divise in task' {
    BeforeDiscovery {
        $script:TaskCases = @(
            @{ N = 'T1 Ready to develop, due task aperti: dev sul primo'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'pronto'; Task = 61 })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; script:Set-Task $i @{ 61 = 'aperto'; 62 = 'aperto' } } }
            @{ N = 'T2 Ready to develop, il primo task e chiuso: dev sul primo aperto'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Task = 62 })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'aperto'; 63 = 'aperto' } } }
            @{ N = 'T3 Ready to develop, task tutti chiusi o rimossi: dev non legato a un task'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Task = $null })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'taskRemoved' } } }
            @{ N = 'T4 Ready to develop, task rimosso in testa: non conta come aperto'
               Activity = @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Task = 62 })
               Mod = { param($i, $c) script:Set-State $i 'readyToDevelop'; script:Set-Task $i @{ 61 = 'taskRemoved'; 62 = 'aperto' } } }
            @{ N = 'T5 dev fatto sul task 61 chiuso, resta il 62: parte dev sul 62, niente PR'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskSuccessivo'; Task = 62 })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'aperto' } } }
            @{ N = 'T6 dev fatto, task chiuso, restano task aperti e la PR e gia verde: il percorso della PR non parte'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Task = 62 })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'aperto' }
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = 'T7 dev fatto ma il suo task e ancora aperto: in attesa, non passa al successivo'
               Activity = @(@{ Type = 'MettiInAttesa'; Target = 'sessione' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'aperto'; 62 = 'aperto' } } }
            @{ N = 'T8 dev fatto sull ultimo task, chiuso: parte il percorso di oggi (apre la PR)'
               Activity = @(@{ Type = 'ApriPr' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 62; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'taskClosed' } } }
            @{ N = 'T9 dev fatto, l ultimo task e rimosso: non conta come aperto, apre la PR'
               Activity = @(@{ Type = 'ApriPr' })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'taskRemoved' } } }
            @{ N = 'T10 task chiusi, PR verde: reviewer come oggi'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inReview' }, @{ Type = 'LanciaSessione'; Role = 'reviewer'; Task = $null })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 62; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'taskClosed' }
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = 'T11 validazione rossa con task chiusi: dev non legato a un task'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'rossa'; Task = $null })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 62; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'taskClosed' }
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' } } }
            @{ N = 'T12 rilievi del reviewer con task chiusi: dev non legato a un task'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'rilievi'; Task = $null })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'bloccante' 'Manca il test'; script:Set-Task $i @{ 61 = 'taskClosed' } } }
            @{ N = 'T13 dev non legato a un task (rossa) finisce con task aperti: parte il primo aperto'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Task = 62 })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'aperto' } } }
            @{ N = 'T14 In development senza nessuna sessione e con un task aperto: dev sul primo aperto'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Task = 61 })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Task $i @{ 61 = 'aperto' } } }
            @{ N = 'T15 In development con il worktree, senza sessioni, task e PR: dev riprende il lavoro dal ramo'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'presaInCarico'; Task = $null })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Task $i @{ 61 = 'taskClosed' } } }
            @{ N = 'T16 responsabile ha risolto il bivio con un task aperto: dev riparte su quel task'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'decisione'; Task = 61; Attachment = '[responsabile] Decisione: usa la libreria A' })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bivio' 'Quale libreria?' -Task 61; script:Set-Session $i 'responsabile' 'fatto' 'x'
                   script:Set-Task $i @{ 61 = 'aperto'; 62 = 'aperto' }
                   $i.Comments = @([pscustomobject]@{ Id = 9; Author = 'Titolare'; Text = '[responsabile] Decisione: usa la libreria A' }) } }
            @{ N = 'T17 bivio di dev su un task: va a responsabile, che non e legato al task'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Task = $null })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bivio' 'Quale libreria?' -Task 61; script:Set-Task $i @{ 61 = 'aperto' } } }
            @{ N = 'T18 on-hold tolto dopo un dev su un task: la sessione riprende con lo stesso task'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Resume = $true; Task = 61 })
               Mod = { param($i, $c)
                   script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato' -Task 61; script:Set-Task $i @{ 61 = 'aperto' }
                   $i.CardState.onHoldFor = 'sessione' } }
            @{ N = 'T19 task aperti ma card in New: niente di diverso da oggi'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Task = $null })
               Mod = { param($i, $c) script:Set-State $i 'new'; script:Set-Task $i @{ 61 = 'aperto' } } }
            @{ N = 'T20 un task attivo conta come aperto'
               Activity = @(@{ Type = 'LanciaSessione'; Role = 'dev'; Task = 61 })
               Mod = { param($i, $c) script:Set-State $i 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 60; script:Set-Task $i @{ 61 = 'attivo' } } }
            # Un task aggiunto dopo lo sviluppo: la revisione fatta non copre il lavoro nuovo, la card torna In development
            @{ N = 'T21 In revisione, revisione superata e un task aggiunto: torna In development con dev sul task'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'superata'; script:Set-Task $i @{ 61 = 'taskClosed'; 63 = 'aperto' } } }
            @{ N = 'T22 In revisione, rilievi del reviewer e un task aggiunto: prima i rilievi, il task dopo'
               Activity = @(@{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'rilievi' })
               Mod = { param($i, $c) script:Set-State $i 'inReview'; script:Set-Session $i 'reviewer' 'bloccante' 'Manca il test'; script:Set-Task $i @{ 63 = 'aperto' } } }
            @{ N = 'T23 Deploying to test per gesto di Titolare e un task aggiunto: torna In development, niente deploy'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c)
                   script:Set-State $i 'deployingToTest'; $i.History[0].Who = 'u-titolare'
                   script:Set-Session $i 'dev' 'fatto' -End '2026-11-02T10:00:00Z'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
                   script:Set-Task $i @{ 63 = 'aperto' } } }
            @{ N = 'T24 Ready to release con la PR aperta e un task aggiunto: torna In development, la PR non si completa'
               Activity = @(@{ Type = 'RiportaIndietro'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev'; Reason = 'taskAggiunto'; Task = 63 })
               Mod = { param($i, $c)
                   script:Set-State $i 'readyToRelease'; $i.History[0].From = (script:Name 'readyToMerge'); $i.History[0].Who = 'u-titolare'
                   script:Set-Session $i 'reviewer' 'superata'; script:Set-Task $i @{ 63 = 'aperto' }
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
            @{ N = 'T25 Ready to release con la PR gia completata: il task aggiunto non riapre niente, si toglie il worktree'
               Activity = @(@{ Type = 'RimuoviWorktree' })
               Mod = { param($i, $c)
                   script:Set-State $i 'readyToRelease'; $i.History[0].Who = 'u-titolare'; script:Set-Task $i @{ 63 = 'aperto' }
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'verde'; BuildId = 58; UrlLog = $null } } }
        )
    }

    It 'caso <N>' -ForEach $script:TaskCases {
        $i = script:New-Snapshot 'inDevelopment'
        $c = script:New-Context
        & $Mod $i $c
        if (@($Activity | Where-Object { $_.Type -eq 'MettiInAttesa' }).Count -gt 0) { script:Set-PassDone $i $c }
        script:Test-Actions @(Get-Actions -Snapshot $i -Context $c) $Activity
    }

    It 'senza il campo Task nell istantanea (card senza task) il percorso di oggi non cambia' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.ContainsKey('Task') | Should -BeFalse
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Type | Should -Be @('ApriPr')
    }

    It 'al limite di sessioni attive il task successivo non parte' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'taskClosed'; 62 = 'aperto' }
        $c = script:New-Context; $c.ActiveSessions = $script:AtLimit
        @(Get-Actions -Snapshot $i -Context $c).Count | Should -Be 0
    }
}

Describe 'Get-Azioni: card che dipendono da altre (Predecessori)' {
    BeforeAll {
        # Un predecessore come lo porta l'istantanea: id, stato ADO, e prId/cartella dello stato locale dello smistatore.
        function script:New-Predecessor([int]$Id, [string]$Key, $PrId = $null, $Folder = $null) {
            [pscustomobject]@{ Id = $Id; State = (script:Name $Key); prId = $PrId; folder = $Folder }
        }
        function script:Get-Holds([string]$Key) {
            if ($Key -eq 'new') { @(@{ Type = 'LanciaSessione'; Role = 'responsabile' }) }
            else { @(@{ Type = 'CreaWorktree' }, @{ Type = 'SpostaCard'; State = 'inDevelopment' }, @{ Type = 'LanciaSessione'; Role = 'dev' }) }
        }
    }

    It 'in <K> con un predecessore non unito (<P.Chiave>) non fa niente' -ForEach @(
        @{ K = 'new'; P = @{ Key = 'inDevelopment' } }
        @{ K = 'readyToDevelop'; P = @{ Key = 'inDevelopment' } }
        @{ K = 'new'; P = @{ Key = 'readyToRelease'; PrId = 7; Folder = 'C:/wt/a' } }
        @{ K = 'readyToDevelop'; P = @{ Key = 'readyToRelease'; PrId = 7; Folder = 'C:/wt/a' } }
        @{ K = 'new'; P = @{ Key = 'readyToRelease'; PrId = $null; Folder = $null } }
        @{ K = 'readyToDevelop'; P = @{ Key = 'removed' } }
        @{ K = 'new'; P = @{ Key = 'removed' } }
        @{ K = 'readyToDevelop'; P = @{ Key = 'readyToMerge'; PrId = 7 } }
    ) {
        $i = script:New-Snapshot $K
        $i.Predecessors = @(script:New-Predecessor 50 $P.Key $P.PrId $P.Folder)
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }

    It 'in <K> con i predecessori tutti uniti (<N>) le azioni sono quelle di oggi' -ForEach @(
        @{ K = 'new'; N = 'releasing'; Preds = { @(script:New-Predecessor 50 'releasing') } }
        @{ K = 'readyToDevelop'; N = 'releasing'; Preds = { @(script:New-Predecessor 50 'releasing') } }
        @{ K = 'new'; N = 'closed'; Preds = { @(script:New-Predecessor 50 'closed') } }
        @{ K = 'readyToDevelop'; N = 'closed'; Preds = { @(script:New-Predecessor 50 'closed') } }
        @{ K = 'new'; N = 'readyToRelease, PR completata e worktree tolto'; Preds = { @(script:New-Predecessor 50 'readyToRelease' 7 $null) } }
        @{ K = 'readyToDevelop'; N = 'readyToRelease, PR completata e worktree tolto'; Preds = { @(script:New-Predecessor 50 'readyToRelease' 7 '') } }
        @{ K = 'readyToDevelop'; N = 'tutti e tre insieme'; Preds = { @((script:New-Predecessor 50 'closed'), (script:New-Predecessor 51 'releasing'), (script:New-Predecessor 52 'readyToRelease' 7 $null)) } }
    ) {
        $i = script:New-Snapshot $K
        $i.Predecessors = & $Preds
        script:Test-Actions @(Get-Actions -Snapshot $i -Context (script:New-Context)) (script:Get-Holds $K)
    }

    It 'basta un predecessore non unito fra tanti' {
        $i = script:New-Snapshot 'readyToDevelop'
        $i.Predecessors = @((script:New-Predecessor 50 'closed'), (script:New-Predecessor 51 'inReview'))
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }

    It 'senza il campo Predecessori o con elenco vuoto le azioni sono quelle di oggi' {
        $i = script:New-Snapshot 'readyToDevelop'
        script:Test-Actions @(Get-Actions -Snapshot $i -Context (script:New-Context)) (script:Get-Holds 'readyToDevelop')
        $i.Predecessors = @()
        script:Test-Actions @(Get-Actions -Snapshot $i -Context (script:New-Context)) (script:Get-Holds 'readyToDevelop')
    }

    It 'gli altri stati ignorano i predecessori' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.Predecessors = @(script:New-Predecessor 50 'inDevelopment')
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('ApriPr')
    }
}

Describe 'Get-Decisione: perche una card non parte (una fonte sola con Get-Azioni)' {
    It 'deploy in Test fallito: il motivo dell on-hold porta il link al run' {
        $i = script:New-InTest; script:Set-Run $i 'failed'
        $i.Run | Add-Member -NotePropertyName Url -NotePropertyValue 'https://ado/run/9'
        script:Set-PassDone $i   # la passata del responsabile e gia stata fatta
        $az = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $az[0].Type | Should -Be 'MettiInAttesa'
        $az[0].Reason | Should -Match ([regex]::Escape('https://ado/run/9'))
    }

    It 'on-hold per sessione tolto dopo che la card e stata spostata a mano: non si riprende la sessione, si decide dallo stato nuovo' {
        # card 10: collaudatore bloccato, card portata a mano in Ready to merge, on-hold tolto: ripartiva il collaudatore
        $i = script:New-Snapshot 'readyToMerge' 'automatedTest'
        script:Set-Session $i 'collaudatore' 'bloccato' -End '2026-11-04T10:00:00Z'
        $i.History[0].When = '2026-11-05T10:00:00Z'
        $i.CardState.onHoldFor = 'sessione'
        $az = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($az | Where-Object { $_.Type -eq 'LanciaSessione' -and $_.Role -eq 'collaudatore' }).Count | Should -Be 0
        $az[0].Type | Should -Be 'AzzeraContatori'
    }

    It 'on-hold per sessione tolto senza cambi di stato: si riprende la sessione' {
        $i = script:New-Snapshot 'automatedTest' 'deployingToTest'
        script:Set-Session $i 'collaudatore' 'bloccato' -End '2026-11-04T10:00:00Z'
        $i.CardState.onHoldFor = 'sessione'
        $az = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $az[0].Type | Should -Be 'LanciaSessione'
        $az[0].Resume | Should -BeTrue
    }

    It 'on-hold: nessuna azione, motivo onHold con il valore di onHoldFor' {
        $i = script:New-Snapshot 'inDevelopment'; $i.Card.Tag = @($script:States.tagAgents, $script:States.tagOnHold)
        $i.CardState.onHoldFor = 'sessione'
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'onHold'
        $d.Reason.OnHoldFor | Should -Be 'sessione'
    }
    It 'predecessori: motivo con i predecessori non uniti, quelli uniti no' {
        $i = script:New-Snapshot 'readyToDevelop'
        $i.Predecessors = @(
            [pscustomobject]@{ Id = 50; State = (script:Name 'closed'); prId = $null; folder = $null }
            [pscustomobject]@{ Id = 51; State = (script:Name 'inReview'); prId = $null; folder = $null })
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'predecessori'
        @($d.Reason.Predecessors).Count | Should -Be 1
        $d.Reason.Predecessors[0].Id | Should -Be 51
        Format-QueueReason $d.Reason | Should -Be 'aspetta le card precedenti non ancora unite: #51 (In review)'
    }
    It 'limite sessioni: nessuna azione, motivo con le card che tengono il posto' {
        $i = script:New-Snapshot 'new'
        $c = script:New-Context; $c.Limits = $script:Limits.PSObject.Copy(); $c.Limits.activeSessions = 1
        $c.ActiveSessions = 1; $c.WithSession = @(7)
        $d = Get-Decision -Snapshot $i -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'limiteSessioni'
        Format-QueueReason $d.Reason | Should -Be 'in coda, posto occupato (sessioni attive 1/1: card 7)'
    }
    It 'limite per repo: un altra card in sviluppo sul repo, motivo con la card' {
        $i = script:New-Snapshot 'readyToDevelop'
        $c = script:New-Context; $c.InDevelopmentByRepo = @{ 'Acme.AI' = @(100, 8) }
        $d = Get-Decision -Snapshot $i -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'limiteRepo'
        Format-QueueReason $d.Reason | Should -Be 'in coda, un altra card e in sviluppo su Acme.AI (1/1: card 8)'
    }
    It 'limite per componente in Test: la card con la revisione superata resta In review e il motivo dice chi occupa il posto' {
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 8) }
        $d = Get-Decision -Snapshot $i -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'limiteTest'
        Format-QueueReason $d.Reason | Should -Be 'in coda, un altra card dello stesso componente e in Test (stime, 1/1: card 8)'
    }
    It 'una card In review che aspetta reviewer, o con la revisione non piu valida, non ha il motivo del limite per componente' {
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(8) }
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'bloccante'; $i.CardState.reviewCycles = 2
        (Get-Decision -Snapshot $i -Context $c).Reason | Should -BeNullOrEmpty
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
        script:Set-Session $i 'dev' 'fatto' -End '2026-11-04T10:00:00Z'
        (Get-Decision -Snapshot $i -Context $c).Reason | Should -BeNullOrEmpty
    }
    It 'il motivo porta il ruolo a cui andra la card: predecessori in New al responsabile, in Ready to develop a dev' {
        $predecessor = @([pscustomobject]@{ Id = 51; State = (script:Name 'inReview'); prId = $null; folder = $null })
        $i = script:New-Snapshot 'new'; $i.Predecessors = $predecessor
        (Get-Decision -Snapshot $i -Context (script:New-Context)).Reason.Role | Should -Be 'responsabile'
        $i = script:New-Snapshot 'readyToDevelop'; $i.Predecessors = $predecessor
        (Get-Decision -Snapshot $i -Context (script:New-Context)).Reason.Role | Should -Be 'dev'
    }
    It 'il motivo del limite per repo ha il ruolo dev, quello del limite in Test il collaudatore' {
        $i = script:New-Snapshot 'readyToDevelop'
        $c = script:New-Context; $c.InDevelopmentByRepo = @{ 'Acme.AI' = @(100, 8) }
        (Get-Decision -Snapshot $i -Context $c).Reason.Role | Should -Be 'dev'
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 8) }
        (Get-Decision -Snapshot $i -Context $c).Reason.Role | Should -Be 'collaudatore'
    }
    It 'limite in Test con human-test: la prova e di una persona, il motivo non ha ruolo' {
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
        $i.Card.Tag = @($script:States.tagAgents, $script:States.tagHumanTest)
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 8) }
        $d = Get-Decision -Snapshot $i -Context $c
        $d.Reason.Type | Should -Be 'limiteTest'
        $d.Reason.Role | Should -BeNullOrEmpty
    }
    It 'il motivo del limite di sessioni porta il ruolo del primo LanciaSessione fermato' {
        $c = script:New-Context; $c.Limits = $script:Limits.PSObject.Copy(); $c.Limits.activeSessions = 1
        $c.ActiveSessions = 1; $c.WithSession = @(7)
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        $d.Reason.Role | Should -Be 'responsabile'
        $d = Get-Decision -Snapshot (script:New-Snapshot 'readyToDevelop') -Context $c
        $d.Reason.Type | Should -Be 'limiteSessioni'
        $d.Reason.Role | Should -Be 'dev'
    }
    It 'una card pronta a partire non ha motivo e ha le azioni di Get-Azioni' {
        $i = script:New-Snapshot 'new'
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        $d.Reason | Should -BeNullOrEmpty
        @($d.Actions).Count | Should -Be @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count
        $d.Actions[0].Type | Should -Be 'LanciaSessione'
    }
    It 'una card con la sessione in corso non e in coda: ne azioni ne motivo' {
        $i = script:New-Snapshot 'inDevelopment'; $i.CardState.session = @{ id = 's' }
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions).Count | Should -Be 0
        $d.Reason | Should -BeNullOrEmpty
    }
    It 'una card che aspetta un evento (PR in corso) non ha ne azioni ne motivo' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'inCorso'; BuildId = 56; UrlLog = 'u' }
        $d = Get-Decision -Snapshot $i -Context (script:New-Context)
        @($d.Actions).Count | Should -Be 0
        $d.Reason | Should -BeNullOrEmpty
    }
}

Describe 'Get-GestoAtteso: il gesto che spetta a una persona, dall avviso gia registrato' {
    It 'Human test con l avviso registrato: aspetta la prova del richiedente' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@7')
        $g = Get-ExpectedManualAction -Snapshot $i -Context (script:New-Context)
        $g.Type | Should -Be 'testPronto'
    }
    It 'senza l avviso, o con l avviso di un ingresso precedente, niente' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'
        Get-ExpectedManualAction -Snapshot $i -Context (script:New-Context) | Should -BeNullOrEmpty
        $i.CardState.notices = @('testPronto@3')
        Get-ExpectedManualAction -Snapshot $i -Context (script:New-Context) | Should -BeNullOrEmpty
    }
    It 'in In review la revisione superata non lascia nessun gesto da aspettare: passa da sola' {
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
        $i.CardState.notices = @('revisioneSuperata@7')
        Get-ExpectedManualAction -Snapshot $i -Context (script:New-Context) | Should -BeNullOrEmpty
    }
    It 'il testo e lo stesso dell avviso che Get-Azioni emette (una fonte sola)' {
        $i = script:New-InTest; script:Set-State $i 'humanTest'
        $az = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $az[0].Type | Should -Be 'Avvisa'
        $i.CardState.notices = @($az[0].Key)
        (Get-ExpectedManualAction -Snapshot $i -Context (script:New-Context)).Text | Should -Be $az[0].Text
    }
}

Describe 'Titolo della PR' {
    # La pr-validation dei repo controlla che il tipo conventional-commit del titolo combaci col prefisso del ramo:
    # feature/* vuole feat, i rami di bug vogliono fix. Senza prefisso la validazione e rossa (card 11, PR 1019).
    It 'ramo feature: prefisso feat' {
        Get-PrTitle -Branch 'feature/11-efficientamento' -Title 'Efficientamento energetico: base' | Should -Be 'feat: Efficientamento energetico: base'
    }
    It 'ramo fix o bugfix: prefisso fix' {
        Get-PrTitle -Branch 'fix/12-errore' -Title 'Errore al salvataggio' | Should -Be 'fix: Errore al salvataggio'
        Get-PrTitle -Branch 'bugfix/12-errore' -Title 'Errore al salvataggio' | Should -Be 'fix: Errore al salvataggio'
    }
    It 'titolo gia conventional: resta com e' {
        Get-PrTitle -Branch 'feature/11-x' -Title 'feat(area): base' | Should -Be 'feat(area): base'
    }
    It 'altri rami: titolo invariato' {
        Get-PrTitle -Branch 'hotfix/1-x' -Title 'Correzione' | Should -Be 'Correzione'
    }
}


# D42: prima di ogni on-hold per una persona passa il responsabile.
Describe 'Get-Decisione: la passata del responsabile prima dell on-hold (D42)' {
    # Deploying to test con il run fallito (l'attesa 'deploy'), dopo la sessione del responsabile (motivo attesa) chiusa
    # con l'esito dato.
    BeforeAll {
        function script:New-AfterPass($Outcome, [string]$Target = 'deploy', $Role = 'reviewer') {
            $i = script:New-InTest; script:Set-Run $i 'failed'
            $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = $Outcome; reason = 'attesa' }
            $i.CardState.lastRole = 'responsabile'
            $i.CardState.holdUnderConsideration = @{ reason = 'deploy in Test fallito (run 9)'; target = $Target; role = $Role; key = 'deployFallito' }
            $i.CardState.donePasses = @('deployFallito')
            $i
        }
        # In review con il reviewer bloccante e i giri al limite: l'attesa 'troppi giri di revisione'.
        function script:New-CyclesAtLimit {
            $i = script:New-Snapshot 'inReview'
            script:Set-Session $i 'reviewer' 'bloccante' 'rilievi'; $i.CardState.reviewCycles = 2
            $i
        }
    }

    It 'la prima attesa: ricorda il motivo, il per e la chiave, lancia il responsabile con il motivo attesa e i dettagli in allegato' {
        $i = script:New-InTest; script:Set-Run $i 'failed'
        $i.Run | Add-Member -NotePropertyName Url -NotePropertyValue 'https://ado/run/9'
        $i.CardState.lastSession['reviewer'].text = 'revisione superata senza rilievi'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione')
        $r[0].Target | Should -Be 'deploy'
        $r[0].Role | Should -Be 'reviewer'
        $r[0].Reason | Should -Match 'deploy in Test fallito'
        $r[0].Key | Should -Be 'deployFallito'
        $r[1].Role | Should -Be 'responsabile'; $r[1].Reason | Should -Be 'attesa'
        $r[1].Attachment | Should -Match 'deploy in Test fallito'
        $r[1].Attachment | Should -Match 'revisione superata senza rilievi'
        $r[1].Attachment | Should -Match ([regex]::Escape('https://ado/run/9'))
    }

    It 'la chiave di un attesa con il testo fisso e il suo motivo' {
        $r = @(Get-Actions -Snapshot (script:New-CyclesAtLimit) -Context (script:New-Context))
        $r[0].Type | Should -Be 'AvviaPassataAttesa'
        $r[0].Key | Should -Be 'troppi giri di revisione'
    }

    It 'la chiave di un attesa con parti variabili non le contiene: <N>' -ForEach @(
        @{ N = 'deploy in Test fallito'; Key = 'deployFallito'; Snapshot = { $i = script:New-InTest; script:Set-Run $i 'failed'; $i.CardState.runId = 12345; $i } }
        @{ N = 'task non chiuso'; Key = 'taskNonChiuso'
           Snapshot = { $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'aperto' }; $i } }
        @{ N = 'sessione senza ESITO'; Key = 'senzaEsito'; Snapshot = { $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' $null; $i } }
        @{ N = 'esito del collaudatore sconosciuto'; Key = 'esitoCollaudoSconosciuto'
           Snapshot = { $i = script:New-InTest; script:Set-State $i 'automatedTest'; script:Set-Session $i 'collaudatore' 'boh' -End '2026-11-04T10:00:00Z'; $i } }
        @{ N = 'PR non completata'; Key = 'prNonCompletata'
           Snapshot = { $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare'; $i.CardState.completePr = '3@7'
                   $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null }; $i } }
    ) {
        $r = @(Get-Actions -Snapshot (& $Snapshot) -Context (script:New-Context))
        $r[0].Type | Should -Be 'AvviaPassataAttesa'
        $r[0].Key | Should -Be $Key
    }

    It 'l allegato porta anche il link della build della PR quando c e' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        $i.CardState.consecutiveFailures = 3
        $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 56; UrlLog = 'http://log/56' }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $r[-1].Reason | Should -Be 'attesa'
        $r[-1].Attachment | Should -Match ([regex]::Escape('http://log/56'))
    }

    It 'al limite di sessioni attive non parte niente, nemmeno la registrazione della passata' {
        $i = script:New-InTest; script:Set-Run $i 'failed'
        $c = script:New-Context; $c.ActiveSessions = $script:AtLimit
        @(Get-Actions -Snapshot $i -Context $c).Count | Should -Be 0
    }

    It 'una passata per tipo di attesa: la stessa attesa, anche dopo un cambio di stato o con i contatori ripartiti, va dritta' {
        # i giri attraversano gli stati (In review, In development, di nuovo In review): la chiave non dipende dall'ingresso
        $i = script:New-CyclesAtLimit; $i.History[0].Revision = 30
        $i.CardState.donePasses = @('troppi giri di revisione')
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('MettiInAttesa')
        $r[0].Target | Should -Be 'limite'
    }

    It 'un altro tipo di attesa ha la sua passata' {
        $i = script:New-InTest; script:Set-Run $i 'failed'
        $i.CardState.donePasses = @('troppi giri di revisione')
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione')
    }

    It 'una persona toglie l on-hold (<Per>): l elenco delle passate si svuota prima di decidere' -ForEach @(
        @{ Target = 'limite' }
        @{ Target = 'deploy' }
    ) {
        $i = script:New-CyclesAtLimit; $i.CardState.onHoldFor = $Target
        $i.CardState.donePasses = @('troppi giri di revisione')
        @((script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context))).Type) | Should -Be @('AzzeraPassateAttesa', 'AzzeraContatori', 'SpostaCard', 'LanciaSessione')
    }

    It 'una persona toglie l on-hold e l attesa si ripresenta subito: ha di nuovo la sua passata' {
        $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare'; $i.CardState.onHoldFor = 'limite'
        $i.CardState.donePasses = @('nessuna PR da completare sul ramo della card')
        @((script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context))).Type) | Should -Be @('AzzeraPassateAttesa', 'AzzeraContatori', 'AvviaPassataAttesa', 'LanciaSessione')
    }

    It 'una persona toglie l on-hold per sessione: l elenco si svuota e la sessione riprende' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        $i.CardState.donePasses = @('senzaEsito')
        $r = @(script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context)))
        @($r.Type) | Should -Be @('AzzeraPassateAttesa', 'LanciaSessione')
        $r[1].Role | Should -Be 'dev'; $r[1].Resume | Should -BeTrue
        $r[1].Contains('AfterPass') | Should -BeFalse
    }

    It 'senza passate fatte l on-hold tolto non aggiunge niente' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        @((script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context))).Type) | Should -Be @('LanciaSessione')
    }

    It 'il fatto del responsabile non e una persona: l elenco non si svuota' {
        $r = @(Get-Actions -Snapshot (script:New-AfterPass 'fatto') -Context (script:New-Context))
        @($r.Type) | Should -Not -Contain 'AzzeraPassateAttesa'
    }

    It 'l attesa che nasce da una sessione del responsabile va dritta alla persona' {
        $i = script:New-Snapshot 'new'; script:Set-Session $i 'responsabile' 'fatto' -End '2026-11-01T10:05:00Z'
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('MettiInAttesa')
    }

    It 'la sessione del responsabile finita senza ESITO va dritta alla persona' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'responsabile' $null
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('MettiInAttesa')
    }

    It 'responsabile fatto dopo un deploy fallito: si rilancia il deploy come quando si toglie il tag, e la passata si chiude' {
        $i = script:New-AfterPass 'fatto'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'AzzeraContatori', 'AzzeraDeploy', 'AccodaDeployTest')
        $r[0].Role | Should -Be 'reviewer'
    }

    It 'responsabile fatto per una sessione: riprende la sessione del ruolo di prima, e le dice che e passato il responsabile' {
        $i = script:New-Snapshot 'automatedTest' 'deployingToTest'
        script:Set-Session $i 'collaudatore' 'bloccato' 'login rifiutato' -End '2026-11-02T10:00:00Z'
        $i.History[0].When = '2026-11-01T10:00:00Z'
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = 'fatto'; reason = 'attesa' }
        $i.CardState.lastRole = 'responsabile'
        $i.CardState.holdUnderConsideration = @{ reason = 'il collaudatore non riesce a provare'; target = 'sessione'; role = 'collaudatore'; key = 'il collaudatore non riesce a provare' }
        $i.CardState.donePasses = @('il collaudatore non riesce a provare')
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'LanciaSessione')
        $r[1].Role | Should -Be 'collaudatore'; $r[1].Reason | Should -Be 'ripresa'; $r[1].Resume | Should -BeTrue
        $r[1].AfterPass | Should -BeTrue
    }

    It 'responsabile fatto, per limite, e la stessa attesa si ripresenta: va dritta alla persona' {
        $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare'
        script:Set-Session $i 'collaudatore' 'superata' -End '2026-11-02T10:00:00Z'
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = 'fatto'; reason = 'attesa' }
        $i.CardState.lastRole = 'responsabile'
        $i.CardState.holdUnderConsideration = @{ reason = 'nessuna PR da completare sul ramo della card'; target = 'limite'; role = 'collaudatore'; key = 'nessuna PR da completare sul ramo della card' }
        $i.CardState.donePasses = @('nessuna PR da completare sul ramo della card')
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'AzzeraContatori', 'MettiInAttesa')
        $r[2].Target | Should -Be 'limite'
    }

    It 'responsabile bloccato: on-hold con il motivo di prima e il per di prima, la diagnosi e sulla card' {
        $i = script:New-AfterPass 'bloccato'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'MettiInAttesa')
        $r[0].Role | Should -Be 'reviewer'
        $r[1].Target | Should -Be 'deploy'
        $r[1].Reason | Should -Be 'deploy in Test fallito (run 9) (il responsabile ha guardato: la sua diagnosi e nel commento sulla card)'
        $r[1].Contains('Direct') | Should -BeFalse
        $r[1].Contains('HoldType') | Should -BeFalse
    }

    It 'responsabile domande con la card in Needs clarification: la persona risponde li, nessun on-hold' {
        $i = script:New-Snapshot 'needsClarification' 'inDevelopment'
        script:Set-Session $i 'dev' 'fatto'
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = 'domande'; reason = 'attesa' }
        $i.CardState.lastRole = 'responsabile'
        $i.CardState.holdUnderConsideration = @{ reason = 'troppe validazioni rosse di fila'; target = 'limite'; role = 'dev'; key = 'troppe validazioni rosse di fila' }
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('ChiudiPassataAttesa')
    }

    It 'responsabile domande fuori da Needs clarification: on-hold con il motivo di prima e il rimando alle domande' {
        # le transizioni del responsabile verso Needs clarification valgono solo da New e In development (config/ruoli.json):
        # da Deploying to test la card resta dov'e
        $r = @(Get-Actions -Snapshot (script:New-AfterPass 'domande') -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'MettiInAttesa')
        $r[1].Target | Should -Be 'deploy'
        $r[1].Reason | Should -Be 'deploy in Test fallito (run 9) (il responsabile ha domande per te: sono nel commento sulla card)'
    }

    It 'responsabile finito senza ESITO nella passata: on-hold dritto, la passata resta aperta' {
        $i = script:New-AfterPass $null
        @((Get-Actions -Snapshot $i -Context (script:New-Context)).Type) | Should -Be @('MettiInAttesa')
    }

    It 'D39 sul responsabile in passata: tolto il tag riprende il responsabile, l esito vecchio non si applica' {
        # la sessione del responsabile e stata fermata da Close-Sessione (un ruolo in sola lettura che ha scritto): l'esito
        # che aveva scritto resta in ultimaSessione ma non vale
        $i = script:New-AfterPass 'fatto'; $i.CardState.onHoldFor = 'sessione'
        $r = @(script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context)))
        @($r.Type) | Should -Be @('AzzeraPassateAttesa', 'LanciaSessione')
        $r[1].Role | Should -Be 'responsabile'; $r[1].Reason | Should -Be 'ripresa'; $r[1].Resume | Should -BeTrue
    }

    It 'D39 sul responsabile in passata, sessione chiusa per silenzio o errore: tolto il tag riprende il responsabile' {
        $i = script:New-AfterPass $null; $i.CardState.onHoldFor = 'sessione'
        $i.CardState.lastSession['responsabile'].end = $null
        $r = @(script:Remove-MentorActions (Get-Actions -Snapshot $i -Context (script:New-Context)))
        $r[-1].Type | Should -Be 'LanciaSessione'
        $r[-1].Role | Should -Be 'responsabile'; $r[-1].Resume | Should -BeTrue
    }
}

# La rete di sicurezza: una card non resta mai ferma in silenzio dopo il responsabile.
Describe 'Get-Decisione: il responsabile ha finito e nessuna regola sa come proseguire' {
    It 'motivo <Motivo>, esito <Esito>, card in <Stato>: on-hold dritto con il rimando al suo commento' -ForEach @(
        # la passata finita con l'attesa in esame persa
        @{ State = 'inReview'; Reason = 'attesa'; Outcome = 'bloccato' }
        @{ State = 'inDevelopment'; Reason = 'attesa'; Outcome = 'bloccato' }
        @{ State = 'inReview'; Reason = 'attesa'; Outcome = 'fatto' }
        # domande su un bivio o un blocco di dev senza spostare la card in Needs clarification
        @{ State = 'inDevelopment'; Reason = 'bivio'; Outcome = 'domande' }
        @{ State = 'inDevelopment'; Reason = 'bloccato'; Outcome = 'domande' }
    ) {
        $i = script:New-Snapshot $State
        script:Set-Session $i 'dev' 'fatto' -Task 61; script:Set-Task $i @{ 61 = 'aperto' }
        script:Set-Session $i 'responsabile' $Outcome 'il mio commento' -End '2026-11-04T10:00:00Z'
        $i.CardState.lastSession['responsabile'].reason = $Reason
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('MettiInAttesa')
        $r[0].Target | Should -Be 'sessione'
        $r[0].Reason | Should -Be 'il responsabile ha finito ma nessuna regola sa come proseguire: leggi il suo commento'
    }

    It 'non scatta in Needs clarification: la card aspetta le risposte di una persona' {
        $i = script:New-Snapshot 'needsClarification' 'inDevelopment'
        script:Set-Session $i 'responsabile' 'domande' -End '2026-11-04T10:00:00Z'
        $i.CardState.lastSession['responsabile'].reason = 'bivio'
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }

    It 'non scatta per un motivo che ha le sue regole (<Motivo>)' -ForEach @(
        @{ Reason = 'verificaInTest' }
        @{ Reason = 'commento' }
    ) {
        $i = script:New-InTest; script:Set-State $i 'humanTest'; $i.CardState.notices = @('testPronto@7')
        script:Set-Session $i 'responsabile' 'fatto' -End '2026-11-04T10:00:00Z'
        $i.CardState.lastSession['responsabile'].reason = $Reason
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }

    It 'non scatta con una sessione del responsabile non finita' {
        $i = script:New-Snapshot 'inReview'
        script:Set-Session $i 'responsabile' 'bloccato'
        $i.CardState.lastSession['responsabile'].end = $null
        $i.CardState.lastSession['responsabile'].reason = 'bivio'
        @(Get-Actions -Snapshot $i -Context (script:New-Context)).Count | Should -Be 0
    }
}

# D43: i parametri del deploy in Test li sceglie il responsabile con card.ps1 deploy; lo smistatore li verifica sull'elenco
# dei parametri deploy* dello YAML del ramo e accoda la run con tutti quei parametri.
Describe 'Get-Decisione: il deploy in Test scelto dal responsabile (D43)' {
    It 'accoda il deploy con tutti i parametri scelti' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployDatabases', 'deployStime'); ReadAllowed = $true; Allowed = @('deployStime', 'deployDatabases') }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AccodaDeployTest')
        @($r[0].Parameters) | Should -Be @('deployDatabases', 'deployStime')
        $r[0].Revision | Should -Be 7
    }

    It 'senza la scelta del responsabile niente deploy: la passata del responsabile con il motivo' -ForEach @(
        @{ Case = 'nessun commento di deploy'; Deploy = @{ Choice = $null; Allowed = $null } }
        @{ Case = 'un commento senza nomi'; Deploy = @{ Choice = @(); ReadAllowed = $true; Allowed = @('deployStime') } }
        @{ Case = 'l istantanea non porta il deploy'; Deploy = $null }
    ) {
        $i = script:New-InTest; $i.Deploy = $Deploy
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione') -Because $Case
        $r[0].Reason | Should -Be 'manca la scelta del deploy in Test del responsabile'
        $r[0].Target | Should -Be 'deploy'
        $r[1].Role | Should -Be 'responsabile'; $r[1].Reason | Should -Be 'attesa'
        $r[1].Attachment | Should -Match 'manca la scelta del deploy in Test del responsabile'
    }

    It 'un nome che lo YAML del ramo non ha piu: niente deploy, la passata del responsabile con il nome' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime', 'deployVecchio', 'allowDatabaseDataLoss'); ReadAllowed = $true; Allowed = @('deployStime') }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione')
        $r[0].Reason | Should -Be 'parametro di deploy sconosciuto: deployVecchio, allowDatabaseDataLoss'
        $r[0].Target | Should -Be 'deploy'
    }

    It 'il confronto dei nomi tiene conto di maiuscole e minuscole' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('DeployStime'); ReadAllowed = $true; Allowed = @('deployStime') }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        $r[0].Reason | Should -Be 'parametro di deploy sconosciuto: DeployStime'
    }

    It 'dopo la passata la stessa attesa va dritta alla persona, on-hold per deploy' -ForEach @(
        @{ Deploy = @{ Choice = $null; Allowed = $null }; Expected = 'manca la scelta del deploy in Test del responsabile' }
        @{ Deploy = @{ Choice = @('deployVecchio'); ReadAllowed = $true; Allowed = @('deployStime') }; Expected = 'parametro di deploy sconosciuto: deployVecchio' }
    ) {
        $i = script:New-InTest; $i.Deploy = $Deploy
        script:Set-PassDone $i
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('MettiInAttesa')
        $r[0].Reason | Should -Be $Expected
        $r[0].Target | Should -Be 'deploy'
    }

    It 'il responsabile scrive la scelta e chiude fatto: la passata si chiude e il deploy si accoda' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime'); ReadAllowed = $true; Allowed = @('deployStime') }
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = 'fatto'; reason = 'attesa' }
        $i.CardState.lastRole = 'responsabile'
        $i.CardState.holdUnderConsideration = @{ reason = 'manca la scelta del deploy in Test del responsabile'; target = 'deploy'; role = 'reviewer'; key = 'manca la scelta del deploy in Test del responsabile' }
        $i.CardState.donePasses = @('manca la scelta del deploy in Test del responsabile')
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('ChiudiPassataAttesa', 'AzzeraContatori', 'AccodaDeployTest')
        @($r[2].Parameters) | Should -Be @('deployStime')
    }

    It 'senza l elenco dei parametri (nessun ramo da leggere) non giudica i nomi: decide l azione, che senza ramo si ferma' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime'); Allowed = $null }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AccodaDeployTest')
    }

    It 'con un altra card dello stesso componente in Test torna In review prima di guardare la scelta' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = $null; Allowed = $null }
        $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 200) }
        $r = @(Get-Actions -Snapshot $i -Context $c)
        @($r.Type) | Should -Be @('RiportaIndietro')
    }
}

Describe 'Get-Decisione: l elenco dei parametri del deploy, letto, vuoto o illeggibile (D43)' {
    It 'un elenco letto e vuoto (lo YAML non ha booleani deploy*) rifiuta ogni nome' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime'); ReadAllowed = $true; Allowed = @() }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione')
        $r[0].Reason | Should -Be 'parametro di deploy sconosciuto: deployStime'
    }

    It 'un elenco che non si e potuto leggere diventa un attesa con l errore, che passa dal responsabile' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime'); ReadAllowed = $false; AllowedError = 'pipeline 115 non trovata' }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r.Type) | Should -Be @('AvviaPassataAttesa', 'LanciaSessione')
        $r[0].Reason | Should -Be 'non riesco a leggere i parametri del deploy in Test: pipeline 115 non trovata'
        $r[0].Target | Should -Be 'deploy'
        $r[0].Key | Should -Be 'parametriDeployIlleggibili'
    }

    It 'i deploy* dell elenco non scelti vanno nella run come spenti' {
        $i = script:New-InTest; $i.Deploy = @{ Choice = @('deployStime'); ReadAllowed = $true; Allowed = @('deployStime', 'deployDatabases', 'deployApi') }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r[0].Parameters) | Should -Be @('deployStime')
        @($r[0].Disabled) | Should -Be @('deployDatabases', 'deployApi')
    }
}

Describe 'Test-DeployDaLeggere: commenti e YAML solo prima di accodare il deploy (D43)' {
    It '<Caso>' -ForEach @(
        @{ Case = 'in Deploying to test senza run: si legge'; Run = $null; Id = $null; Dopo = $null; Expected = $true }
        @{ Case = 'run accodata in questo ingresso, in corso: non si legge'; Run = @{ State = 'inProgress'; Outcome = $null }; Id = 9; Dopo = 7; Expected = $false }
        @{ Case = 'run riuscita di questo ingresso: non si legge'; Run = @{ State = 'completed'; Outcome = 'succeeded' }; Id = 9; Dopo = 7; Expected = $false }
        @{ Case = 'run di un ingresso precedente: si legge'; Run = @{ State = 'completed'; Outcome = 'succeeded' }; Id = 9; Dopo = 3; Expected = $true }
        @{ Case = 'run fallita: si legge, il deploy si riaccoda quando si toglie il tag'; Run = @{ State = 'completed'; Outcome = 'failed' }; Id = 9; Dopo = 7; Expected = $true }
    ) {
        $i = script:New-InTest; $i.CardState.runId = $Id; $i.CardState.runAfterRevision = $Dopo
        $i.Run = if ($Run) { [pscustomobject]$Run } else { $null }
        Test-DeployToRead -Card $i.Card -History $i.History -CardState $i.CardState -Run $i.Run | Should -Be $Expected
    }
}

# D51: la quota e una sola per tutti i ruoli: in pausa dopo il limite di token, o oltre la riserva settimanale, non parte
# nessuna sessione; dopo la pausa la sessione fermata riprende da sola, senza on-hold.
Describe 'Get-Decisione: la quota (D51)' {
    BeforeAll {
        function script:New-QuotaContext($Quota) {
            $c = script:New-Context
            $c.Now = '2026-11-23T10:00:00Z'
            $c.Quota = $Quota
            $c
        }
    }

    It 'la pausa per il limite di token, ancora nel futuro, ferma i lanci con il motivo quota' {
        $c = script:New-QuotaContext @{ pauseUntil = '2026-11-23T12:05:00Z'; pauseWindow = 'five_hour' }
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'quota'
        $d.Reason.Cause | Should -Be 'limite'
        $d.Reason.Role | Should -Be 'responsabile'
        (ConvertTo-DataUtc $d.Reason.Fino) | Should -Be ([datetime]::Parse('2026-11-23T12:05:00Z').ToUniversalTime())
    }

    It 'la pausa gia passata non blocca' {
        $c = script:New-QuotaContext @{ pauseUntil = '2026-11-23T09:59:00Z' }
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 1
        $d.Reason | Should -BeNullOrEmpty
    }

    It 'la riserva settimanale (seven_day oltre la soglia, reset nel futuro) ferma i lanci' {
        $c = script:New-QuotaContext @{ sevenDay = @{ utilization = 0.71; resetsAt = '2026-11-27T10:00:00Z' } }
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'quota'; $d.Reason.Cause | Should -Be 'riserva'
        $d.Reason.Usage | Should -Be 0.71
        $d.Reason.Role | Should -Be 'responsabile'
    }

    It 'sotto la soglia settimanale non blocca' {
        $c = script:New-QuotaContext @{ sevenDay = @{ utilization = 0.40; resetsAt = '2026-11-27T10:00:00Z' } }
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 1
    }

    It 'una lettura con resetsAt gia passato non blocca, anche con l uso alto' {
        $c = script:New-QuotaContext @{ sevenDay = @{ utilization = 0.95; resetsAt = '2026-11-22T10:00:00Z' } }
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 1
        $d.Reason | Should -BeNullOrEmpty
    }

    It 'senza quota nel contesto (quota vuota) non blocca' {
        $c = script:New-QuotaContext @{}
        $d = Get-Decision -Snapshot (script:New-Snapshot 'new') -Context $c
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 1
    }

    It 'onHoldFor quota senza tag: riprende la sessione del ruolo con DopoQuota, e donePasses resta' {
        $i = script:New-Snapshot 'inDevelopment' 'new'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'quota'
        $i.CardState.donePasses = @('chiave-di-prima')
        $r = @(Get-Actions -Snapshot $i -Context (script:New-QuotaContext @{}))
        @($r.Type) | Should -Be @('LanciaSessione')
        $r[0].Role | Should -Be 'dev'; $r[0].Reason | Should -Be 'ripresa'; $r[0].Resume | Should -BeTrue
        $r[0].DopoQuota | Should -BeTrue
        $i.CardState.donePasses | Should -Be @('chiave-di-prima')
    }

    It 'onHoldFor sessione (una persona ha tolto il tag) non porta DopoQuota' {
        $i = script:New-Snapshot 'inDevelopment' 'new'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'sessione'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-QuotaContext @{}))
        $r[-1].Contains('DopoQuota') | Should -BeFalse
    }

    It 'onHoldFor quota durante la pausa: la ripresa e un lancio come gli altri e il cancello lo ferma' {
        $i = script:New-Snapshot 'inDevelopment' 'new'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'quota'
        $c = script:New-QuotaContext @{ pauseUntil = '2026-11-23T12:05:00Z' }
        $d = Get-Decision -Snapshot $i -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'quota'; $d.Reason.Role | Should -Be 'dev'
    }

    It 'Format-MotivoCoda: pausa per il limite e riserva settimanale' {
        $fino = [datetime]::Parse('2026-11-23T12:05:00Z').ToUniversalTime()
        $time = $fino.ToLocalTime().ToString('HH:mm')
        Format-QueueReason @{ Type = 'quota'; Cause = 'limite'; Fino = $fino.ToString('o') } | Should -Be "in coda, pausa per il limite di token fino alle $time"
        $t = Format-QueueReason @{ Type = 'quota'; Cause = 'riserva'; Fino = $fino.ToString('o'); Usage = 0.71; Threshold = 0.7 }
        $t | Should -BeLike 'in coda, riserva settimanale raggiunta: uso 71%, soglia 70%, fino a *'
    }
}

# D51: tre on-hold che lo smistatore toglie da solo, solo quando un dato dice che la causa non c'e piu.
Describe 'Get-Decisione: on-hold che si tolgono da soli (D51)' {
    BeforeAll {
        function script:New-TimeContext { $c = script:New-Context; $c.Now = '2026-11-23T10:00:00Z'; $c }
        # una card in on-hold per il limite di prima di D51: sessione fallita con il testo del limite, nessun causaAttesa
        function script:New-OnHoldLimit([string]$Reset = '2026-11-23T08:00:00Z') {
            $i = script:New-Snapshot 'inReview' 'inDevelopment'
            $i.Card.Tag = @($script:States.tagAgents, $script:States.tagOnHold)
            script:Set-Session $i 'reviewer' $null "You've hit your 5-hour limit - resets 9pm"
            $i.CardState.lastSession['reviewer'].error = $true
            $i.CardState.onHoldFor = 'sessione'
            if ($Reset) { $i.LastSessionLimit = @{ Window = 'five_hour'; Reset = [datetime]::Parse($Reset).ToUniversalTime() } }
            $i
        }
        function script:New-OnHoldRed {
            $i = script:New-Snapshot 'inDevelopment' 'readyToDevelop'
            $i.Card.Tag = @($script:States.tagAgents, $script:States.tagOnHold)
            $i.CardState.onHoldFor = 'limite'; $i.CardState.consecutiveFailures = 3
            $i.Pr = [pscustomobject]@{ Id = 7; Validation = 'verde'; BuildId = 50 }
            $i
        }
        function script:New-OnHoldSilence([string]$Cause = 'silenzio') {
            $i = script:New-Snapshot 'inDevelopment' 'readyToDevelop'
            $i.Card.Tag = @($script:States.tagAgents, $script:States.tagOnHold)
            script:Set-Session $i 'dev' $null
            $i.CardState.onHoldFor = 'sessione'; $i.CardState.holdCause = $Cause
            $i
        }
    }

    It 'limite di prima di D51 con il reset passato (piu il margine): TogliAttesa con Per quota' {
        $d = Get-Decision -Snapshot (script:New-OnHoldLimit) -Context (script:New-TimeContext)
        $d.Reason | Should -BeNullOrEmpty
        @($d.Actions).Count | Should -Be 1
        $d.Actions[0].Type | Should -Be 'TogliAttesa'
        $d.Actions[0].Target | Should -Be 'quota'
        $d.Actions[0].Cause | Should -Match 'limite'
    }
    It 'limite con il reset non ancora passato, o dentro il margine: resta on-hold' {
        $d = Get-Decision -Snapshot (script:New-OnHoldLimit '2026-11-23T11:00:00Z') -Context (script:New-TimeContext)
        @($d.Actions).Count | Should -Be 0; $d.Reason.Type | Should -Be 'onHold'
        $margin = [double]$script:Limits.quotaMarginMinutes
        $inside = [datetime]::Parse('2026-11-23T10:00:00Z').ToUniversalTime().AddMinutes(-$margin + 1).ToString('o')
        $d = Get-Decision -Snapshot (script:New-OnHoldLimit $inside) -Context (script:New-TimeContext)
        $d.Reason.Type | Should -Be 'onHold'
    }
    It 'limite con il reset non leggibile: resta on-hold' {
        $d = Get-Decision -Snapshot (script:New-OnHoldLimit $null) -Context (script:New-TimeContext)
        $d.Reason.Type | Should -Be 'onHold'
    }
    It 'sessione fallita con un testo che non e il limite: resta on-hold anche con un reset nell istantanea' {
        $i = script:New-OnHoldLimit
        $i.CardState.lastSession['reviewer'].text = 'Errore: comando negato'
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
    }
    It 'un fermo di D39 o una sessione fallita di oggi (holdCause scritto) non si scioglie, nemmeno con il testo del limite' {
        foreach ($cause in 'scritture', 'fallita') {
            $i = script:New-OnHoldLimit; $i.CardState.holdCause = $cause
            (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
        }
    }

    It 'validazioni rosse di fila con la validazione ora verde: TogliAttesa con Per limite' {
        $d = Get-Decision -Snapshot (script:New-OnHoldRed) -Context (script:New-TimeContext)
        $d.Actions[0].Type | Should -Be 'TogliAttesa'; $d.Actions[0].Target | Should -Be 'limite'
        $d.Actions[0].Cause | Should -Match 'verde'
    }
    It 'secondo rilancio di D38 (rilanci 1, dev con esito rilancia) con la validazione verde: TogliAttesa con Per limite' {
        $i = script:New-OnHoldRed; $i.CardState.consecutiveFailures = 0; $i.CardState.retries = 1
        script:Set-Session $i 'dev' 'rilancia'
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Actions[0].Type | Should -Be 'TogliAttesa'
    }
    It 'validazione rossa, in corso o assente: resta on-hold' {
        foreach ($v in 'rossa', 'inCorso', 'scaduta') {
            $i = script:New-OnHoldRed; $i.Pr.Validation = $v
            (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold' -Because $v
        }
        $i = script:New-OnHoldRed; $i.Pr = $null
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
    }
    It 'on-hold per limite ma non per le rosse (contatori sotto soglia, nessun rilancio) con la PR verde: resta on-hold' {
        $i = script:New-OnHoldRed; $i.CardState.consecutiveFailures = 1
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
    }

    It 'secondo fermo per silenzio o morta (on-hold con holdCause): resta on-hold, la prima volta non c e on-hold e lo decide Close-Sessione' {
        foreach ($cause in 'silenzio', 'morta') {
            $i = script:New-OnHoldSilence $cause; $i.CardState.automaticResumes = 1
            $d = Get-Decision -Snapshot $i -Context (script:New-TimeContext)
            @($d.Actions).Count | Should -Be 0 -Because $cause
            $d.Reason.Type | Should -Be 'onHold'
        }
    }
    It 'rosse: giri di revisione o di collaudo al limite con rilanci 1 e PR verde: resta on-hold' {
        $i = script:New-OnHoldRed; $i.CardState.consecutiveFailures = 0; $i.CardState.retries = 1
        script:Set-Session $i 'dev' 'rilancia'
        $i.CardState.reviewCycles = [int]$script:Limits.reviewCycles
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
        $i.CardState.reviewCycles = 0; $i.CardState.acceptanceCycles = [int]$script:Limits.acceptanceCycles
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
        $i.CardState.acceptanceCycles = 0
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Actions[0].Type | Should -Be 'TogliAttesa'
    }
    It 'rosse: rilanci 1 ma l ultima sessione di dev non ha esito rilancia: resta on-hold' {
        $i = script:New-OnHoldRed; $i.CardState.consecutiveFailures = 0; $i.CardState.retries = 1
        script:Set-Session $i 'dev' 'fatto'
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
    }
    It 'silenzio con automaticResumes gia 1: resta on-hold' {
        $i = script:New-OnHoldSilence; $i.CardState.automaticResumes = 1
        $d = Get-Decision -Snapshot $i -Context (script:New-TimeContext)
        @($d.Actions).Count | Should -Be 0; $d.Reason.Type | Should -Be 'onHold'
    }
    It 'il deploy resta on-hold sempre, anche con causa, validazione verde e limite passato' {
        $i = script:New-OnHoldRed; $i.CardState.onHoldFor = 'deploy'; $i.CardState.holdCause = 'silenzio'
        $i.CardState.lastSession['dev'] = @{ id = 'x'; error = $true; text = 'hit your limit' }; $i.CardState.lastRole = 'dev'
        $i.LastSessionLimit = @{ Reset = [datetime]::Parse('2026-11-01T00:00:00Z').ToUniversalTime() }
        (Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Reason.Type | Should -Be 'onHold'
    }
    It 'senza on-hold (nessun tag) Get-AttesaSciolta non entra in gioco' {
        $i = script:New-OnHoldRed; $i.Card.Tag = @($script:States.tagAgents)
        @((Get-Decision -Snapshot $i -Context (script:New-TimeContext)).Actions | ForEach-Object Type) | Should -Not -Contain 'TogliAttesa'
    }
    It 'Get-AttivitaOperatore: un on-hold che sta per sciogliersi si mostra ancora come on-hold' {
        $i = script:New-OnHoldLimit; $c = script:New-TimeContext
        $a = Get-OperatorActivity -Snapshot $i -Context $c -Decision (Get-Decision -Snapshot $i -Context $c)
        $a.Activity | Should -Be 'sblocca'; $a.Stops | Should -BeTrue
    }

    It 'il giro dopo TogliAttesa (tag tolto, segno dello smistatore): donePasses resta e niente azzeramenti' {
        $i = script:New-Snapshot 'inDevelopment' 'readyToDevelop'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'sessione'; $i.CardState.removedHoldByDispatcher = $true
        $i.CardState.donePasses = @('chiave-di-prima'); $i.CardState.automaticResumes = 1
        $r = @(Get-Actions -Snapshot $i -Context (script:New-TimeContext))
        @($r.Type) | Should -Be @('LanciaSessione')
        $r[0].Reason | Should -Be 'ripresa'; $r[0].Resume | Should -BeTrue
        $r[0].AfterAutomaticResume | Should -BeTrue
        $i.CardState.donePasses | Should -Be @('chiave-di-prima')
    }
    It 'lo stesso giro senza il segno (una persona ha tolto il tag) svuota le passate e azzera automaticResumes' {
        $i = script:New-Snapshot 'inDevelopment' 'readyToDevelop'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'sessione'
        $i.CardState.donePasses = @('chiave-di-prima'); $i.CardState.automaticResumes = 1
        $r = @(Get-Actions -Snapshot $i -Context (script:New-TimeContext))
        @($r.Type) | Should -Be @('AzzeraPassateAttesa', 'LanciaSessione')
    }
    It 'una persona che toglie il tag con le passate vuote ma automaticResumes acceso azzera comunque il contatore' {
        $i = script:New-Snapshot 'inDevelopment' 'readyToDevelop'
        script:Set-Session $i 'dev' $null
        $i.CardState.onHoldFor = 'sessione'; $i.CardState.automaticResumes = 1
        @((Get-Actions -Snapshot $i -Context (script:New-TimeContext)).Type) | Should -Contain 'AzzeraPassateAttesa'
    }
    It 'dopo TogliAttesa con Per quota il giro dopo riprende con DopoQuota' {
        $i = script:New-Snapshot 'inReview' 'inDevelopment'
        script:Set-Session $i 'reviewer' $null
        $i.CardState.onHoldFor = 'quota'; $i.CardState.removedHoldByDispatcher = $true
        $r = @(Get-Actions -Snapshot $i -Context (script:New-TimeContext))
        $r[-1].DopoQuota | Should -BeTrue
    }
    It 'dopo TogliAttesa con Per limite: contatori a zero e si decide dallo stato (la PR verde porta al reviewer)' {
        $i = script:New-OnHoldRed; $i.Card.Tag = @($script:States.tagAgents)
        $i.CardState.removedHoldByDispatcher = $true
        script:Set-Session $i 'dev' 'fatto'
        $r = @(Get-Actions -Snapshot $i -Context (script:New-TimeContext))
        @($r.Type) | Should -Contain 'AzzeraContatori'
        @($r.Type) | Should -Contain 'LanciaSessione'
    }
}

Describe 'Get-AzioniMentore: gli inneschi del mentore (D46)' {
    BeforeAll {
        function script:Get-Mentors($i, $c = (script:New-Context)) { @(Get-Actions -Snapshot $i -Context $c | Where-Object { $_.Type -eq 'LanciaMentore' }) }
        function script:New-Person([int]$Id, [string]$Text = 'Cosi non va') { [pscustomobject]@{ Id = $Id; Author = 'Anna'; Text = $Text; When = '2026-11-03T10:00:00Z' } }
        # il responsabile ha deciso su un bivio di dev: dev riparte con la sua decisione
        function script:New-Decision([string]$Reason = 'bloccato') {
            $i = script:New-Snapshot 'inDevelopment'
            script:Set-Session $i 'responsabile' 'fatto' 'Usa la libreria X'
            $i.CardState.lastSession['responsabile'].reason = $Reason
            $i
        }
        function script:New-Findings {
            $i = script:New-Snapshot 'inReview'
            script:Set-Session $i 'reviewer' 'bloccante' 'Manca il controllo del null'
            $i
        }
        # Human test fallito: la persona riporta la card In development
        function script:New-HumanTest { script:New-Snapshot 'inDevelopment' 'humanTest' 'u-titolare' }
        function script:New-MergedBug {
            $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare'
            $i.Card.Type = 'Bug'; $i.Card | Add-Member -NotePropertyName Title -NotePropertyValue 'Il totale e sbagliato'
            $i.Card | Add-Member -NotePropertyName Description -NotePropertyValue 'Con due righe il totale e zero'
            $i.Pr = [pscustomobject]@{ Id = 31; State = 'completed'; Validation = 'verde'; BuildId = 5; UrlLog = $null }
            $i
        }
    }

    It 'decisione: dopo la decisione del responsabile il mentore corregge dev, con l allegato del lancio' {
        $m = @(script:Get-Mentors (script:New-Decision))
        $m.Count | Should -Be 1
        @($m[0].Roles) | Should -Be @('dev')
        $m[0].Corrector | Should -Be 'responsabile'
        $m[0].Trigger | Should -Be 'decisione'
        $m[0].Text | Should -Be 'Usa la libreria X'
        $m[0].Key | Should -Be 'decisione@s-responsabile'
    }

    It 'decisione: il responsabile che ha sbloccato un dev al bivio fa partire il mentore come per il bloccato' {
        $m = @(script:Get-Mentors (script:New-Decision 'bivio'))
        $m.Count | Should -Be 1
        $m[0].Trigger | Should -Be 'decisione'
    }

    It 'decisione: il responsabile che riporta la card da <Motivo> non corregge dev, nessun mentore (ma il lancio dev c e)' -ForEach @(
        @{ Reason = 'collaudoRespinto' }, @{ Reason = 'verificaInTest' }
    ) {
        $i = script:New-Decision $Reason
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r | Where-Object { $_.Type -eq 'LanciaSessione' -and $_.Role -eq 'dev' -and $_.Reason -eq 'decisione' }).Count | Should -Be 1
        @($r | Where-Object { $_.Type -eq 'LanciaMentore' }).Count | Should -Be 0
    }

    # D49: la passata del responsabile (D42, motivo attesa) che riporta la card In development dopo il collaudo rilancia dev
    # con motivo decisione, ma non ha sbloccato un dev bloccato o al bivio: non e una correzione del dev.
    It 'decisione: dev rilanciato da D49 dopo la passata del responsabile non fa partire il mentore' {
        $i = script:New-Snapshot 'inDevelopment'
        script:Set-Session $i 'collaudatore' 'bloccato' '' '2026-11-02T10:00:00Z'
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-02T11:00:00Z'; outcome = 'fatto'; reason = 'attesa'; text = 'allinea il ramo'; task = $null }
        script:Set-Task $i @{ 45 = 'aperto' }
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        @($r | Where-Object { $_.Type -eq 'LanciaSessione' -and $_.Role -eq 'dev' -and $_.Reason -eq 'decisione' }).Count | Should -Be 1
        @($r | Where-Object { $_.Type -eq 'LanciaMentore' }).Count | Should -Be 0
    }

    It 'dev lanciato per <Motivo> non e una correzione: nessun mentore' -ForEach @(
        @{ Reason = 'task'; Mod = { param($i) script:Set-Task $i @{ 200 = 'aperto' } } }
        @{ Reason = 'presaInCarico'; Mod = { param($i) } }
        @{ Reason = 'rossa'; Mod = { param($i)
            script:Set-Session $i 'dev' 'fatto'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'rossa'; BuildId = 55; UrlLog = 'http://log/55' } } }
        @{ Reason = 'conflitti'; Mod = { param($i)
            script:Set-Session $i 'dev' 'fatto'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = 55; UrlLog = $null } } }
        @{ Reason = 'taskSuccessivo'; Mod = { param($i)
            script:Set-Session $i 'dev' 'fatto' -Task 100
            script:Set-Task $i @{ 100 = 'taskClosed'; 200 = 'aperto' } } }
    ) {
        $i = script:New-Snapshot 'inDevelopment'
        & $Mod $i
        $r = @(Get-Actions -Snapshot $i -Context (script:New-Context))
        # il lancio c e, con il motivo che il test dice: altrimenti non proverebbe niente
        @($r | Where-Object { $_.Type -eq 'LanciaSessione' -and $_.Role -eq 'dev' -and $_.Reason -eq $Reason }).Count | Should -Be 1
        @($r | Where-Object { $_.Type -eq 'LanciaMentore' }).Count | Should -Be 0
    }

    It 'rilievi: i rilievi del reviewer a dev sono una correzione di dev' {
        $r = @(Get-Actions -Snapshot (script:New-Findings) -Context (script:New-Context))
        @($r.Type) | Should -Be @('SpostaCard', 'LanciaSessione', 'LanciaMentore')
        @($r[2].Roles) | Should -Be @('dev')
        $r[2].Corrector | Should -Be 'reviewer'
        $r[2].Trigger | Should -Be 'rilievi'
        $r[2].Text | Should -Be 'Manca il controllo del null'
        $r[2].Key | Should -Be 'rilievi@s-reviewer'
    }

    It 'onHoldTolto: una persona toglie l on-hold, corregge l ultimo ruolo, i commenti non letti sono il testo; la chiave e quella del commento' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        $i.Comments = @(script:New-Person 51 'Fai cosi')
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        @($m[0].Roles) | Should -Be @('dev')
        $m[0].Corrector | Should -Be 'persona'
        $m[0].Trigger | Should -Be 'onHoldTolto'
        $m[0].Text | Should -Match 'Fai cosi'
        $m[0].Key | Should -Be 'commento@51'
    }

    It 'onHoldTolto: un on-hold tolto dallo smistatore (D51) o la ripresa dopo la quota non sono una persona: il commento e un commento, non un on-hold tolto' -ForEach @(
        @{ Case = 'removedHoldByDispatcher'; Set = { param($i) $i.CardState.onHoldFor = 'sessione'; $i.CardState.removedHoldByDispatcher = $true } }
        @{ Case = 'quota'; Set = { param($i) $i.CardState.onHoldFor = 'quota' } }
    ) {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'
        & $Set $i
        $i.Comments = @(script:New-Person 51 'Fai cosi')
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        $m[0].Trigger | Should -Be 'commento'
        @($m[0].Roles) | Should -Be @('responsabile')
    }

    It 'onHoldTolto senza ultimo ruolo: il ruolo e il responsabile' {
        $i = script:New-Snapshot 'inDevelopment'; $i.CardState.onHoldFor = 'limite'
        $i.Comments = @(script:New-Person 51 'Riparti')
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        @($m[0].Roles) | Should -Be @('responsabile')
        $m[0].Trigger | Should -Be 'onHoldTolto'
    }

    It 'onHoldTolto senza nessun commento di persona: niente da imparare (deploy sistemato, chiusure D39), nessun mentore' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'limite'
        @(script:Get-Mentors $i).Count | Should -Be 0
        # i commenti degli agenti non sono di persona
        $i.Comments = @([pscustomobject]@{ Id = 54; Author = 'x'; Text = '[dev] Mi fermo' })
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'onHoldTolto al giro N e commento ancora non letto al giro N+1: stessa chiave, il mentore parte una volta sola' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        $i.Comments = @(script:New-Person 51 'Fai cosi')
        $first = @(script:Get-Mentors $i)
        $first.Count | Should -Be 1
        # al giro dopo: l on-hold non c e piu, il commento e ancora non letto, la chiave e gia fra i fatti
        $j = script:New-Snapshot 'inDevelopment'; script:Set-Session $j 'dev' 'fatto'
        $j.Comments = @(script:New-Person 51 'Fai cosi')
        $j.CardState.doneMentors = @($first[0].Key)
        @(script:Get-Mentors $j).Count | Should -Be 0
    }

    It 'onHoldTolto non scatta dopo la passata del responsabile: il fatto del responsabile non e una persona' {
        $i = script:New-InTest; script:Set-Run $i 'failed'
        $i.CardState.lastSession['responsabile'] = @{ id = 's-resp'; end = '2026-11-04T10:00:00Z'; outcome = 'fatto'; reason = 'attesa' }
        $i.CardState.lastRole = 'responsabile'
        $i.CardState.holdUnderConsideration = @{ reason = 'deploy in Test fallito (run 9)'; target = 'deploy'; role = 'reviewer'; key = 'deployFallito' }
        $i.CardState.donePasses = @('deployFallito')
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'onHoldTolto e commento nello stesso giro: parte un mentore solo, onHoldTolto, con i commenti nel testo' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        $i.Comments = @((script:New-Person 51 'Fai cosi'), (script:New-Person 52 'Anzi, cosi'))
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        $m[0].Trigger | Should -Be 'onHoldTolto'
        $m[0].Text | Should -Match 'Fai cosi'
        $m[0].Text | Should -Match 'Anzi, cosi'
        $m[0].Key | Should -Be 'commento@52'
    }

    It 'commento: un commento di persona non letto corregge il responsabile; la chiave e l id dell ultimo' {
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
        $i.Comments = @((script:New-Person 51 'Prima cosa'), (script:New-Person 53 'Seconda cosa'), [pscustomobject]@{ Id = 54; Author = 'x'; Text = '[smistatore] Sessione finita' })
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        @($m[0].Roles) | Should -Be @('responsabile')
        $m[0].Corrector | Should -Be 'persona'
        $m[0].Trigger | Should -Be 'commento'
        $m[0].Text | Should -Match 'Prima cosa'
        $m[0].Text | Should -Match 'Seconda cosa'
        $m[0].Text | Should -Not -Match 'Sessione finita'
        $m[0].Key | Should -Be 'commento@53'
    }

    It 'commento: in <Stato> gli agenti portano la card e un commento di persona corregge il responsabile' -ForEach @(
        @{ State = 'readyToDevelop' }, @{ State = 'inDevelopment' }, @{ State = 'inReview' }
        @{ State = 'deployingToTest' }, @{ State = 'automatedTest' }, @{ State = 'readyToMerge' }
    ) {
        $i = script:New-Snapshot $State
        $i.Comments = @(script:New-Person 51 'Non va')
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        $m[0].Trigger | Should -Be 'commento'
    }

    It 'commento: in <Stato> la persona risponde a domande di prodotto, o nessun agente lavora piu la card: nessun mentore' -ForEach @(
        @{ State = 'new' }, @{ State = 'needsClarification' }, @{ State = 'humanTest' }, @{ State = 'readyToRelease' }, @{ State = 'releasing' }
    ) {
        $i = script:New-Snapshot $State
        $i.Comments = @(script:New-Person 51 'Ecco le risposte')
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'commento: una card presa in carico con lastComment=0 non lancia il mentore sui commenti della sua storia, scritti prima dell ingresso nello stato' {
        $i = script:New-Snapshot 'readyToDevelop' 'new'
        $old = script:New-Person 20 'Ecco i dettagli, prima che la card fosse pronta'; $old.When = '2026-10-25T10:00:00Z'
        $i.Comments = @($old)
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'commento: la risposta scritta in needsClarification non lancia il mentore in pronto il giro dopo' {
        # la persona risponde il 31 ottobre, la card e pronta dal 1 novembre; il commento e ancora non letto
        $i = script:New-Snapshot 'readyToDevelop' 'needsClarification'
        $response = script:New-Person 30 'La scadenza e il 15'; $response.When = '2026-10-31T18:00:00Z'
        $i.Comments = @($response)
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'commento: del giro N+1 conta solo quello scritto dopo l ingresso, anche se ce n e uno vecchio non letto' {
        $i = script:New-Snapshot 'readyToDevelop' 'needsClarification'
        $old = script:New-Person 30 'Risposta di prima'; $old.When = '2026-10-31T18:00:00Z'
        $new = script:New-Person 31 'Cosi non va'; $new.When = '2026-11-02T09:00:00Z'
        $i.Comments = @($old, $new)
        $m = @(script:Get-Mentors $i)
        $m.Count | Should -Be 1
        $m[0].Key | Should -Be 'commento@31'
        $m[0].Text | Should -Match 'Cosi non va'
        $m[0].Text | Should -Not -Match 'Risposta di prima'
    }

    It 'onHoldTolto: il commento scritto prima dell ingresso nello stato non conta nemmeno con l on-hold tolto' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'bloccato'; $i.CardState.onHoldFor = 'sessione'
        $old = script:New-Person 51 'Commento di prima'; $old.When = '2026-10-30T10:00:00Z'
        $i.Comments = @($old)
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'commento: i soli commenti di agenti non innescano niente' {
        $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
        $i.Comments = @([pscustomobject]@{ Id = 54; Author = 'x'; Text = '[responsabile] Ho deciso' })
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'provaUmana: la card torna In development dalla prova in Test, correggono collaudatore e reviewer' {
        $i = script:New-HumanTest
        $i.Comments = @(script:New-Person 51 'Il pulsante non fa niente')
        $i.AllComments = $i.Comments
        $m = @(script:Get-Mentors $i | Where-Object { $_.Trigger -eq 'provaUmana' })
        $m.Count | Should -Be 1
        @($m[0].Roles) | Should -Be @('collaudatore', 'reviewer')
        $m[0].Corrector | Should -Be 'persona'
        $m[0].Trigger | Should -Be 'provaUmana'
        $m[0].Text | Should -Match 'Il pulsante non fa niente'
        $m[0].Key | Should -Be 'provaUmana@7'
    }

    It 'provaUmana: il testo e dei commenti di persona dopo l ultimo ingresso in Human test, letti o no, piu l ultimo del responsabile' {
        $i = script:New-HumanTest
        # entrata in Human test il 2 novembre, uscita il 5: il commento 40 e di prima, 51 e 52 sono del giro di prova, gia consumati
        $i.History = @(
            [pscustomobject]@{ Revision = 3; From = (script:Name 'automatedTest'); To = (script:Name 'humanTest'); Who = 'u-richiedente'; WhoName = 'x'; When = '2026-11-02T09:00:00Z' }
            [pscustomobject]@{ Revision = 7; From = (script:Name 'humanTest'); To = (script:Name 'inDevelopment'); Who = 'u-richiedente'; WhoName = 'x'; When = '2026-11-05T10:00:00Z' }
        )
        $i.CardState.lastComment = 53
        $prima = script:New-Person 40 'Commento vecchio, di prima della prova'; $prima.When = '2026-10-30T10:00:00Z'
        $p1 = script:New-Person 51 'Il pulsante non fa niente'; $p1.When = '2026-11-03T10:00:00Z'
        $p2 = script:New-Person 52 'Anche il filtro'; $p2.When = '2026-11-04T10:00:00Z'
        $lead = [pscustomobject]@{ Id = 53; Author = 'x'; Text = '[responsabile] Ho chiesto di riprovare'; When = '2026-11-04T11:00:00Z' }
        $i.Comments = @()
        $i.AllComments = @($prima, $p1, $p2, $lead)
        $m = @(script:Get-Mentors $i | Where-Object { $_.Trigger -eq 'provaUmana' })
        $m.Count | Should -Be 1
        $m[0].Text | Should -Match 'Il pulsante non fa niente'
        $m[0].Text | Should -Match 'Anche il filtro'
        $m[0].Text | Should -Match 'Ho chiesto di riprovare'
        $m[0].Text | Should -Not -Match 'Commento vecchio'
    }

    It 'provaUmana: In development da un altro stato non e una prova fallita' {
        @(script:Get-Mentors (script:New-Snapshot 'inDevelopment' 'readyToDevelop')).Count | Should -Be 0
    }

    It 'bug: la PR di un Bug unita porta il mentore su dev, collaudatore e reviewer, con titolo, descrizione e PR' {
        $r = @(Get-Actions -Snapshot (script:New-MergedBug) -Context (script:New-Context))
        @($r.Type) | Should -Be @('SpostaCard', 'LanciaMentore')
        @($r[1].Roles) | Should -Be @('dev', 'collaudatore', 'reviewer')
        $r[1].Corrector | Should -Be 'bug'
        $r[1].Trigger | Should -Be 'bug'
        $r[1].Text | Should -Match 'Il totale e sbagliato'
        $r[1].Text | Should -Match 'Con due righe il totale e zero'
        $r[1].Text | Should -Match '31'
        $r[1].Key | Should -Be 'bug@31'
    }

    It 'bug: una card che non e un Bug unita non innesca' {
        $i = script:New-MergedBug; $i.Card.Type = 'User Story'
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'la chiave gia in doneMentors non rilancia, le altre si' {
        $i = script:New-Decision
        $i.CardState.doneMentors = @('decisione@s-responsabile')
        @(script:Get-Mentors $i).Count | Should -Be 0
        $i.CardState.doneMentors = @('decisione@s-altra')
        @(script:Get-Mentors $i).Count | Should -Be 1
    }

    It 'nessun innesco, nessun lancio: una card che procede senza correzioni' {
        $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
        @(script:Get-Mentors $i).Count | Should -Be 0
    }

    It 'al limite di sessioni attive non parte il lancio e non parte neanche il mentore che lo accompagna' {
        $c = script:New-Context; $c.ActiveSessions = $script:AtLimit
        $d = Get-Decision -Snapshot (script:New-Decision) -Context $c
        @($d.Actions).Count | Should -Be 0
        $d.Reason.Type | Should -Be 'limiteSessioni'
    }

    It 'al limite di sessioni attive il mentore senza lancio di sessione parte lo stesso: si calcola dopo il controllo del limite' {
        $c = script:New-Context; $c.ActiveSessions = $script:AtLimit
        $d = Get-Decision -Snapshot (script:New-MergedBug) -Context $c
        $d.Reason | Should -BeNullOrEmpty
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 0
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaMentore' -and $_.Trigger -eq 'bug' }).Count | Should -Be 1
    }

    It 'LanciaMentore non conta come lavoro: un blocco di partenza resta il motivo della card' {
        $i = script:New-Snapshot 'readyToDevelop'
        $i.Comments = @(script:New-Person 51 'Un commento')
        $c = script:New-Context; $c.InDevelopmentByRepo = @{ 'Acme.AI' = @(100, 200) }
        $d = Get-Decision -Snapshot $i -Context $c
        @($d.Actions | Where-Object { $_.Type -eq 'LanciaMentore' }).Count | Should -Be 1
        $d.Reason.Type | Should -Be 'limiteRepo'
    }
}

# Integrazione di D51 (2026-11-24): l'override della soglia dalla vista, valido fino al reset, e il bypass della sola riserva.
Describe 'Get-SogliaQuotaEffettiva: soglia e bypass che valgono adesso' {
    BeforeAll {
        $script:Now = '2026-11-24T10:00:00Z'
        $script:Base = @{ weeklyQuotaThreshold = 0.70 }
        function script:New-Override($Threshold = 0.85, $Ignore = $false, $Fino = '2026-11-27T10:00:00Z') {
            @{ threshold = $Threshold; ignoreReserve = $Ignore; fino = $Fino; set = '2026-11-24T09:00:00Z' }
        }
    }
    It 'senza override vale limiti.json' {
        $e = Get-EffectiveQuotaThreshold $script:Base @{} $script:Now
        $e.Threshold | Should -Be 0.70; $e.IgnoreReserve | Should -BeFalse; $e.DaOverride | Should -BeFalse; $e.Override | Should -Be 'nessuno'
        (Get-EffectiveQuotaThreshold $script:Base $null $script:Now).Override | Should -Be 'nessuno'
    }
    It 'un override valido alza la soglia fino al reset' {
        $e = Get-EffectiveQuotaThreshold $script:Base (script:New-Override 0.85) $script:Now
        $e.Threshold | Should -Be 0.85; $e.DaOverride | Should -BeTrue; $e.Override | Should -Be 'valido'
        (ConvertTo-DataUtc $e.Fino) | Should -Be ([datetime]::Parse('2026-11-27T10:00:00Z').ToUniversalTime())
    }
    It 'il tetto 0.95 e incluso, e 0.05 e il minimo' {
        (Get-EffectiveQuotaThreshold $script:Base (script:New-Override 0.95) $script:Now).Threshold | Should -Be 0.95
        (Get-EffectiveQuotaThreshold $script:Base (script:New-Override 0.05) $script:Now).Threshold | Should -Be 0.05
    }
    It 'oltre 0.95 o sotto 0.05 l override si ignora per intero, anche il bypass' {
        foreach ($s in 0.96, 1.0, 0.04, -1) {
            $e = Get-EffectiveQuotaThreshold $script:Base (script:New-Override $s $true) $script:Now
            $e.Threshold | Should -Be 0.70; $e.IgnoreReserve | Should -BeFalse; $e.Override | Should -Be 'fuoriRange'
        }
    }
    It 'scaduto (adesso >= fino) vale limiti.json' {
        foreach ($when in '2026-11-27T10:00:00Z', '2026-11-28T00:00:00Z') {
            $e = Get-EffectiveQuotaThreshold $script:Base (script:New-Override 0.85 $true) $when
            $e.Threshold | Should -Be 0.70; $e.IgnoreReserve | Should -BeFalse; $e.Override | Should -Be 'scaduto'
        }
    }
    It 'illeggibile (errore di lettura, fino mancante, tipi sbagliati) vale limiti.json' {
        foreach ($o in @{ error = 'json rotto' }, @{ threshold = 0.9; ignoreReserve = $false }, (script:New-Override 'alta'), (script:New-Override 0.9 'si'), (script:New-Override 0.9 $false 'non-una-data')) {
            $e = Get-EffectiveQuotaThreshold $script:Base $o $script:Now
            $e.Threshold | Should -Be 0.70; $e.IgnoreReserve | Should -BeFalse; $e.Override | Should -Be 'illeggibile'
        }
    }
    It 'il bypass senza soglia lascia quella di limiti.json' {
        $e = Get-EffectiveQuotaThreshold $script:Base (script:New-Override $null $true) $script:Now
        $e.Threshold | Should -Be 0.70; $e.DaOverride | Should -BeFalse; $e.IgnoreReserve | Should -BeTrue
    }
}

Describe 'Get-BloccoQuota: override e bypass (D51, 2026-11-24)' {
    BeforeAll {
        function script:New-CtxQuota($Quota, $Override = $null) {
            @{ Quota = $Quota; Now = '2026-11-24T10:00:00Z'; Limits = @{ weeklyQuotaThreshold = 0.70 }; OverrideQuota = $Override }
        }
        $script:Usage = @{ sevenDay = @{ utilization = 0.75; resetsAt = '2026-11-27T10:00:00Z' } }
        $script:Fino = '2026-11-27T10:00:00Z'
    }
    It 'senza override la riserva blocca' {
        (Get-QuotaBlock (script:New-CtxQuota $script:Usage)).Cause | Should -Be 'riserva'
    }
    It 'una soglia alzata sopra l uso sblocca; sotto l uso blocca ancora, con la soglia effettiva' {
        Get-QuotaBlock (script:New-CtxQuota $script:Usage @{ threshold = 0.80; ignoreReserve = $false; fino = $script:Fino }) | Should -BeNullOrEmpty
        $b = Get-QuotaBlock (script:New-CtxQuota $script:Usage @{ threshold = 0.72; ignoreReserve = $false; fino = $script:Fino })
        $b.Cause | Should -Be 'riserva'; $b.Threshold | Should -Be 0.72
    }
    It 'con il bypass la riserva non blocca' {
        Get-QuotaBlock (script:New-CtxQuota $script:Usage @{ threshold = $null; ignoreReserve = $true; fino = $script:Fino }) | Should -BeNullOrEmpty
    }
    It 'con il bypass la pausa dopo il limite di token blocca lo stesso' {
        $q = @{ pauseUntil = '2026-11-24T12:00:00Z'; sevenDay = $script:Usage.sevenDay }
        $b = Get-QuotaBlock (script:New-CtxQuota $q @{ threshold = $null; ignoreReserve = $true; fino = $script:Fino })
        $b.Cause | Should -Be 'limite'
    }
    It 'un override scaduto non sblocca' {
        (Get-QuotaBlock (script:New-CtxQuota $script:Usage @{ threshold = 0.9; ignoreReserve = $true; fino = '2026-11-24T09:00:00Z' })).Cause | Should -Be 'riserva'
    }
    It 'Get-RiepilogoQuota: uso, soglia, bypass e blocco per la vista; i comandi servono un reset futuro' {
        $r = Get-QuotaSummary (script:New-CtxQuota $script:Usage @{ threshold = 0.72; ignoreReserve = $false; fino = $script:Fino })
        $r.Usage | Should -Be 0.75; $r.Threshold | Should -Be 0.72; $r.DaOverride | Should -BeTrue; $r.CanSet | Should -BeTrue
        $r.Block.Cause | Should -Be 'riserva'
        $r = Get-QuotaSummary (script:New-CtxQuota @{})
        $r.Threshold | Should -Be 0.70; $r.Usage | Should -BeNullOrEmpty; $r.CanSet | Should -BeFalse; $r.Block | Should -BeNullOrEmpty
    }
}

Describe 'Get-OverrideSogliaQuota: il comando POST /soglia (D51, 2026-11-24)' {
    BeforeAll {
        $script:Now = '2026-11-24T10:00:00Z'
        $script:Reset = '2026-11-27T10:00:00.0000000Z'
        $script:Quota = @{ sevenDay = @{ utilization = 0.75; resetsAt = $script:Reset } }
        function script:Assign($Parameters, $Current = @{}, $Quota = $script:Quota) { Get-QuotaThresholdOverride $Parameters $Quota $Current $script:Now }
    }
    It 'scrive soglia, fino al reset di quota.json e quando l ha impostata' {
        $r = script:Assign @{ threshold = '0.85' }
        $r.Outcome | Should -Be 'ok'
        $r.Override.threshold | Should -Be 0.85; $r.Override.ignoreReserve | Should -BeFalse
        (ConvertTo-DataUtc $r.Override.fino) | Should -Be (ConvertTo-DataUtc $script:Reset)
        (ConvertTo-DataUtc $r.Override.set) | Should -Be (ConvertTo-DataUtc $script:Now)
    }
    It 'il range e quello che esporta il riepilogo: fuori rifiuta, ai bordi accetta' {
        $q = Get-QuotaSummary @{ Quota = $script:Quota; Now = $script:Now; Limits = @{ weeklyQuotaThreshold = 0.70 } }
        $q.MinThreshold | Should -Be 0.05; $q.MaxThreshold | Should -Be 0.95
        foreach ($v in '0.96', '1', '0.04', '-0.5', 'abc') { (script:Assign @{ threshold = $v }).Outcome | Should -Be 'errore' }
        (script:Assign @{ threshold = '0.96' }).Message | Should -Match '5% e 95%'
        (script:Assign @{ threshold = "$($q.MaxThreshold)" }).Outcome | Should -Be 'ok'
        (script:Assign @{ threshold = "$($q.MinThreshold)" }).Outcome | Should -Be 'ok'
    }
    It 'soglia vuota o null toglie la soglia alzata e lascia il bypass' {
        $c = (script:Assign @{ ignoreReserve = '1'; threshold = '0.8' }).Override
        $o = (script:Assign @{ threshold = 'null' } $c).Override
        $o.threshold | Should -BeNullOrEmpty; $o.ignoreReserve | Should -BeTrue
    }
    It 'un parametro assente lascia com e quello dell override ancora valido' {
        $c = (script:Assign @{ threshold = '0.8' }).Override
        $c = (script:Assign @{ ignoreReserve = '1' } $c).Override
        $c.threshold | Should -Be 0.8; $c.ignoreReserve | Should -BeTrue
        (script:Assign @{ ignoreReserve = '0' } $c).Override.ignoreReserve | Should -BeFalse
    }
    It 'un override di un reset precedente non si porta dietro: riparte da zero' {
        $old = @{ threshold = 0.9; ignoreReserve = $true; fino = '2026-11-20T10:00:00Z'; set = '2026-11-19T10:00:00Z' }
        $o = (script:Assign @{ threshold = '0.8' } $old).Override
        $o.threshold | Should -Be 0.8; $o.ignoreReserve | Should -BeFalse
    }
    It 'ignoreReserve accetta solo 1/0/true/false' {
        (script:Assign @{ ignoreReserve = 'forse' }).Outcome | Should -Be 'errore'
        (script:Assign @{ ignoreReserve = 'true' }).Outcome | Should -Be 'ok'
    }
    It 'senza parametri da impostare rifiuta' {
        (script:Assign @{}).Outcome | Should -Be 'errore'
        (script:Assign @{ altro = '1' }).Outcome | Should -Be 'errore'
        (script:Assign $null).Outcome | Should -Be 'errore'
    }
    It 'senza resetsAt noto (o gia passato) in quota.json rifiuta con un messaggio chiaro' {
        foreach ($q in @{}, @{ sevenDay = @{ utilization = 0.7 } }, @{ sevenDay = @{ utilization = 0.7; resetsAt = '2026-11-24T09:00:00Z' } }, $null) {
            $r = script:Assign @{ threshold = '0.8' } @{} $q
            $r.Outcome | Should -Be 'errore'; $r.Message | Should -Match 'reset settimanale non e noto'; $r.Override | Should -BeNullOrEmpty
        }
    }
    It 'ripristina da ok con override nullo, anche senza resetsAt' {
        $r = script:Assign @{ ripristina = '1' } @{} @{}
        $r.Outcome | Should -Be 'ok'; $r.Override | Should -BeNullOrEmpty
    }
}

# D52, gruppo 3: le card della funzionalita fanno il loro giro fino a In feature branch. La card di chiusura non c'e ancora
# (il comando che la crea e spento), quindi le istantanee si costruiscono a mano con Funzionalita.
Describe 'D52: le card della funzionalita' {
    BeforeAll {
        # Funzionalita come la porta l'istantanea. StatoChiusura e il nome ADO dello stato della card di chiusura (qui si passa la chiave
        # di stati.json); Ramo nullo = il ramo della funzionalita non e ancora su origin.
        function script:Set-FeatureGroup($i, [string]$ClosingState = 'inDevelopment', $Branch = 'feature/f7-la-funzione', [string]$FeatureState = 'featureActive', [bool]$IsClosing = $false) {
            # la destinazione salvata nello stato e quella che CreaWorktree lascia: da li in poi decide lei (il ramo della funzionalita)
            $i.CardState.destination = if ($Branch) { $Branch } else { 'feature/f7-la-funzione' }
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'La funzione'; State = $script:States.$FeatureState; Tag = @(); Area = 'DevOps.Agents\AI\Stime' }
                Closing = 22; Siblings = @([pscustomobject]@{ Id = 100; State = (script:Name 'readyToDevelop'); Tag = @(); Type = 'User Story' })
                Branch = $Branch; IsClosing = $IsClosing; ClosingState = (script:Name $ClosingState)
            }
            $i
        }
        function script:New-FeaturePredecessor([int]$Id, [string]$Key, $ParentId = $null, $PrId = $null, $Folder = $null) {
            [pscustomobject]@{ Id = $Id; State = (script:Name $Key); prId = $PrId; folder = $Folder; ParentId = $ParentId }
        }
        function script:Get-Az($i) { @(Get-Actions -Snapshot $i -Context (script:New-Context)) }
        function script:Add-ActivePr($i, [string]$Validation = 'verde') {
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = $Validation; BuildId = 58; UrlLog = $null }; $i
        }
        function script:Add-CompletedPr($i) {
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }; $i
        }
        function script:Clear-LocalBranch($i) { $i.CardState.branch = $null; $i.CardState.folder = $null; $i }
    }

    Context 'Ready to develop (punto 1)' {
        It 'senza ramo e con la Feature New: crea il ramo, il worktree dalla base, attiva la Feature, sposta e lancia dev' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'readyToDevelop') -Branch $null -FeatureState 'featureNew'
            $az = script:Get-Az $i
            script:Test-Actions $az @(
                @{ Type = 'CreaRamoFunzionalita'; FeatureId = 7 }
                @{ Type = 'CreaWorktree' }
                @{ Type = 'AggiornaFeature'; FeatureId = 7; State = 'featureActive' }
                @{ Type = 'SpostaCard'; State = 'inDevelopment' }
                @{ Type = 'LanciaSessione'; Role = 'dev' })
            # la base non si sa ancora (il ramo lo crea l'azione prima): la chiave c'e e vuota, la riempie chi esegue
            $az[1].Contains('Base') | Should -BeTrue
            $az[1]['Base'] | Should -BeNullOrEmpty
        }

        It 'con il ramo su origin e la Feature gia Active: solo il worktree dal ramo della funzionalita' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'readyToDevelop')
            script:Test-Actions (script:Get-Az $i) @(
                @{ Type = 'CreaWorktree'; Base = 'feature/f7-la-funzione' }
                @{ Type = 'SpostaCard'; State = 'inDevelopment' }
                @{ Type = 'LanciaSessione'; Role = 'dev' })
        }

        It 'una card isolata non cambia: CreaWorktree senza la chiave Base' {
            $az = script:Get-Az (script:New-Snapshot 'readyToDevelop')
            $az[0].Type | Should -Be 'CreaWorktree'
            $az[0].Contains('Base') | Should -BeFalse
            @($az | Where-Object { $_.Type -in 'CreaRamoFunzionalita', 'AggiornaFeature' }).Count | Should -Be 0
        }

        It 'la card di chiusura non e una card della funzionalita: niente ramo da creare, niente worktree, la Feature non la attiva (gruppo 4)' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'readyToDevelop') -Branch $null -FeatureState 'featureNew' -IsClosing $true
            @(script:Get-Az $i | Where-Object { $_.Type -in 'CreaWorktree', 'CreaRamoFunzionalita', 'AggiornaFeature' }).Count | Should -Be 0
        }

        It 'una lettura della funzionalita fallita ferma la card: nessuna azione, e un motivo con il testo dell errore (stato <K>)' -ForEach @(
            @{ K = 'new' }, @{ K = 'readyToDevelop' }, @{ K = 'inDevelopment' }, @{ K = 'inReview' }, @{ K = 'readyToMerge' }, @{ K = 'inFeatureBranch' }
        ) {
            $i = script:New-Snapshot $K
            $i.FeatureGroup = @{ Error = 'ADO non risponde' }
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions | Where-Object { $_.Type -ne 'LanciaMentore' }).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'funzionalitaIllegibile'
            Format-QueueReason $d.Reason | Should -BeLike '*ADO non risponde*'
        }
    }

    Context 'In review, revisione superata (punto 4)' {
        It 'una card della funzionalita va in Ready to merge, anche se il componente ha un deploy in Test' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'inReview'); script:Set-Session $i 'reviewer' 'superata'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
        }
        It 'la stessa card isolata va in Deploying to test' {
            $i = script:New-Snapshot 'inReview'; script:Set-Session $i 'reviewer' 'superata'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
    }

    Context 'Ready to merge (punto 5)' {
        It 'con la card di chiusura in <S> la PR non si completa: nessuna azione e il motivo attesaCollaudoFunzionalita' -ForEach @(
            @{ S = 'deployingToTest' }, @{ S = 'automatedTest' }, @{ S = 'humanTest' }, @{ S = 'readyToMerge' }
        ) {
            $i = script:Add-ActivePr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState $S)
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'attesaCollaudoFunzionalita'
            Format-QueueReason $d.Reason | Should -BeLike '*#22*'
        }

        It 'con la card di chiusura fuori dalla prova (<S>) la PR si completa' -ForEach @(
            @{ S = 'draft' }, @{ S = 'readyToDevelop' }, @{ S = 'inDevelopment' }, @{ S = 'inReview' }, @{ S = 'readyToRelease' }
        ) {
            $i = script:Add-ActivePr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState $S)
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            script:Test-Actions $d.Actions @(@{ Type = 'CompletaPr' })
            $d.Reason | Should -BeNullOrEmpty
        }

        It 'a PR completata la card va In feature branch, anche con la chiusura in prova (il lavoro e gia nel ramo)' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState 'automatedTest')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'inFeatureBranch' })
        }

        It 'una card isolata a PR completata va ancora in develop: Ready to deploy (test) (D61)' {
            $i = script:Add-CompletedPr (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'readyToDeployTest' })
        }

        It 'una PR in conflitto con il ramo della funzionalita torna a dev anche mentre la chiusura e in prova' {
            $i = script:Add-ActivePr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState 'automatedTest') 'conflitti'
            $az = script:Get-Az $i
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[1].Reason | Should -Be 'conflitti'
        }
    }

    Context 'In feature branch (punto 6)' {
        It 'con il worktree e la PR completata lo toglie; con la chiusura ancora in lavorazione la card resta dov e' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RimuoviWorktree' })
        }
        It 'con il worktree ma senza la PR completata non lo toglie: nessuna azione e un motivo con il testo' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest'
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'inFeatureSenzaPrUnita'
            Format-QueueReason $d.Reason | Should -BeLike '*PR*'
        }
        It 'senza il worktree e con la chiusura ancora in lavorazione non fa niente e non e un blocco' {
            $i = script:Clear-LocalBranch (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest')
            $i.CardState.prId = 9
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason | Should -BeNullOrEmpty
        }
        It 'la chiusura in Draft con tutte le sorelle unite: nessuna azione e il motivo chiusuraInBozza, con il gesto e la card di chiusura' {
            $i = script:Clear-LocalBranch (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'draft')
            $i.CardState.prId = 9
            $i.FeatureGroup.Siblings = @([pscustomobject]@{ Id = 100; State = (script:Name 'inFeatureBranch'); Tag = @(); Type = 'User Story' }, [pscustomobject]@{ Id = 101; State = (script:Name 'readyToRelease'); Tag = @(); Type = 'Bug' })
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'chiusuraInBozza'
            $d.Reason.Closing | Should -Be 22
            $d.Reason.ManualAction | Should -Be 'sposta la card #22 in New'
            $d.Reason.Role | Should -BeNullOrEmpty
            Format-QueueReason $d.Reason | Should -BeLike '*#22*Draft*'
        }
        It 'la chiusura in Draft ma con una sorella non ancora unita, o gia in New: nessun motivo' -ForEach @(
            @{ S = 'draft'; Other = 'readyToDevelop' }, @{ S = 'new'; Other = 'inFeatureBranch' }
        ) {
            $i = script:Clear-LocalBranch (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState $S)
            $i.FeatureGroup.Siblings = @([pscustomobject]@{ Id = 100; State = (script:Name 'inFeatureBranch'); Tag = @(); Type = 'User Story' }, [pscustomobject]@{ Id = 101; State = (script:Name $Other); Tag = @(); Type = 'User Story' })
            (Get-Decision -Snapshot $i -Context (script:New-Context)).Reason | Should -BeNullOrEmpty
        }
        It 'il motivo chiusuraInBozza non nasconde il lavoro: con il worktree e la PR completata la card lo toglie' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'draft')
            $i.FeatureGroup.Siblings = @([pscustomobject]@{ Id = 100; State = (script:Name 'inFeatureBranch'); Tag = @(); Type = 'User Story' })
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            script:Test-Actions @($d.Actions) @(@{ Type = 'RimuoviWorktree' })
            $d.Reason | Should -BeNullOrEmpty
        }
        It 'D61: con la chiusura in Ready to deploy (test) la card la segue li, non in Ready to release' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'readyToDeployTest')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RimuoviWorktree' }, @{ Type = 'SpostaCard'; State = 'readyToDeployTest' })
        }
        It 'D61: in Ready to deploy (test) segue la chiusura: aspetta finche la chiusura aspetta, poi Ready to release (<S>)' -ForEach @(
            @{ S = 'readyToDeployTest'; Activity = @() }, @{ S = 'readyToRelease'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToRelease' }) }, @{ S = 'closed'; Activity = @(@{ Type = 'SpostaCard'; State = 'readyToRelease' }) }
        ) {
            $i = script:Clear-LocalBranch (script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'readyToDeployTest' 'inFeatureBranch' 'u-titolare') -ClosingState $S)); $i.CardState.prId = 9
            script:Test-Actions @(Get-Actions -Snapshot $i -Context (script:New-Context)) $Activity
        }
        It 'con la chiusura in <S> la card passa in Ready to release (dopo aver tolto il worktree, se c e)' -ForEach @(
            @{ S = 'readyToRelease' }, @{ S = 'releasing' }, @{ S = 'closed' }
        ) {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState $S)
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RimuoviWorktree' }, @{ Type = 'SpostaCard'; State = 'readyToRelease' })
            $null = script:Clear-LocalBranch $i; $i.CardState.prId = 9
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'readyToRelease' })
        }
        It 'un task aperto (si legge solo finche c e il worktree) non riporta indietro la card: un solo avviso, una volta' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest')
            script:Set-Task $i @{ 61 = 'aperto' }
            $az = @(script:Get-Az $i)
            $az.Count | Should -Be 2
            $az[0].Type | Should -Be 'RimuoviWorktree'
            $az[1].Type | Should -Be 'Avvisa'
            $az[1].Who | Should -Be 'titolare'
            $az[1].Text | Should -BeLike '*card nuova della funzionalita*'
            $i.CardState.notices = @($az[1].Key)
            @(script:Get-Az $i).Count | Should -Be 1
        }
        It 'senza funzionalita valida (Feature rimossa, chiusura tolta) non fa niente: un motivo che dice cosa fare, e il worktree resta' {
            $i = script:Add-CompletedPr (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare')
            $i.CardState.destination = 'feature/f7-la-funzione'
            $i.FeatureGroup = $null
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'funzionalitaPerduta'
            Format-QueueReason $d.Reason | Should -BeLike '*feature/f7-la-funzione*'
        }
        It 'una card isolata trascinata a mano In feature branch non perde il worktree: un motivo' {
            $i = script:Add-CompletedPr (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare')
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'funzionalitaPerduta'
        }
    }

    Context 'la destinazione salvata decide dopo il worktree (correzioni al gruppo 3)' {
        It 'una card isolata gia con la PR verso develop, legata dopo a una Feature, resta isolata: In review superata va in Deploying to test' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'inReview'); script:Set-Session $i 'reviewer' 'superata'
            $i.CardState.destination = $null
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
        It 'la stessa card in Ready to merge a PR completata va in Ready to deploy (test), non In feature branch' {
            $i = script:Add-CompletedPr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState 'automatedTest')
            $i.CardState.destination = $null
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'readyToDeployTest' })
        }
        It 'e non aspetta il collaudo di una funzionalita che non e la sua' {
            $i = script:Add-ActivePr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState 'automatedTest')
            $i.CardState.destination = $null
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CompletaPr' })
        }
        It 'con la destinazione sul ramo della funzionalita e la funzionalita sparita (<K>): nessuna azione e il motivo funzionalitaPerduta, mai il percorso isolato' -ForEach @(
            @{ K = 'inDevelopment' }, @{ K = 'inReview' }, @{ K = 'deployingToTest' }, @{ K = 'automatedTest' }, @{ K = 'humanTest' }, @{ K = 'readyToMerge' }
        ) {
            $i = script:New-Snapshot $K 'inReview' 'u-titolare'
            $i.CardState.destination = 'feature/f7-la-funzione'
            $i.FeatureGroup = $null
            script:Set-Session $i 'reviewer' 'superata'
            if ($K -eq 'readyToMerge') { $null = script:Add-CompletedPr $i }
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions | Where-Object { $_.Type -ne 'LanciaMentore' }).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'funzionalitaPerduta'
            Format-QueueReason $d.Reason | Should -BeLike '*feature/f7-la-funzione*'
        }
        It 'una PR in conflitto nomina la destinazione vera' {
            $i = script:Add-ActivePr (script:Set-FeatureGroup (script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare') -ClosingState 'draft') 'conflitti'
            @(script:Get-Az $i)[0].Reason | Should -BeLike '*feature/f7-la-funzione*'
        }
    }

    Context 'presa in carico (punto 7)' {
        It 'una card In feature branch senza stato locale passa da AdottaCard (che salva il prId e non ricrea il worktree)' {
            $i = script:Clear-LocalBranch (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest')
            $i.CardState.destination = $null
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'AdottaCard'; Base = 'feature/f7-la-funzione' })
        }
        It 'con il prId salvato non si riadotta' {
            $i = script:Clear-LocalBranch (script:Set-FeatureGroup (script:New-Snapshot 'inFeatureBranch' 'readyToMerge' 'u-titolare') -ClosingState 'automatedTest')
            $i.CardState.prId = 9
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'AdottaCard' }).Count | Should -Be 0
        }
    }

    Context 'predecessori (punto 8)' {
        It 'una sorella In feature branch della stessa Feature e unita: la card parte (<K>)' -ForEach @(@{ K = 'new' }, @{ K = 'readyToDevelop' }) {
            $i = script:Set-FeatureGroup (script:New-Snapshot $K)
            $i.Predecessors = @(script:New-FeaturePredecessor 50 'inFeatureBranch' 7)
            @(script:Get-Az $i).Count | Should -BeGreaterThan 0
            (Get-Decision -Snapshot $i -Context (script:New-Context)).Reason | Should -BeNullOrEmpty
        }
        It 'un predecessore In feature branch di un altra Feature non e unito: la card aspetta' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'readyToDevelop')
            $i.Predecessors = @(script:New-FeaturePredecessor 50 'inFeatureBranch' 8)
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
        }
        It 'un predecessore In feature branch senza padre non e unito' {
            $i = script:Set-FeatureGroup (script:New-Snapshot 'readyToDevelop')
            $i.Predecessors = @(script:New-FeaturePredecessor 50 'inFeatureBranch' $null)
            (Get-Decision -Snapshot $i -Context (script:New-Context)).Reason.Type | Should -Be 'predecessori'
        }
        It 'una card isolata con un predecessore In feature branch aspetta: unita vuol dire in develop' {
            $i = script:New-Snapshot 'readyToDevelop'
            $i.Predecessors = @(script:New-FeaturePredecessor 50 'inFeatureBranch' 7)
            $d = Get-Decision -Snapshot $i -Context (script:New-Context)
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
        }
        It 'Test-PredecessoreUnito: In feature branch conta solo con la stessa Feature, le altre regole non cambiano' {
            $p = script:New-FeaturePredecessor 50 'inFeatureBranch' 7
            Test-MergedPredecessor $script:States $p 7 | Should -BeTrue
            Test-MergedPredecessor $script:States $p 8 | Should -BeFalse
            Test-MergedPredecessor $script:States $p | Should -BeFalse
            Test-MergedPredecessor $script:States (script:New-FeaturePredecessor 51 'closed') 7 | Should -BeTrue
            Test-MergedPredecessor $script:States (script:New-FeaturePredecessor 52 'inDevelopment' 7) 7 | Should -BeFalse
        }
    }
}

# D52, gruppo 4: la card di chiusura. Non ha worktree: lo stato locale ha come ramo quello della funzionalita, come destinazione
# develop e la cartella vuota. Aspetta le sorelle, apre la PR ramo della funzionalita -> develop, prova il ramo in Test e lo
# unisce in develop solo se e quello che ha provato.
Describe 'D52: la card di chiusura (gruppo 4)' {
    BeforeAll {
        # La chiusura come la porta l'istantanea: Sorelle e una tabella id -> chiave di stato. Id della chiusura: 100 (quello di New-Ist).
        function script:Set-Closing($i, $Siblings = @{ 51 = 'inFeatureBranch' }, $Branch = 'feature/f7-la-funzione', [string]$FeatureState = 'featureActive', [bool]$WithBranch = $true) {
            $i.CardState.branch = if ($WithBranch) { $Branch } else { $null }
            $i.CardState.folder = $null
            $i.CardState.destination = 'develop'
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'La funzione'; State = $script:States.$FeatureState; Tag = @(); Area = 'x' }
                Closing = 100
                Siblings = @($Siblings.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ Id = [int]$_; State = (script:Name $Siblings[$_]); Tag = @(); Type = 'User Story' } })
                Branch = $Branch; IsClosing = $true; ClosingState = $i.Card.State
            }
            $i
        }
        function script:Get-Az($i, $c = (script:New-Context)) { , @(Get-Actions -Snapshot $i -Context $c) }
        function script:Get-Dec($i, $c = (script:New-Context)) { Get-Decision -Snapshot $i -Context $c }
        function script:Add-Pr($i, [string]$Validation = 'verde', [string]$Commit = 'c-testa', [string]$State = 'active') {
            $i.Pr = [pscustomobject]@{ Id = 3; State = $State; Validation = $Validation; BuildId = 58; UrlLog = 'https://ado/build/58'; LastCommit = $Commit }; $i
        }
        # il run del deploy in Test valido per l'ingresso (rev 7), con il commit su cui e girato
        function script:Add-Run($i, [string]$Outcome = 'succeeded', [string]$Commit = 'c-testa', [string]$State = 'completed') {
            $i.CardState.runId = 9; $i.CardState.runAfterRevision = 7
            $i.Run = [pscustomobject]@{ State = $State; Outcome = $Outcome; Url = 'https://ado/build/9'; SourceVersion = $Commit }; $i
        }
        function script:New-ClosingIn([string]$Key, $Siblings = @{ 51 = 'inFeatureBranch' }) {
            script:Set-Closing (script:New-Snapshot $Key 'readyToDevelop' 'u-titolare') $Siblings
        }
        function script:Get-NonMentorActions($d) { @(@($d.Actions) | Where-Object { $_.Type -ne 'LanciaMentore' }) }
        function script:New-SiblingFeatureGroup($i) {
            $i.CardState.destination = 'feature/f7-la-funzione'
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'x'; State = $script:States.featureActive; Tag = @(); Area = 'x' }
                Closing = 22; Siblings = @(); Branch = 'feature/f7-la-funzione'; IsClosing = $false; ClosingState = (script:Name 'draft')
            }
            $i
        }
    }

    Context 'l attesa delle sorelle (punto 1)' {
        It 'senza sorelle: nessuna azione e il motivo senzaSorelle, con il ruolo di chi prendera la card (<K>)' -ForEach @(
            @{ K = 'new'; R = 'responsabile' }, @{ K = 'readyToDevelop'; R = $null }
        ) {
            $i = script:Set-Closing (script:New-Snapshot $K) @{}
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'senzaSorelle'
            $d.Reason.Role | Should -Be $R
            Format-QueueReason $d.Reason | Should -BeLike '*sorelle*'
        }
        It 'con una sorella non unita (<S>) aspetta: motivo predecessori con la sorella, ruolo per stato (<K>)' -ForEach @(
            @{ K = 'new'; S = 'readyToMerge'; R = 'responsabile' }, @{ K = 'readyToDevelop'; S = 'inDevelopment'; R = $null }, @{ K = 'readyToDevelop'; S = 'readyToDevelop'; R = $null }, @{ K = 'new'; S = 'draft'; R = 'responsabile' }
        ) {
            $i = script:Set-Closing (script:New-Snapshot $K) @{ 51 = $S; 52 = 'inFeatureBranch' }
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
            $d.Reason.Role | Should -Be $R
            @($d.Reason.Predecessors).Id | Should -Be @(51)
            Format-QueueReason $d.Reason | Should -BeLike '*#51*'
            Format-QueueReason $d.Reason | Should -BeLike '*sorelle*'
        }
        It 'una sorella In feature branch, Ready to release, Releasing o Closed e unita: in New parte il responsabile (<S>)' -ForEach @(
            @{ S = 'inFeatureBranch' }, @{ S = 'readyToRelease' }, @{ S = 'releasing' }, @{ S = 'closed' }
        ) {
            $i = script:Set-Closing (script:New-Snapshot 'new') @{ 51 = $S }
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'nuova' })
        }
        It 'una sorella Removed non aspetta e non conta come sorella: la composizione di Get-ComposizioneFunzionalita la lascia fuori' {
            $children = @(
                [pscustomobject]@{ Id = 100; State = (script:Name 'new'); Tag = @($script:States.tagClosing); Type = 'User Story' }
                [pscustomobject]@{ Id = 51; State = (script:Name 'inFeatureBranch'); Tag = @(); Type = 'User Story' }
                [pscustomobject]@{ Id = 52; State = (script:Name 'removed'); Tag = @(); Type = 'User Story' })
            $i = script:Set-Closing (script:New-Snapshot 'new') @{}
            $i.FeatureGroup.Siblings = @((Get-FeatureGroupComposition $script:States $children).Siblings)
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile' })
            # e se la Removed e l unica, e come non avere sorelle
            $i.FeatureGroup.Siblings = @((Get-FeatureGroupComposition $script:States @($children[0], $children[2])).Siblings)
            (script:Get-Dec $i).Reason.Type | Should -Be 'senzaSorelle'
        }
        It 'anche i predecessori veri (link Predecessor) contano, oltre alle sorelle' {
            $i = script:Set-Closing (script:New-Snapshot 'readyToDevelop') @{ 51 = 'inFeatureBranch' }
            $i.Predecessors = @([pscustomobject]@{ Id = 80; State = (script:Name 'inDevelopment'); prId = $null; folder = 'C:/wt/80'; ParentId = $null })
            $d = script:Get-Dec $i
            $d.Reason.Type | Should -Be 'predecessori'
            @($d.Reason.Predecessors).Id | Should -Be @(80)
        }
    }

    Context 'il ritorno indietro (punto 2)' {
        It 'in <K> con una sorella non unita torna in Ready to develop, con il numero della sorella nel motivo' -ForEach @(
            @{ K = 'deployingToTest' }, @{ K = 'automatedTest' }, @{ K = 'humanTest' }, @{ K = 'readyToMerge' }
        ) {
            $i = script:New-ClosingIn $K @{ 51 = 'inFeatureBranch'; 52 = 'readyToMerge' }
            $az = script:Get-Az $i
            $az.Count | Should -Be 1
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].State | Should -Be 'readyToDevelop'
            $az[0].Reason | Should -BeLike '*#52*'
            $az[0].Reason | Should -Not -BeLike '*#51*'
        }
        It 'con tutte le sorelle unite non torna indietro' {
            $i = script:Add-Run (script:New-ClosingIn 'automatedTest')
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'RiportaIndietro' }).Count | Should -Be 0
        }
        It 'dagli altri stati (<K>) non si tocca: Ready to develop aspetta, Ready to release e gia unita' -ForEach @(
            @{ K = 'readyToDevelop' }, @{ K = 'readyToRelease' }
        ) {
            $i = script:New-ClosingIn $K @{ 51 = 'readyToMerge' }
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'RiportaIndietro' }).Count | Should -Be 0
        }
        It 'in Human test in on-hold mentre una sorella entra nel ramo: in on-hold non fa niente; al primo giro senza on-hold torna indietro' {
            $i = script:New-ClosingIn 'humanTest' @{ 51 = 'inFeatureBranch'; 53 = 'readyToMerge' }
            $i.Card.Tag += $script:States.tagOnHold
            $i.CardState.onHoldFor = 'limite'
            $d = script:Get-Dec $i
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'onHold'
            # la persona toglie l'on-hold
            $i.Card.Tag = @($script:States.tagAgents)
            $az = script:Get-Az $i
            $return = @($az | Where-Object { $_.Type -eq 'RiportaIndietro' })
            $return.Count | Should -Be 1
            $return[0].State | Should -Be 'readyToDevelop'
            $return[0].Reason | Should -BeLike '*#53*'
        }
    }

    Context 'New (punto 3)' {
        It 'con le sorelle unite parte il responsabile come per ogni card in New' {
            script:Test-Actions (script:Get-Az (script:New-ClosingIn 'new')) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'nuova' })
        }
    }

    Context 'Ready to develop (punto 4)' {
        It 'senza il ramo salvato lo imposta dalla funzionalita, e basta: niente worktree, niente PR in questo giro' {
            $i = script:Set-Closing (script:New-Snapshot 'readyToDevelop') -WithBranch $false
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'ImpostaRamoChiusura'; Branch = 'feature/f7-la-funzione' })
        }
        It 'senza il ramo salvato e senza il ramo su origin va in attesa: la chiusura non sa quale ramo provare' {
            $i = script:Set-Closing (script:New-Snapshot 'readyToDevelop') -WithBranch $false
            $i.FeatureGroup.Branch = $null
            $az = @(script:Get-Az $i)
            $az.Count | Should -BeGreaterThan 0
            @($az | Where-Object { $_.Type -in 'CreaWorktree', 'CreaRamoFunzionalita', 'ApriPr', 'ImpostaRamoChiusura' }).Count | Should -Be 0
        }
        It 'con il ramo salvato e senza PR apre la PR, senza worktree' {
            $i = script:New-ClosingIn 'readyToDevelop'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'ApriPr' })
        }
        It 'il limite di card in sviluppo per repo non la ferma: non sviluppa niente' {
            $c = script:New-Context; $c.InDevelopmentByRepo = @{ 'Acme.AI' = @(200, 201) }
            $i = script:New-ClosingIn 'readyToDevelop'
            script:Test-Actions (script:Get-Az $i $c) @(@{ Type = 'ApriPr' })
        }
        It 'con la PR verde va in Deploying to test' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
        It 'con la PR scaduta rilancia le validazioni scadute' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'scaduta'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RilanciaScadute' })
        }
        It 'con la PR in corso aspetta senza azioni e senza motivo' {
            $d = script:Get-Dec (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'inCorso')
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason | Should -BeNullOrEmpty
        }
        It 'con la PR in conflitto con develop e la Bug allinea-develop gia fatta (gruppo 5): nessuna azione e il motivo conflittiFunzionalita con il ramo e la destinazione' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti'
            $i.CardState.doneAlignments = @('c-testa')
            $i.FeatureGroup.Siblings = @($i.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 70; State = (script:Name 'inFeatureBranch'); Tag = @('agents', 'allinea-develop'); Type = 'Bug' }
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'conflittiFunzionalita'
            $d.Reason.Role | Should -BeNullOrEmpty
            Format-QueueReason $d.Reason | Should -BeLike '*feature/f7-la-funzione*develop*'
        }
        It 'con la PR rossa e la build gia gestita dal responsabile (gruppo 5): nessuna azione e il motivo ciRossaFunzionalita, con gli errori della build' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa'
            $i.CardState.handledCiFailure = 58
            $i.BuildErrors = "Passo 'Run tests' fallito.`nFailed A.Test_due [39 s]"
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
            Format-QueueReason $d.Reason | Should -BeLike '*Failed A.Test_due*'
            Format-QueueReason $d.Reason | Should -Not -Match "`n"
        }
        It 'con la PR verde ma un altra card dello stesso componente in Test aspetta: motivo limiteTest, senza ruolo, nessuna azione' {
            $c = script:New-Context; $c.InTestByComponent = @{ stime = @(200) }
            $d = script:Get-Dec (script:Add-Pr (script:New-ClosingIn 'readyToDevelop')) $c
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'limiteTest'
            $d.Reason.Role | Should -BeNullOrEmpty
        }
        It 'senza deploy in Test (no-test-deploy) il limite dei posti in Test non c entra' {
            $c = script:New-Context; $c.InTestByComponent = @{ stime = @(200) }
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop'); $i.Card.Tag += $script:States.tagNoTestDeploy
            script:Test-Actions (script:Get-Az $i $c) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
    }

    Context 'Test: task aggiunto e no-test-deploy (punto 5)' {
        It 'non ha reviewer: senza revisione superata non torna indietro, il deploy parte' {
            script:Test-Actions (script:Get-Az (script:New-ClosingIn 'deployingToTest')) @(@{ Type = 'AccodaDeployTest'; Revision = 7 })
        }
        It 'con no-test-deploy va dritta in Ready to merge (<K>)' -ForEach @(@{ K = 'deployingToTest' }, @{ K = 'automatedTest' }, @{ K = 'humanTest' }) {
            $i = script:New-ClosingIn $K; $i.Card.Tag += $script:States.tagNoTestDeploy
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
        }
    }

    Context 'Deploying to test (punto 6)' {
        It 'il deploy porta rev e parametri scelti; il ramo lo prende chi esegue dallo stato, che e quello della funzionalita' {
            $az = script:Get-Az (script:New-ClosingIn 'deployingToTest')
            $az[0].Type | Should -Be 'AccodaDeployTest'
            @($az[0].Parameters) | Should -Be @('deployStime')
        }
        It 'un altra card dello stesso componente gia in Test: torna in Ready to develop, non In review (non ha reviewer)' {
            $c = script:New-Context; $c.InTestByComponent = @{ stime = @(200) }
            $az = script:Get-Az (script:New-ClosingIn 'deployingToTest') $c
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].State | Should -Be 'readyToDevelop'
        }
        It 'run in corso: aspetta' {
            $i = script:Add-Run (script:New-ClosingIn 'deployingToTest') -Outcome $null -State 'inProgress'
            (script:Get-Az $i).Count | Should -Be 0
        }
        It 'run riuscito: sempre Automated test, anche con human-test (umana: <Umana>)' -ForEach @(@{ Human = $false }, @{ Human = $true }) {
            $i = script:Add-Run (script:New-ClosingIn 'deployingToTest')
            if ($Human) { $i.Card.Tag += $script:States.tagHumanTest }
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = 'automatedTest' })
        }
        It 'run fallito con passi di build o test falliti e la build gia gestita dal responsabile (gruppo 5): nessuna azione e il motivo ciRossaFunzionalita con gli errori e il link al run' {
            $i = script:Add-Run (script:New-ClosingIn 'deployingToTest') 'failed'
            $i.CardState.handledCiFailure = 9
            $i.BuildErrors = "Passo 'Build' fallito.`nerror CS1002"
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
            Format-QueueReason $d.Reason | Should -BeLike '*error CS1002*'
            Format-QueueReason $d.Reason | Should -BeLike '*https://ado/build/9*'
        }
        It 'run fallito senza passi di build o test falliti: l on-hold di oggi (D32), che passa prima dal responsabile' {
            $i = script:Add-Run (script:New-ClosingIn 'deployingToTest') 'failed'
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'AvviaPassataAttesa' }).Count | Should -Be 1
            $az[-1].Type | Should -Be 'LanciaSessione'
            $az[-1].Reason | Should -Be 'attesa'
            script:Set-PassDone $i
            $az = script:Get-Az $i
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Reason | Should -BeLike 'deploy in Test fallito*'
        }
    }

    Context 'Automated test e Human test (punti 7 e 8)' {
        It 'collaudo superata: Ready to merge; con human-test, Human test (umana: <Umana>)' -ForEach @(@{ Human = $false; Destination = 'readyToMerge' }, @{ Human = $true; Destination = 'humanTest' }) {
            $i = script:New-ClosingIn 'automatedTest'
            if ($Human) { $i.Card.Tag += $script:States.tagHumanTest }
            script:Set-Session $i 'collaudatore' 'superata'; $i.CardState.lastSession['collaudatore']['start'] = '2026-11-02T09:00:00Z'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'SpostaCard'; State = $Destination })
        }
        It 'collaudo respinto: il responsabile con il motivo collaudoRespinto, come oggi' {
            $i = script:New-ClosingIn 'automatedTest'
            script:Set-Session $i 'collaudatore' 'respinta' 'il campo non si salva'; $i.CardState.lastSession['collaudatore']['start'] = '2026-11-02T09:00:00Z'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'collaudoRespinto' })
        }
        It 'senza collaudo parte il collaudatore, e il lancio dice che serve il worktree in sola lettura della chiusura' {
            $az = script:Get-Az (script:New-ClosingIn 'automatedTest')
            script:Test-Actions $az @(@{ Type = 'LanciaSessione'; Role = 'collaudatore'; Reason = 'collaudo' })
            $az[0]['WorktreeClosing'] | Should -BeTrue
        }
        It 'la ripresa del collaudatore della chiusura (on-hold tolto, o dopo la quota) porta lo stesso marcatore: il worktree si rinnova a ogni lancio' -ForEach @(@{ Target = 'sessione' }, @{ Target = 'quota' }) {
            $i = script:New-ClosingIn 'automatedTest'
            script:Set-Session $i 'collaudatore' $null; $i.CardState.lastSession['collaudatore']['end'] = $null
            $i.CardState.onHoldFor = $Target
            $az = script:Get-Az $i
            $az[-1].Type | Should -Be 'LanciaSessione'
            $az[-1].Reason | Should -Be 'ripresa'
            $az[-1]['WorktreeClosing'] | Should -BeTrue
        }
        It 'la ripresa di una card isolata non porta WorktreeChiusura' {
            $i = script:New-InTest; script:Set-State $i 'automatedTest'
            script:Set-Session $i 'collaudatore' $null; $i.CardState.lastSession['collaudatore']['end'] = $null
            $i.CardState.onHoldFor = 'sessione'
            $az = script:Get-Az $i
            $az[-1].Reason | Should -Be 'ripresa'
            $az[-1].Contains('WorktreeClosing') | Should -BeFalse
        }
        It 'un lancio di una card isolata non porta WorktreeChiusura' {
            $i = script:New-Snapshot 'automatedTest' 'deployingToTest' 'u-titolare'
            script:Set-Session $i 'dev' 'fatto' -End '2026-11-02T10:00:00Z'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
            $az = script:Get-Az $i
            $az[0].Type | Should -Be 'LanciaSessione'
            $az[0].Contains('WorktreeClosing') | Should -BeFalse
        }
        It 'Human test: l avviso a Titolare senza commenti, il responsabile con il commento di una persona, come oggi' {
            $i = script:New-ClosingIn 'humanTest'; $i.Card.Tag += $script:States.tagHumanTest
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'Avvisa' })
            $i.Comments = @([pscustomobject]@{ Id = 1; Author = 'Anna'; Text = 'Il filtro non funziona' })
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'verificaInTest' })
        }
    }

    Context 'Ready to merge (punto 9)' {
        It 'con il commit della PR uguale a quello del deploy completa la PR' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'verde' 'c1'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CompletaPr' })
        }
        It 'con il commit diverso (il ramo e cambiato dopo il deploy) torna in Ready to develop, con il motivo' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'verde' 'c2'
            $az = script:Get-Az $i
            $az.Count | Should -Be 1
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].State | Should -Be 'readyToDevelop'
            $az[0].Reason | Should -BeLike '*ramo della funzionalita e cambiato dopo il deploy*'
        }
        It 'senza il run del deploy (non si sa su che commit e stato provato) non completa: torna indietro' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToMerge') 'verde' 'c1'
            (script:Get-Az $i)[0].Type | Should -Be 'RiportaIndietro'
        }
        It 'senza test (no-test-deploy) non c e un deploy da confrontare: completa' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToMerge') 'verde' 'c1'; $i.Card.Tag += $script:States.tagNoTestDeploy
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CompletaPr' })
        }
        It 'con la PR scaduta rilancia le validazioni, con la PR in corso aspetta' {
            $base = script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1'
            script:Test-Actions (script:Get-Az (script:Add-Pr $base 'scaduta' 'c1')) @(@{ Type = 'RilanciaScadute' })
            (script:Get-Az (script:Add-Pr $base 'inCorso' 'c1')).Count | Should -Be 0
        }
        It 'con la PR in conflitto con develop e la Bug allinea-develop gia fatta (gruppo 5): nessuna azione e il motivo conflittiFunzionalita, niente dev' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'conflitti' 'c1'
            $i.CardState.doneAlignments = @('c1')
            $i.FeatureGroup.Siblings = @($i.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 70; State = (script:Name 'inFeatureBranch'); Tag = @('agents', 'allinea-develop'); Type = 'Bug' }
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'conflittiFunzionalita'
        }
        It 'a PR completata: Ready to deploy (test) e la Feature Resolved, da chiudere con la card' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToMerge') 'assente' 'c2' 'completed'
            script:Test-Actions (script:Get-Az $i) @(
                @{ Type = 'SpostaCard'; State = 'readyToDeployTest' }
                @{ Type = 'AggiornaFeature'; FeatureId = 7; State = 'featureResolved'; ToClose = $true })
        }
        It 'a PR completata non guarda il commit: il merge e fatto' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'assente' 'c9' 'completed'
            (script:Get-Az $i)[0].State | Should -Be 'readyToDeployTest'
        }
        It 'il ramo e andato avanti dopo il deploy (una sorella nuova): il vincolo del commit ferma il merge anche con tutte le sorelle unite' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge' @{ 51 = 'inFeatureBranch'; 53 = 'inFeatureBranch' }) 'succeeded' 'c1') 'verde' 'c-nuovo'
            $az = script:Get-Az $i
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].Reason | Should -BeLike '*cambiato dopo il deploy*'
        }
    }

    Context 'Ready to release: la Feature Resolved si riprova se non e passata' {
        It 'con la Feature Resolved ma non ricordata nello stato (stato locale perso) la riscrive, per ricordarla' {
            $i = script:Add-Pr (script:Set-Closing (script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare') @{ 51 = 'inFeatureBranch' } -FeatureState 'featureResolved') 'assente' 'c2' 'completed'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'AggiornaFeature'; FeatureId = 7; State = 'featureResolved'; ToClose = $true })
        }
        It 'una Feature Closed non si tocca, ricordata o no' {
            $i = script:Add-Pr (script:Set-Closing (script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare') @{ 51 = 'inFeatureBranch' } -FeatureState 'featureClosed') 'assente' 'c2' 'completed'
            (script:Get-Az $i).Count | Should -Be 0
        }
        It 'con la Feature ancora Active la card in Ready to release la riscrive Resolved' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToRelease') 'assente' 'c2' 'completed'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'AggiornaFeature'; FeatureId = 7; State = 'featureResolved'; ToClose = $true })
        }
        It 'con il worktree in sola lettura ancora li lo toglie, senza cancellare il ramo salvato: serve a leggere la PR (Chiusura)' {
            $i = script:Add-Pr (script:Set-Closing (script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare') @{ 51 = 'inFeatureBranch' } -FeatureState 'featureResolved') 'assente' 'c2' 'completed'
            $i.CardState.featureToClose = 7; $i.CardState.folder = 'C:/wt/card-22'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RimuoviWorktree'; Closing = $true })
        }
        It 'con la Feature gia Resolved o Closed non fa niente: senza worktree niente RimuoviWorktree (<F>)' -ForEach @(@{ F = 'featureResolved' }, @{ F = 'featureClosed' }) {
            $i = script:Add-Pr (script:Set-Closing (script:New-Snapshot 'readyToRelease' 'readyToMerge' 'u-titolare') @{ 51 = 'inFeatureBranch' } -FeatureState $F) 'assente' 'c2' 'completed'
            $i.CardState.featureToClose = 7
            (script:Get-Az $i).Count | Should -Be 0
        }
    }

    Context 'presa in carico e percorso' {
        It 'una chiusura senza stato locale (<K>) non passa da AdottaCard: imposta il ramo, senza worktree' -ForEach @(
            @{ K = 'deployingToTest' }, @{ K = 'automatedTest' }, @{ K = 'humanTest' }, @{ K = 'readyToMerge' }
        ) {
            $i = script:New-ClosingIn $K
            $i.CardState.branch = $null; $i.CardState.destination = $null
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'ImpostaRamoChiusura'; Branch = 'feature/f7-la-funzione' })
        }
        It 'la chiusura con il ramo salvato non e mai perduta: la destinazione e develop' {
            $i = script:Add-Run (script:New-ClosingIn 'automatedTest')
            (script:Get-Dec $i).Reason.Type | Should -Not -Be 'funzionalitaPerduta'
        }
        It 'una sorella (card della funzionalita) non cambia: crea il worktree dalla base, come prima' {
            $i = script:New-SiblingFeatureGroup (script:New-Snapshot 'readyToDevelop')
            @(script:Get-Az $i | ForEach-Object { $_.Type }) | Should -Contain 'CreaWorktree'
        }
    }

    Context 'i due difetti noti' {
        It 'i conflitti che restano dopo dev nominano la destinazione vera, non develop' {
            $i = script:New-SiblingFeatureGroup (script:New-Snapshot 'inDevelopment'); script:Set-Session $i 'dev' 'fatto'
            $i.CardState.lastSession['dev']['reason'] = 'conflitti'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null }
            script:Set-PassDone $i
            $az = script:Get-Az $i
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Reason | Should -BeLike '*con feature/f7-la-funzione dopo*'
        }
        It 'per una card isolata il testo dice develop' {
            $i = script:New-Snapshot 'inDevelopment'; script:Set-Session $i 'dev' 'fatto'
            $i.CardState.lastSession['dev']['reason'] = 'conflitti'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'conflitti'; BuildId = $null; UrlLog = $null }
            script:Set-PassDone $i
            (script:Get-Az $i)[-1].Reason | Should -BeLike '*con develop dopo*'
        }
    }
}

# D52, gruppo 4, correzioni dopo la revisione: la CI rossa contro l'infrastruttura, il commit verificato, il ritorno per commit diverso,
# la presa in carico della card di chiusura in Ready to release.
Describe 'D52: la card di chiusura, correzioni dopo la revisione' {
    BeforeAll {
        function script:Set-Closing($i, $Siblings = @{ 51 = 'inFeatureBranch' }, $Branch = 'feature/f7-la-funzione', [string]$FeatureState = 'featureActive', [bool]$WithBranch = $true) {
            $i.CardState.branch = if ($WithBranch) { $Branch } else { $null }
            $i.CardState.folder = $null
            $i.CardState.destination = 'develop'
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'La funzione'; State = $script:States.$FeatureState; Tag = @(); Area = 'x' }
                Closing = 100
                Siblings = @($Siblings.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ Id = [int]$_; State = (script:Name $Siblings[$_]); Tag = @(); Type = 'User Story' } })
                Branch = $Branch; IsClosing = $true; ClosingState = $i.Card.State
            }
            $i
        }
        function script:Get-Az($i, $c = (script:New-Context)) { , @(Get-Actions -Snapshot $i -Context $c) }
        function script:Get-Dec($i, $c = (script:New-Context)) { Get-Decision -Snapshot $i -Context $c }
        function script:Add-Pr($i, [string]$Validation = 'verde', [string]$Commit = 'c-testa', [string]$State = 'active') {
            $i.Pr = [pscustomobject]@{ Id = 3; State = $State; Validation = $Validation; BuildId = 58; UrlLog = 'https://ado/build/58'; LastCommit = $Commit }; $i
        }
        function script:Add-Run($i, [string]$Outcome = 'succeeded', [string]$Commit = 'c-testa', [string]$State = 'completed') {
            $i.CardState.runId = 9; $i.CardState.runAfterRevision = 7
            $i.Run = [pscustomobject]@{ State = $State; Outcome = $Outcome; Url = 'https://ado/build/9'; SourceVersion = $Commit }; $i
        }
        function script:New-ClosingIn([string]$Key, $Siblings = @{ 51 = 'inFeatureBranch' }) {
            script:Set-Closing (script:New-Snapshot $Key 'readyToDevelop' 'u-titolare') $Siblings
        }
    }

    Context 'la CI rossa contro l infrastruttura (punto 4)' {
        It 'validazione della PR rossa senza errori di codice: un rilancio, e il contatore dei rilanci lo conta' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RilanciaValidazione' })
        }
        It 'ancora rossa dopo il rilancio: on-hold con il motivo (dopo la passata del responsabile)' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa'
            $i.CardState.retries = 1
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'RilanciaValidazione' }).Count | Should -Be 0
            script:Set-PassDone $i
            $az = script:Get-Az $i
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Reason | Should -BeLike '*senza errori di codice*'
        }
        It 'con errori di codice non si rilancia: attesa con il suo motivo (build gia gestita dal responsabile, gruppo 5), e il rilancio non conta' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa'
            $i.CardState.handledCiFailure = 58
            $i.BuildErrors = "Passo 'Run tests' fallito.`nFailed A.Test_due"
            $d = script:Get-Dec $i
            @($d.Actions | Where-Object { $_.Type -ne 'LanciaMentore' }).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
        }
        It 'run di deploy fallito senza errori di codice: l on-hold di sempre (D32), non un motivo di CI rossa' {
            $i = script:Add-Run (script:New-ClosingIn 'deployingToTest') 'failed'
            script:Set-PassDone $i
            $az = script:Get-Az $i
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Reason | Should -BeLike 'deploy in Test fallito*'
        }
    }

    Context 'il commit verificato (punto 3)' {
        It 'CompletaPr porta la testa della PR letta nell istantanea: la card di chiusura' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'verde' 'c1'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CompletaPr'; Commit = 'c1' })
        }
        It 'CompletaPr porta la testa della PR letta nell istantanea: una card isolata' {
            $i = script:New-Snapshot 'readyToMerge' 'automatedTest' 'u-titolare'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'active'; Validation = 'verde'; BuildId = 58; UrlLog = $null; LastCommit = 'c7' }
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CompletaPr'; Commit = 'c7' })
        }
    }

    Context 'il ritorno per commit diverso (punto 5)' {
        BeforeEach {
            $script:IMerge = { param($commitReturn = $null) $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'verde' 'c2'; $i.CardState.commitReturn = $commitReturn; $i }
        }
        It 'il primo ritorno salva la testa della PR con cui e tornata' {
            $az = script:Get-Az (& $script:IMerge)
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].Commit | Should -Be 'c2'
        }
        It 'il secondo ritorno per la stessa testa: on-hold con il motivo, non un altro giro' {
            $i = & $script:IMerge 'c2'
            script:Set-PassDone $i
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'RiportaIndietro' }).Count | Should -Be 0
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Reason | Should -BeLike '*c2*'
        }
        It 'una testa diversa da quella dell ultimo ritorno e un giro nuovo: torna indietro e salva la nuova' {
            $az = script:Get-Az (& $script:IMerge 'c0')
            $az[0].Type | Should -Be 'RiportaIndietro'
            $az[0].Commit | Should -Be 'c2'
        }
        It 'tolto l on-hold da una persona il ricordo del ritorno si azzera: la card riprova' {
            $i = & $script:IMerge 'c2'
            $i.CardState.onHoldFor = 'limite'
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'RiportaIndietro' }).Count | Should -Be 1
        }
    }

    Context 'Ready to release senza stato locale (punto 8)' {
        It 'la card di chiusura imposta il ramo dalla PR collegata (il ramo della funzionalita e gia cancellato dal merge)' {
            $i = script:New-ClosingIn 'readyToRelease'
            $i.CardState.branch = $null; $i.CardState.destination = $null
            $i.FeatureGroup.Branch = $null
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'ImpostaRamoChiusura'; FromLinkedPr = $true })
        }
    }

    Context 'senza il ramo della funzionalita (punto 10)' {
        It 'e proprio un MettiInAttesa con quel motivo, non un altra azione' {
            $i = script:Set-Closing (script:New-Snapshot 'readyToDevelop') -WithBranch $false
            $i.FeatureGroup.Branch = $null
            script:Set-PassDone $i
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
            $az[0].Reason | Should -BeLike '*ramo della funzionalita non c e su origin*'
        }
    }
}

# D52, gruppo 5: le correzioni. Il responsabile della card di chiusura scrive la correzione (un commento con la marca), lo smistatore
# ne fa una Bug figlia della Feature; la CI rossa e i conflitti con develop portano a una correzione o a una Bug allinea-develop.
Describe 'D52: le correzioni della card di chiusura (gruppo 5)' {
    BeforeAll {
        function script:Set-Closing($i, $Siblings = @{ 51 = 'inFeatureBranch' }, $Branch = 'feature/f7-la-funzione') {
            $i.CardState.branch = $Branch
            $i.CardState.folder = $null
            $i.CardState.destination = 'develop'
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'La funzione'; State = $script:States.featureActive; Tag = @(); Area = 'x' }
                Closing = 100
                Siblings = @($Siblings.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ Id = [int]$_; State = (script:Name $Siblings[$_]); Tag = @(); Type = 'User Story' } })
                Branch = $Branch; IsClosing = $true; ClosingState = $i.Card.State
            }
            $i
        }
        function script:Get-Az($i, $c = (script:New-Context)) { , @(Get-Actions -Snapshot $i -Context $c) }
        function script:Get-Dec($i, $c = (script:New-Context)) { Get-Decision -Snapshot $i -Context $c }
        function script:Add-Pr($i, [string]$Validation = 'verde', [string]$Commit = 'c-testa', [string]$State = 'active') {
            $i.Pr = [pscustomobject]@{ Id = 3; State = $State; Validation = $Validation; BuildId = 58; UrlLog = 'https://ado/build/58'; LastCommit = $Commit }; $i
        }
        function script:Add-Run($i, [string]$Outcome = 'succeeded', [string]$Commit = 'c-testa', [string]$State = 'completed') {
            $i.CardState.runId = 9; $i.CardState.runAfterRevision = 7
            $i.Run = [pscustomobject]@{ State = $State; Outcome = $Outcome; Url = 'https://ado/build/9'; SourceVersion = $Commit }; $i
        }
        function script:New-ClosingIn([string]$Key, $Siblings = @{ 51 = 'inFeatureBranch' }) {
            script:Set-Closing (script:New-Snapshot $Key 'readyToDevelop' 'u-titolare') $Siblings
        }
        function script:Get-NonMentorActions($d) { @(@($d.Actions) | Where-Object { $_.Type -ne 'LanciaMentore' }) }
        # il commento di correzione come lo scrive card.ps1 correzione (prefisso e firma di Add-CardCommento)
        function script:New-CorrectionCommentEntry([int]$Id, [string]$Kind = 'tecnico', [string]$Title = 'Il totale non somma') {
            $body = ConvertTo-CorrectionCommentText -Type $Kind -Title $Title -Description 'Il totale ignora le righe scontate.'
            [pscustomobject]@{ Id = $Id; Author = 'x'; When = '2026-11-02T11:00:00Z'; Text = "[responsabile] $body`n`n— scritto da Claude (responsabile)" }
        }
        function script:Set-CiErrors($i) { $i.BuildErrors = "Passo 'Run tests' fallito.`nFailed A.Test_due [39 s]"; $i }
        # una card della funzionalita (non la chiusura) della Feature 7
        function script:New-SiblingFeatureGroup($i) {
            $i.CardState.destination = 'feature/f7-la-funzione'
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'x'; State = $script:States.featureActive; Tag = @(); Area = 'x' }
                Closing = 22; Siblings = @(); Branch = 'feature/f7-la-funzione'; IsClosing = $false; ClosingState = (script:Name 'draft')
            }
            $i
        }
    }

    Context 'CreaCorrezione: la marca del responsabile diventa una Bug' {
        BeforeEach {
            # collaudo respinto e responsabile che ha finito: e la correzione che il suo brief gli fa scrivere
            $script:I = script:New-ClosingIn 'automatedTest'
            script:Set-Session $script:I 'collaudatore' 'respinta' 'il filtro non somma' -End '2026-11-02T10:00:00Z'
            script:Set-Session $script:I 'responsabile' 'fatto' '' -End '2026-11-02T11:30:00Z'
            $script:I.CardState.lastSession.responsabile.reason = 'collaudoRespinto'
        }

        It 'la correzione tecnica scritta e nuova: CreaCorrezione con la chiave del commento, la natura, il titolo e la Feature, da sola' {
            $script:I.AllComments = @(script:New-CorrectionCommentEntry 55)
            script:Test-Actions (script:Get-Az $script:I) @(@{ Type = 'CreaCorrezione'; Key = '55'; Kind = 'tecnico'; Title = 'Il totale non somma'; FeatureId = 7; Closing = 100 })
            (script:Get-Az $script:I)[0].Description | Should -Be 'Il totale ignora le righe scontate.'
        }

        It 'stato locale vuoto (altro PC, stato perso) con il commento della Bug sulla card: la correzione non si rifa' {
            $script:I.AllComments = @((script:New-CorrectionCommentEntry 55), [pscustomobject]@{ Id = 56; Author = 'x'; When = '2026-11-02T11:31:00Z'; Text = "[smistatore] $(ConvertTo-CreatedBugCommentText -Type 'correzione' -Key '55' -Bug 300)" })
            @($script:I.CardState.Keys) | Should -Not -Contain 'doneCorrections'
            @(script:Get-Az $script:I | Where-Object { $_.Type -eq 'CreaCorrezione' }).Count | Should -Be 0
        }

        It 'la correzione di prodotto: CreaCorrezione con natura prodotto' {
            $script:I.AllComments = @(script:New-CorrectionCommentEntry 56 'prodotto' 'Quale arrotondamento')
            script:Test-Actions (script:Get-Az $script:I) @(@{ Type = 'CreaCorrezione'; Key = '56'; Kind = 'prodotto'; Title = 'Quale arrotondamento' })
        }

        It 'una correzione, una Bug: con la chiave in doneCorrections non si rifa, e vale la regola delle sorelle (la Bug nuova non e unita: torna in Ready to develop)' {
            $script:I.AllComments = @(script:New-CorrectionCommentEntry 55)
            $script:I.CardState.doneCorrections = @('55')
            $script:I.FeatureGroup.Siblings = @($script:I.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 60; State = (script:Name 'new'); Tag = @('agents'); Type = 'Bug' }
            script:Test-Actions (script:Get-Az $script:I) @(@{ Type = 'RiportaIndietro'; State = 'readyToDevelop' })
        }

        It 'fra due correzioni scritte fa solo quella non ancora fatta' {
            $script:I.AllComments = @((script:New-CorrectionCommentEntry 55), (script:New-CorrectionCommentEntry 57 'tecnico' 'Il filtro perde le righe'))
            $script:I.CardState.doneCorrections = @('55')
            script:Test-Actions (script:Get-Az $script:I) @(@{ Type = 'CreaCorrezione'; Key = '57'; Title = 'Il filtro perde le righe' })
        }

        It 'un commento con la stessa forma ma non del responsabile non e una correzione' {
            $c = script:New-CorrectionCommentEntry 55
            $c.Text = $c.Text -replace '^\[responsabile\]', '[dev]'
            $script:I.AllComments = @($c)
            @(script:Get-Az $script:I | Where-Object { $_.Type -eq 'CreaCorrezione' }).Count | Should -Be 0
        }

        It 'una card isolata non fa Bug dal commento: la correzione e solo della card di chiusura' {
            $i = script:New-Snapshot 'automatedTest'
            $i.AllComments = @(script:New-CorrectionCommentEntry 55)
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'CreaCorrezione' }).Count | Should -Be 0
        }

        It 'il giro intero: collaudo respinto, responsabile, correzione, Bug, ritorno in Ready to develop, Bug In feature branch, nuovo deploy' {
            # 1. il collaudo ha respinto: parte il responsabile
            $i = script:New-ClosingIn 'automatedTest'
            script:Set-Session $i 'collaudatore' 'respinta' 'il filtro non somma' -End '2026-11-02T10:00:00Z'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'collaudoRespinto' })
            # 2. il responsabile ha scritto la correzione ed e finito: lo smistatore crea la Bug
            script:Set-Session $i 'responsabile' 'fatto' '' -End '2026-11-02T11:30:00Z'
            $i.CardState.lastSession.responsabile.reason = 'collaudoRespinto'
            $i.AllComments = @(script:New-CorrectionCommentEntry 55)
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CreaCorrezione'; Key = '55' })
            # 3. la Bug c'e (In New, sorella non unita) e la correzione e segnata: la chiusura torna in Ready to develop
            $i.CardState.doneCorrections = @('55')
            $i.FeatureGroup.Siblings = @($i.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 60; State = (script:Name 'new'); Tag = @('agents'); Type = 'Bug' }
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'RiportaIndietro'; State = 'readyToDevelop' })
            # 4. in Ready to develop aspetta la Bug, senza azioni
            $p = script:Add-Pr (script:New-ClosingIn 'readyToDevelop' @{ 51 = 'inFeatureBranch'; 60 = 'inDevelopment' })
            $d = script:Get-Dec $p
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
            @($d.Reason.Predecessors | ForEach-Object { $_.Id }) | Should -Be @(60)
            # 5. la Bug e In feature branch: la PR (rivalidata sul commit nuovo) e verde e la chiusura va in Deploying to test
            $p = script:Add-Pr (script:New-ClosingIn 'readyToDevelop' @{ 51 = 'inFeatureBranch'; 60 = 'inFeatureBranch' }) 'verde' 'c-nuovo'
            script:Test-Actions (script:Get-Az $p) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
            # 6. nuovo deploy, dal ramo della funzionalita
            script:Test-Actions (script:Get-Az (script:New-ClosingIn 'deployingToTest' @{ 51 = 'inFeatureBranch'; 60 = 'inFeatureBranch' })) @(@{ Type = 'AccodaDeployTest' })
        }

        It 'la Bug di prodotto in Draft ferma la chiusura come una sorella non unita (la persona la porta in New)' {
            $p = script:Add-Pr (script:New-ClosingIn 'readyToDevelop' @{ 51 = 'inFeatureBranch'; 60 = 'draft' }) 'verde'
            $d = script:Get-Dec $p
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
        }

        It 'acceptanceCycles conta anche sulla chiusura: al limite non riparte il responsabile ma una persona' {
            $script:I.CardState.lastSession.Remove('responsabile'); $script:I.CardState.lastRole = 'collaudatore'
            $script:I.CardState.acceptanceCycles = [int]$script:Limits.acceptanceCycles
            script:Set-PassDone $script:I   # la passata del responsabile prima dell'on-hold e gia fatta: resta l'on-hold di sempre
            $az = script:Get-Az $script:I
            @($az | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 0
            ($az | Where-Object { $_.Type -eq 'MettiInAttesa' } | Select-Object -First 1).Reason | Should -BeLike '*collaudi respinti*'
        }
    }

    Context 'la CI rossa: il responsabile scrive la correzione' {
        It 'validazione della PR rossa con errori di codice (Ready to develop): lancia il responsabile con motivo ciRossa, errori e link come allegato, e la build' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'ciRossa'; Build = 58 })
            $az[0].Attachment | Should -BeLike '*Failed A.Test_due*'
            $az[0].Attachment | Should -BeLike '*https://ado/build/58*'
        }

        It 'una volta per build: con la build gia gestita aspetta senza azioni, con il motivo ciRossaFunzionalita' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 58
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
        }

        It 'una build nuova (altro id) lancia di nuovo il responsabile' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 57
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Reason = 'ciRossa'; Build = 58 })
        }

        It 'una persona che toglie un on-hold per la CI rossa della validazione: si rilancia la validazione, non il responsabile sulla stessa build' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 58
            $i.CardState.consecutiveCiFailures = 3
            $i.CardState.onHoldFor = 'limite'
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 0
            @($az | Where-Object { $_.Type -eq 'RilanciaValidazione' }).Count | Should -Be 1
            $az[0].Type | Should -Be 'AzzeraContatori'
        }

        It 'AzzeraContatori e la copia di Get-Decisione azzerano gli stessi campi (un elenco solo)' {
            $fields = Get-CounterFields
            foreach ($k in 'reviewCycles', 'consecutiveFailures', 'acceptanceCycles', 'retries', 'consecutiveCiFailures') { $fields[$k] | Should -Be 0 }
            foreach ($k in 'completePr', 'commitReturn', 'onHoldFor') { $fields.Contains($k) | Should -BeTrue; $fields[$k] | Should -BeNullOrEmpty }
        }

        It 'tetto alle sessioni del responsabile per la CI rossa: con consecutiveCiFailures al limite consecutiveFailures non parte, on-hold per una persona' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.consecutiveCiFailures = [int]$script:Limits.consecutiveFailures
            $az = script:Get-Az $i
            @($az | Where-Object { $_.Type -eq 'LanciaSessione' }).Count | Should -Be 0
            script:Test-Actions $az @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
            $az[0].Reason | Should -BeLike '*CI rossa*'
        }

        It 'sotto il tetto il responsabile parte ancora' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.consecutiveCiFailures = [int]$script:Limits.consecutiveFailures - 1
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Reason = 'ciRossa' })
        }

        It 'quando la CI torna verde il contatore si azzera (AzzeraCiRosse): validazione verde, o run riuscito' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'verde'
            $i.CardState.consecutiveCiFailures = 2
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'AzzeraCiRosse' }).Count | Should -Be 1
            $r = script:Add-Run (script:New-ClosingIn 'deployingToTest') 'succeeded'
            $r.CardState.consecutiveCiFailures = 1
            @(script:Get-Az $r | Where-Object { $_.Type -eq 'AzzeraCiRosse' }).Count | Should -Be 1
        }

        It 'a contatore gia a zero, o con la CI ancora rossa, non c e nessun AzzeraCiRosse' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'verde'
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'AzzeraCiRosse' }).Count | Should -Be 0
            $r = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $r.CardState.consecutiveCiFailures = 2; $r.CardState.handledCiFailure = 58
            @(script:Get-Az $r | Where-Object { $_.Type -eq 'AzzeraCiRosse' }).Count | Should -Be 0
        }

        It 'run del deploy fallito con errori di codice (Deploying to test): lancia il responsabile, con la build del run' {
            $i = script:Set-CiErrors (script:Add-Run (script:New-ClosingIn 'deployingToTest') 'failed')
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'ciRossa'; Build = 9 })
            $az[0].Attachment | Should -BeLike '*https://ado/build/9*'
        }

        It 'run del deploy fallito con la build gia gestita: aspetta, senza ripassare dall on-hold di sempre' {
            $i = script:Set-CiErrors (script:Add-Run (script:New-ClosingIn 'deployingToTest') 'failed')
            $i.CardState.handledCiFailure = 9
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
        }

        It 'Ready to merge con la PR rossa e errori di codice: stessa strada di Ready to develop, non la PR non completata' {
            $i = script:Set-CiErrors (script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'rossa' 'c1')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'LanciaSessione'; Role = 'responsabile'; Reason = 'ciRossa'; Build = 58 })
        }

        It 'Ready to merge con la PR rossa e la build gia gestita: aspetta con il motivo, senza chiedere il completamento' {
            $i = script:Set-CiErrors (script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'rossa' 'c1')
            $i.CardState.handledCiFailure = 58
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
        }

        It 'il responsabile chiude <Esito> senza una correzione scritta: on-hold per una persona con il motivo, non un attesa muta' -ForEach @(
            @{ Outcome = 'bloccato' }, @{ Outcome = 'fatto' }, @{ Outcome = 'bivio' }, @{ Outcome = 'domande' }
        ) {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 58
            script:Set-Session $i 'responsabile' $Outcome '' -End '2026-11-02T11:30:00Z'
            $i.CardState.lastSession.responsabile.reason = 'ciRossa'
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
            $az[0].Reason | Should -BeLike '*CI rossa*'
        }

        It 'prima che il responsabile abbia finito (o mai lanciato) la build gestita aspetta soltanto, senza on-hold' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 58
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'ciRossaFunzionalita'
        }

        It 'dopo il fatto del responsabile la correzione diventa una Bug, e la CI rossa non lo rilancia' {
            $i = script:Set-CiErrors (script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'rossa')
            $i.CardState.handledCiFailure = 58
            script:Set-Session $i 'responsabile' 'fatto' '' -End '2026-11-02T11:30:00Z'
            $i.CardState.lastSession.responsabile.reason = 'ciRossa'
            $i.AllComments = @(script:New-CorrectionCommentEntry 61)
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CreaCorrezione'; Key = '61'; Kind = 'tecnico' })
        }
    }

    Context 'i conflitti con develop: la Bug allinea-develop' {
        It 'PR in conflitto in Ready to develop: CreaAllineaDevelop con il ramo, la Feature e il commit di testa, da sola' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti' 'c-testa'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CreaAllineaDevelop'; FeatureId = 7; Branch = 'feature/f7-la-funzione'; Commit = 'c-testa' })
        }

        It 'PR in conflitto in Ready to merge: la stessa Bug' {
            $i = script:Add-Pr (script:Add-Run (script:New-ClosingIn 'readyToMerge') 'succeeded' 'c1') 'conflitti' 'c1'
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CreaAllineaDevelop'; FeatureId = 7; Branch = 'feature/f7-la-funzione'; Commit = 'c1' })
        }

        It 'una sola alla volta: con una Bug allinea-develop non unita la chiusura aspetta le sorelle e non ne crea un altra' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop' @{ 51 = 'inFeatureBranch'; 70 = 'inDevelopment' }) 'conflitti'
            ($i.FeatureGroup.Siblings | Where-Object { $_.Id -eq 70 }).Tag = @('agents', 'allinea-develop')
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'predecessori'
        }

        It 'la Bug fatta per quel commit e unita ma la PR risulta ancora in conflitto (la validazione non si e aggiornata): non si rifa, aspetta con il motivo' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti' 'c-testa'
            $i.CardState.doneAlignments = @('c-testa')
            $i.FeatureGroup.Siblings = @($i.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 70; State = (script:Name 'inFeatureBranch'); Tag = @('agents', 'allinea-develop'); Type = 'Bug' }
            $d = script:Get-Dec $i
            @(script:Get-NonMentorActions $d).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'conflittiFunzionalita'
        }

        It 'commit gia fatto e nessuna sorella allinea-develop viva (rimossa senza unirla): on-hold per una persona con il motivo, non un attesa muta' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti' 'c-testa'
            $i.CardState.doneAlignments = @('c-testa')
            $az = script:Get-Az $i
            script:Test-Actions $az @(@{ Type = 'MettiInAttesa'; Target = 'limite' })
            $az[0].Reason | Should -BeLike '*allinea-develop*'
        }

        It 'stato locale vuoto con il commento di allinea-develop sulla card: nessuna Bug nuova per quel commit' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti' 'c-testa'
            $i.AllComments = @([pscustomobject]@{ Id = 56; Author = 'x'; When = '2026-11-02T11:31:00Z'; Text = "[smistatore] $(ConvertTo-CreatedBugCommentText -Type 'allinea' -Key 'c-testa' -Bug 400)" })
            $i.FeatureGroup.Siblings = @($i.FeatureGroup.Siblings) + [pscustomobject]@{ Id = 70; State = (script:Name 'inFeatureBranch'); Tag = @('agents', 'allinea-develop'); Type = 'Bug' }
            @(script:Get-Az $i | Where-Object { $_.Type -eq 'CreaAllineaDevelop' }).Count | Should -Be 0
        }

        It 'la Bug allinea-develop in Ready to develop, senza task, fa partire dev dal ramo della funzionalita (senza il responsabile)' {
            $i = script:New-SiblingFeatureGroup (script:New-Snapshot 'readyToDevelop')
            $i.Card.Tag = @('agents', 'allinea-develop'); $i.Card.Type = 'Bug'
            $i.CardState.branch = $null; $i.CardState.folder = $null
            $az = script:Get-Az $i
            @($az | ForEach-Object { $_.Type }) | Should -Be @('CreaWorktree', 'SpostaCard', 'LanciaSessione')
            $az[0].Base | Should -Be 'feature/f7-la-funzione'
            $az[2].Role | Should -Be 'dev'
            $az[2].Reason | Should -Be 'pronto'
            $az[2].Task | Should -BeNullOrEmpty
        }

        It 'un commit di testa nuovo (la Bug e stata unita e il conflitto c e ancora) puo avere la sua Bug' {
            $i = script:Add-Pr (script:New-ClosingIn 'readyToDevelop') 'conflitti' 'c-nuovo'
            $i.CardState.doneAlignments = @('c-testa')
            script:Test-Actions (script:Get-Az $i) @(@{ Type = 'CreaAllineaDevelop'; Commit = 'c-nuovo' })
        }
    }
}

Describe 'D59: l ambiente Docker di collaudo al posto del deploy in Test' {
    BeforeAll {
        # Un componente con la voce collaudo: niente pipelineDeploy ne urlTest, il Test e l ambiente della card
        function script:New-AcceptanceEntry {
            [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime'
                acceptance = [pscustomobject]@{ compose = 'collaudo/stime/compose.yaml'; ports = @('WEB', 'API'); url = [pscustomobject]@{ WebApp = 'WEB'; Api = 'API' } } }
        }
        function script:New-AcceptanceSnapshot([string]$Key = 'deployingToTest') {
            $i = script:New-Snapshot $Key 'inReview' -Who 'u-titolare'
            $i.AreaEntry = script:New-AcceptanceEntry; $i.Deploy = $null
            script:Set-Session $i 'dev' 'fatto' -End '2026-11-02T10:00:00Z'
            script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
            $i
        }
        # l ambiente creato per l ingresso (rev 7) e il suo esito, nella forma del run di deploy
        function script:Add-EnvironmentRun($i, [string]$Outcome = 'succeeded', [string]$State = 'completed') {
            $i.CardState.acceptanceSlot = 1; $i.CardState.acceptanceProject = 'card-100'; $i.CardState.runAfterRevision = 7
            $i.CardState.acceptanceUrl = [ordered]@{ WebApp = 'http://localhost:21100'; Api = 'http://localhost:21101' }
            $i.Run = [pscustomobject]@{ State = $State; Outcome = $Outcome; Url = $null; Log = 'C:\dati\collaudo\card-100.log' }
            $i
        }
        function script:Get-AzAcceptance($i, $c = (script:New-Context)) { , @(Get-Actions -Snapshot $i -Context $c) }
        function script:New-EnvironmentsContext([int[]]$Others) { $c = script:New-Context; $c.AcceptanceEnvironments = @($Others); $c }
        function script:New-AcceptanceFeatureGroup($i, [bool]$IsClosing) {
            $i.CardState.destination = if ($IsClosing) { 'develop' } else { 'feature/f7-la-funzione' }
            $i.FeatureGroup = @{
                Feature = [pscustomobject]@{ Id = 7; Title = 'La funzione'; State = $script:States.featureActive; Tag = @(); Area = 'x' }
                Closing = $(if ($IsClosing) { 100 } else { 22 }); Siblings = @(); Branch = 'feature/f7-la-funzione'; IsClosing = $IsClosing; ClosingState = (script:Name 'deployingToTest')
            }
            if ($IsClosing) { $i.CardState.folder = $null }
            $i
        }
    }

    Context 'ingresso e limite' {
        It 'In review superata con la voce collaudo: va in Deploying to test (non e senza Test)' {
            $i = script:New-AcceptanceSnapshot 'inReview'
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
        It 'senza pipelineDeploy e senza collaudo la card resta senza Test (come prima)' {
            $i = script:New-AcceptanceSnapshot 'inReview'; $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime' }
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
        }
        It 'con acceptanceEnvironments card gia in Test, di qualunque componente, resta In review: motivo limiteAmbienti con le card' {
            $i = script:New-AcceptanceSnapshot 'inReview'
            $n = [int]$script:Limits.acceptanceEnvironments
            $others = @(1..$n | ForEach-Object { 200 + $_ })
            $d = Get-Decision -Snapshot $i -Context (script:New-EnvironmentsContext ($others + 100))
            @($d.Actions).Count | Should -Be 0
            $d.Reason.Type | Should -Be 'limiteAmbienti'
            $d.Reason.Role | Should -Be 'collaudatore'
            Format-QueueReason $d.Reason | Should -Be "in coda, gli ambienti di collaudo sono tutti occupati ($n/${n}: card $($others -join ', '))"
        }
        It 'un posto in meno del limite: la card passa' {
            $i = script:New-AcceptanceSnapshot 'inReview'
            $others = @(1..([int]$script:Limits.acceptanceEnvironments - 1) | ForEach-Object { 200 + $_ })
            script:Test-Actions (script:Get-AzAcceptance $i (script:New-EnvironmentsContext $others)) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
        It 'con human-test il motivo del limite non ha ruolo' {
            $i = script:New-AcceptanceSnapshot 'inReview'; $i.Card.Tag = @($script:States.tagAgents, $script:States.tagHumanTest)
            $n = [int]$script:Limits.acceptanceEnvironments
            $d = Get-Decision -Snapshot $i -Context (script:New-EnvironmentsContext (1..$n | ForEach-Object { 200 + $_ }))
            $d.Reason.Type | Should -Be 'limiteAmbienti'
            $d.Reason.Role | Should -BeNullOrEmpty
        }
        It 'il limite per componente (cardsInTestPerComponent) non conta per la voce collaudo' {
            $i = script:New-AcceptanceSnapshot 'inReview'
            $c = script:New-Context; $c.InTestByComponent = @{ stime = @(100, 8) }
            script:Test-Actions (script:Get-AzAcceptance $i $c) @(@{ Type = 'SpostaCard'; State = 'deployingToTest' })
        }
    }

    Context 'Deploying to test' {
        It 'crea l ambiente con la revisione d ingresso, senza scegliere i parametri del deploy' {
            $i = script:New-AcceptanceSnapshot; $i.Deploy = @{ Choice = @(); ReadAllowed = $true; Allowed = @() }
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'CreaAmbienteCollaudo'; Revision = 7 })
        }
        It 'la voce senza collaudo accoda ancora il deploy come prima' {
            $i = script:New-Snapshot 'deployingToTest' 'inReview' -Who 'u-titolare'
            script:Set-Session $i 'dev' 'fatto'; script:Set-Session $i 'reviewer' 'superata' -End '2026-11-03T10:00:00Z'
            (script:Get-AzAcceptance $i)[0].Type | Should -Be 'AccodaDeployTest'
        }
        It 'oltre il limite degli ambienti torna In review senza on-hold' {
            $i = script:New-AcceptanceSnapshot
            $n = [int]$script:Limits.acceptanceEnvironments
            $az = script:Get-AzAcceptance $i (script:New-EnvironmentsContext (1..$n | ForEach-Object { 200 + $_ }))
            script:Test-Actions $az @(@{ Type = 'RiportaIndietro'; State = 'inReview' })
        }
        It 'ambiente in creazione: aspetta' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot) -Outcome $null -State 'inProgress'
            (script:Get-AzAcceptance $i).Count | Should -Be 0
        }
        It 'ambiente pronto: Automated test, o Human test con il tag (umana: <Umana>)' -ForEach @(@{ Human = $false; Expected = 'automatedTest' }, @{ Human = $true; Expected = 'humanTest' }) {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot)
            if ($Human) { $i.Card.Tag += $script:States.tagHumanTest }
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'SpostaCard'; State = $Expected })
        }
        It 'ambiente non creato: on-hold deployFallito (dopo la passata del responsabile) con il log nel motivo' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot) -Outcome 'failed'
            script:Set-PassDone $i
            $az = script:Get-AzAcceptance $i
            $az[-1].Type | Should -Be 'MettiInAttesa'
            $az[-1].Target | Should -Be 'deploy'
            $az[-1].Reason | Should -Be 'ambiente di collaudo non creato, log: C:\dati\collaudo\card-100.log: sistemata la causa, togli il tag e l ambiente si ricrea'
        }
        It 'tolto il tag dopo il fallimento: si dimentica l esito e si ricrea l ambiente' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot) -Outcome 'failed'
            $i.CardState.onHoldFor = 'deploy'
            $az = script:Get-AzAcceptance $i
            @($az | ForEach-Object { $_.Type }) | Should -Contain 'AzzeraDeploy'
            $az[-1].Type | Should -Be 'CreaAmbienteCollaudo'
        }
    }

    Context 'uscita dagli stati di Test' {
        It 'una card fuori dal Test con un ambiente lo butta, come prima azione, in <Chiave>' -ForEach @(
            @{ Key = 'inReview' }, @{ Key = 'inDevelopment' }, @{ Key = 'readyToMerge' }, @{ Key = 'readyToRelease' }, @{ Key = 'closed' }, @{ Key = 'removed' }, @{ Key = 'readyToDevelop' }
        ) {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot $Key)
            $az = script:Get-AzAcceptance $i
            $az[0].Type | Should -Be 'ButtaAmbienteCollaudo'
        }
        It 'anche con l on-hold, con una sessione in corso e senza il tag degli agenti' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot 'inDevelopment'); $i.Card.Tag += $script:States.tagOnHold
            (script:Get-AzAcceptance $i)[0].Type | Should -Be 'ButtaAmbienteCollaudo'
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot 'inDevelopment'); $i.CardState.session = @{ id = 's'; role = 'dev'; pid = 1 }
            (script:Get-AzAcceptance $i)[0].Type | Should -Be 'ButtaAmbienteCollaudo'
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot 'inDevelopment'); $i.Card.Tag = @()
            (script:Get-AzAcceptance $i)[0].Type | Should -Be 'ButtaAmbienteCollaudo'
        }
        It 'nei tre stati di Test l ambiente resta: <Chiave>' -ForEach @(@{ Key = 'deployingToTest' }, @{ Key = 'automatedTest' }, @{ Key = 'humanTest' }) {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot $Key)
            @(script:Get-AzAcceptance $i | Where-Object { $_.Type -eq 'ButtaAmbienteCollaudo' }).Count | Should -Be 0
        }
        It 'senza ambiente salvato non c e niente da buttare' {
            $i = script:New-AcceptanceSnapshot 'inDevelopment'
            @(script:Get-AzAcceptance $i | Where-Object { $_.Type -eq 'ButtaAmbienteCollaudo' }).Count | Should -Be 0
        }
    }

    Context 'il collaudatore' {
        It 'riceve gli URL dell ambiente della card al posto di urlTest' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot 'automatedTest')
            $az = script:Get-AzAcceptance $i
            $az[0].Type | Should -Be 'LanciaSessione'; $az[0].Role | Should -Be 'collaudatore'
            $az[0].Attachment | Should -Match 'Ambiente di collaudo della card'
            $az[0].Attachment | Should -Match 'WebApp: http://localhost:21100'
            $az[0].Attachment | Should -Match 'Api: http://localhost:21101'
            $az[0].Attachment | Should -Not -Match 'urlTest'
        }
        It 'senza URL salvati si ferma con ESITO=bloccato' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceSnapshot 'automatedTest'); $i.CardState.acceptanceUrl = $null
            (script:Get-AzAcceptance $i)[0].Attachment | Should -Match 'ESITO=bloccato'
        }
        It 'la voce con urlTest e il deploy resta com era' {
            $i = script:New-InTest; script:Set-State $i 'automatedTest'
            (script:Get-AzAcceptance $i)[0].Attachment | Should -Be 'Ambiente di Test: https://test.example.invalid/stime'
        }
    }

    Context 'la funzionalita (D52): solo la card di chiusura ha un ambiente' {
        It 'la card di chiusura con la voce collaudo crea l ambiente dal ramo della funzionalita (azione per la card di chiusura)' {
            $i = script:New-AcceptanceFeatureGroup (script:New-AcceptanceSnapshot) $true
            $i.CardState.branch = 'feature/f7-la-funzione'
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'CreaAmbienteCollaudo'; Revision = 7; Closing = $true })
        }
        It 'una card figlia con la voce collaudo non ha ambiente: va dritta in Ready to merge' {
            $i = script:New-AcceptanceFeatureGroup (script:New-AcceptanceSnapshot 'inReview') $false
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'SpostaCard'; State = 'readyToMerge' })
        }
        It 'la chiusura che ha un ambiente pronto passa al collaudo automatico' {
            $i = script:Add-EnvironmentRun (script:New-AcceptanceFeatureGroup (script:New-AcceptanceSnapshot) $true)
            $i.CardState.branch = 'feature/f7-la-funzione'
            script:Test-Actions (script:Get-AzAcceptance $i) @(@{ Type = 'SpostaCard'; State = 'automatedTest' })
        }
    }
}

Describe 'D59: lo slot e gli URL dell ambiente di collaudo' {
    It 'Get-SlotCollaudoLibero: il piu piccolo non usato, 0 se sono tutti presi' {
        Get-FreeAcceptanceSlot @() 3 | Should -Be 1
        Get-FreeAcceptanceSlot @(1, 3) 3 | Should -Be 2
        Get-FreeAcceptanceSlot @(2, 1) 3 | Should -Be 3
        Get-FreeAcceptanceSlot @(1, 2, 3) 3 | Should -Be 0
        Get-FreeAcceptanceSlot $null 2 | Should -Be 1
    }
    It 'ConvertTo-ElencoUrlCollaudo: nome: url, da una tabella o da un oggetto riletto dallo stato; vuoto senza URL' {
        ConvertTo-AcceptanceUrlList ([ordered]@{ WebApp = 'http://h:1'; Api = 'http://h:2' }) | Should -Be "- WebApp: http://h:1`n- Api: http://h:2"
        ConvertTo-AcceptanceUrlList ('{ "WebApp": "http://h:1" }' | ConvertFrom-Json) | Should -Be '- WebApp: http://h:1'
        ConvertTo-AcceptanceUrlList $null | Should -BeNullOrEmpty
    }
}

Describe 'D61: Ready to deploy (test), in Ready to release con il deploy di develop che contiene la card' {
    BeforeAll {
        function script:Dt($i) { , @(Get-Actions -Snapshot $i -Context (script:New-Context)) }
        function script:New-Dt([bool]$Content, [bool]$ConDeploy = $true) {
            $i = script:New-Snapshot 'readyToDeployTest' 'readyToMerge' 'u-titolare'
            $i.Pr = [pscustomobject]@{ Id = 3; State = 'completed'; Validation = 'assente'; BuildId = $null; UrlLog = $null }
            $i.CardState.folder = $null; $i.CardState.branch = $null; $i.CardState.prId = 3; $i.CardState.commitMerge = 'm1'
            $i.DeployDevelop = if ($ConDeploy) { [pscustomobject]@{ Content = $Content; RunId = 900; Url = 'https://x/900' } } else { $null }
            $i
        }
    }
    It 'il deploy di develop riuscito contiene il merge: Ready to release' {
        script:Test-Actions (script:Dt (script:New-Dt $true)) @(@{ Type = 'SpostaCard'; State = 'readyToRelease' })
    }
    It 'l ultimo deploy di develop non contiene ancora il merge: aspetta' {
        script:Test-Actions (script:Dt (script:New-Dt $false)) @()
    }
    It 'nessun deploy letto (Azure DevOps non risponde, o merge non ancora noto): aspetta' {
        script:Test-Actions (script:Dt (script:New-Dt $false -ConDeploy $false)) @()
    }
    It 'con il worktree ancora presente lo toglie, e se il deploy la contiene avanza nello stesso giro' {
        $i = script:New-Dt $true; $i.CardState.folder = 'C:/wt/x'; $i.CardState.branch = 'feature/x'
        script:Test-Actions (script:Dt $i) @(@{ Type = 'RimuoviWorktree' }, @{ Type = 'SpostaCard'; State = 'readyToRelease' })
    }
    It 'un componente senza deploy in Test (niente pipelineDeploy) va dritto in Ready to release' {
        $i = script:New-Dt $false -ConDeploy $false; $i.AreaEntry = [pscustomobject]@{ repo = 'Acme.AI'; component = 'stime' }
        script:Test-Actions (script:Dt $i) @(@{ Type = 'SpostaCard'; State = 'readyToRelease' })
    }
    It 'un predecessore in Ready to deploy (test) a PR completata e worktree tolto e unito: il lavoro e in develop' {
        Test-MergedPredecessor (script:New-Context).States ([pscustomobject]@{ State = 'Ready to deploy (test)'; prId = 7; folder = $null }) | Should -BeTrue
    }
}
