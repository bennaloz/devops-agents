BeforeAll {
    # D53: i moduli che chiamano Get-Config (Card, MemoriaRepo, Sessioni) leggono impostazioni.json dalla cartella dati: non quella vera di chi lancia i test.
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    Import-Module (Join-Path $PSScriptRoot '../src/Sessioni.psm1') -Force
    $script:Fake = Join-Path $PSScriptRoot 'finti/claude-finto.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
    Set-SessionsExecutable -Path $script:Pwsh -InitialArguments @('-NoProfile', '-File', $script:Fake)

    # Avvia una sessione con il finto e aspetta che il processo finisca. Restituisce l'esito di Start-SessioneRuolo
    # e gli argomenti che il finto ha visto.
    function Invoke-Launch {
        param($Role = 'dev', $Resume = $null, $Message = 'Card 7 nel repo X.', $Data, $Events = $null, $Hold = $null, $Attachment = $null, $Task = $null,
            $ReadPat = (Join-Path $Data 'nessun-pat-lettura.txt'), $AcceptanceFile = $null, $Repo = $null, $Base = $null)
        $argv = Join-Path $Data ("argv-{0}.json" -f [guid]::NewGuid().ToString('N'))
        $env:CLAUDE_FINTO_ARGV = $argv
        if ($Events) { $env:CLAUDE_FINTO_EVENTI = $Events } else { Remove-Item Env:CLAUDE_FINTO_EVENTI -ErrorAction SilentlyContinue }
        if ($Hold) { $env:CLAUDE_FINTO_ATTESA = "$Hold" } else { Remove-Item Env:CLAUDE_FINTO_ATTESA -ErrorAction SilentlyContinue }
        try {
            $p = @{ Card = 7; Role = $Role; Message = $Message; Folder = $Data; DataFolder = $Data; ReadPatPath = $ReadPat }
            if ($Resume) { $p.Resume = $Resume }
            if ($Attachment) { $p.Attachment = $Attachment }
            if ($Task) { $p.Task = $Task }
            if ($AcceptanceFile) { $p.AcceptanceFile = $AcceptanceFile }
            if ($Repo) { $p.Repo = $Repo }
            if ($Base) { $p.Base = $Base }
            $r = Start-RoleSession @p
        }
        finally {
            Remove-Item Env:CLAUDE_FINTO_ARGV, Env:CLAUDE_FINTO_EVENTI, Env:CLAUDE_FINTO_ATTESA -ErrorAction SilentlyContinue
        }
        if (-not $Hold) {
            $proc = Get-Process -Id $r.Pid -ErrorAction SilentlyContinue
            if ($proc) { $proc | Wait-Process -Timeout 60 -ErrorAction SilentlyContinue }
        }
        $t = 0; while (-not (Test-Path $argv) -and $t -lt 100) { Start-Sleep -Milliseconds 100; $t++ }
        [pscustomobject]@{ Session = $r; Dashboard = (Get-Content -LiteralPath $argv -Raw | ConvertFrom-Json) }
    }

    function Write-Events($Path, [string[]]$Lines) { Set-Content -LiteralPath $Path -Value $Lines -Encoding utf8 }

    $script:EvInit = '{"type":"system","subtype":"init","session_id":"s1"}'
    $script:EvTool = '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"PowerShell"}]}}'
    function New-Result([string]$Text, [bool]$IsError = $false, $Denials = @(), [string]$Subtype = 'success') {
        @{
            type = 'result'; subtype = $Subtype; is_error = $IsError; result = $Text; session_id = 's1'
            num_turns = 4; duration_ms = 125000; permission_denials = @($Denials)
            usage = @{ input_tokens = 10; output_tokens = 200; cache_read_input_tokens = 3000; cache_creation_input_tokens = 400 }
        } | ConvertTo-Json -Compress -Depth 6
    }
    $script:EvDopo = '{"type":"system","subtype":"task_summary"}'
}

Describe 'Start-SessioneRuolo: riga di comando' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'contiene modello, sforzo e brief del ruolo' {
        $x = Invoke-Launch -Role 'responsabile' -Data $script:D
        $a = @($x.Dashboard.args)
        $a[0] | Should -Be '-p'
        $a[1] | Should -Be 'Card 7 nel repo X.'
        $a[$a.IndexOf('--model') + 1] | Should -Be 'opus'
        $a[$a.IndexOf('--effort') + 1] | Should -Be 'high'
        $a[$a.IndexOf('--append-system-prompt-file') + 1] | Should -Match 'ruoli[\\/]responsabile\.md$'
    }

    It '--effort e assente quando lo sforzo e null' {
        # nessun ruolo della configurazione ha oggi lo sforzo null: si prova sul costruttore degli argomenti
        $rc = [pscustomobject]@{ model = 'sonnet'; effort = $null; tools = @('Read') }
        $a = @(& (Get-Module Sessioni) { param($r) Get-ClaudeArguments -Message 'm' -ConfigRole $r -Brief 'b.md' -SessionId 's' } $rc | ForEach-Object { $_ })
        $a | Should -Not -Contain '--effort'
        $a[$a.IndexOf('--model') + 1] | Should -Be 'sonnet'
    }

    It 'D55: responsabile e dev partono con Fable come advisor' {
        foreach ($role in 'responsabile', 'dev') {
            $x = Invoke-Launch -Role $role -Data $script:D
            $a = @($x.Dashboard.args)
            $a[$a.IndexOf('--advisor') + 1] | Should -Be 'fable'
        }
    }

    It '--advisor e assente quando il ruolo non ha advisor' {
        $rc = [pscustomobject]@{ model = 'sonnet'; effort = 'medium'; tools = @('Read') }
        $a = @(& (Get-Module Sessioni) { param($r) Get-ClaudeArguments -Message 'm' -ConfigRole $r -Brief 'b.md' -SessionId 's' } $rc | ForEach-Object { $_ })
        $a | Should -Not -Contain '--advisor'
    }

    It 'dev parte con Opus a sforzo medio' {
        $x = Invoke-Launch -Role 'dev' -Data $script:D
        $a = @($x.Dashboard.args)
        $a[$a.IndexOf('--model') + 1] | Should -Be 'opus'
        $a[$a.IndexOf('--effort') + 1] | Should -Be 'medium'
    }

    It 'primo lancio: --session-id con un uuid nuovo e niente --resume' {
        $x = Invoke-Launch -Data $script:D
        $a = @($x.Dashboard.args)
        $a | Should -Not -Contain '--resume'
        $a[$a.IndexOf('--session-id') + 1] | Should -Be $x.Session.Id
        $x.Session.Id | Should -Match '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$'
        $x.Session.IsResumed | Should -BeFalse
    }

    It 'con -Riprendi c e --resume e non --session-id' {
        $id = 'aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb'
        $x = Invoke-Launch -Data $script:D -Resume $id
        $a = @($x.Dashboard.args)
        $a | Should -Not -Contain '--session-id'
        $a[$a.IndexOf('--resume') + 1] | Should -Be $id
        $x.Session.Id | Should -Be $id
        $x.Session.IsResumed | Should -BeTrue
    }

    It 'primo lancio e ripresa: stessa riga di comando, cambia solo --session-id in --resume' {
        $id = 'aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb'
        $first = Invoke-Launch -Data $script:D
        $isResumed = Invoke-Launch -Data $script:D -Resume $id
        $a = @($first.Dashboard.args); $b = @($isResumed.Dashboard.args)
        $a.Count | Should -Be $b.Count
        $ia = $a.IndexOf('--session-id'); $ib = $b.IndexOf('--resume')
        $ia | Should -Be $ib
        $a[$ia + 1] = '<ID>'; $b[$ib + 1] = '<ID>'
        $a[$ia] = '<APRI>'; $b[$ib] = '<APRI>'
        ($a -join "`n") | Should -Be ($b -join "`n")
        # stesso modo di lancio: stessa cartella, stesse variabili d'ambiente
        $isResumed.Dashboard.cwd | Should -Be $first.Dashboard.cwd
        $isResumed.Dashboard.card | Should -Be $first.Dashboard.card
    }

    It '--mcp-config arriva a claude come JSON intatto, e il messaggio multiriga con virgolette e barre pure' {
        $msg = "Card 7 nel repo `"X`".`nMotivo: C:\dir\ e `"citazione\`" fine.`n- trattino"
        $x = Invoke-Launch -Data $script:D -Message $msg
        $a = @($x.Dashboard.args)
        $a[$a.IndexOf('--mcp-config') + 1] | Should -Be '{"mcpServers":{}}'
        $a | Should -Contain '--strict-mcp-config'
        $a[1] | Should -Be $msg
    }

    It 'permessi: strumenti del ruolo senza jolly, acceptEdits, niente skip dei permessi' {
        $x = Invoke-Launch -Data $script:D
        $a = @($x.Dashboard.args)
        $i = $a.IndexOf('--allowedTools')
        $i | Should -BeGreaterThan 0
        $tools = @()
        for ($k = $i + 1; $k -lt $a.Count -and -not $a[$k].StartsWith('--'); $k++) { $tools += $a[$k] }
        $tools | Should -Contain 'PowerShell'
        $tools | Should -Contain 'Write'
        ($tools -join ' ') | Should -Not -Match '[*(]'
        $a[$a.IndexOf('--permission-mode') + 1] | Should -Be 'acceptEdits'
        $a | Should -Not -Contain '--dangerously-skip-permissions'
        $a | Should -Contain 'stream-json'
        $a | Should -Contain '--verbose'
    }

    It 'ATTREZZI_CARD e ATTREZZI_RUOLO stanno nell ambiente del processo lanciato, non in quello di chi lancia' {
        $x = Invoke-Launch -Role 'reviewer' -Data $script:D
        $x.Dashboard.card | Should -Be '7'
        $x.Dashboard.role | Should -Be 'reviewer'
        $env:ATTREZZI_CARD | Should -BeNullOrEmpty
        $env:ATTREZZI_RUOLO | Should -BeNullOrEmpty
    }

    It 'ATTREZZI_TASK arriva al processo di una sessione di task, e non resta nell ambiente di chi lancia' {
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Task 62
        $x.Dashboard.task | Should -Be '62'
        $x.Dashboard.card | Should -Be '7'
        $env:ATTREZZI_TASK | Should -BeNullOrEmpty
    }

    It 'ATTREZZI_BASE e develop se la card non dice altro (card isolata): dev e reviewer lo usano per il diff e il merge' {
        $x = Invoke-Launch -Role 'dev' -Data $script:D
        $x.Dashboard.base | Should -Be 'develop'
        $env:ATTREZZI_BASE | Should -BeNullOrEmpty
    }

    It 'ATTREZZI_BASE e il ramo di base della card (D52: il ramo della funzionalita) e non resta nell ambiente di chi lancia, che resta com era' {
        $env:ATTREZZI_BASE = 'quella-di-chi-lancia'
        try {
            $x = Invoke-Launch -Role 'reviewer' -Data $script:D -Base 'feature/f7-la-funzione'
            $x.Dashboard.base | Should -Be 'feature/f7-la-funzione'
            $env:ATTREZZI_BASE | Should -Be 'quella-di-chi-lancia'
        }
        finally { Remove-Item Env:ATTREZZI_BASE -ErrorAction SilentlyContinue }
    }

    It 'i brief di dev e reviewer leggono la base da ATTREZZI_BASE, non da un origin/develop scritto a mano' {
        $root = Join-Path $PSScriptRoot '..'
        foreach ($b in 'dev', 'reviewer') {
            $text = Get-Content -LiteralPath (Join-Path $root "ruoli/$b.md") -Raw
            $text | Should -Match 'origin/\$env:ATTREZZI_BASE' -Because "il brief $b"
            $text | Should -Not -Match 'origin/develop' -Because "il brief $b"
        }
        (Get-Content -LiteralPath (Join-Path $root 'ruoli/reviewer.md') -Raw) | Should -Match 'allinea-develop[\s\S]*remerge-diff'
    }

    It 'D52, gruppo 5: il brief di dev dice cosa fare con il tag allinea-develop (unire develop nel ramo della card), e con il motivo conflitti su quella card' {
        $text = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../ruoli/dev.md') -Raw
        $text | Should -Match 'tag `allinea-develop`'
        $text | Should -Match 'allinea-develop[\s\S]*unisci nel tuo ramo il ramo `develop` di origin'
        $text | Should -Match 'allinea-develop[\s\S]*motivo\s+`conflitti` su questa card'
    }

    It 'una sessione senza task non eredita ATTREZZI_TASK dall ambiente di chi lancia, che resta com era' {
        $env:ATTREZZI_TASK = '999'
        try {
            $x = Invoke-Launch -Role 'reviewer' -Data $script:D
            $x.Dashboard.task | Should -BeNullOrEmpty
            $env:ATTREZZI_TASK | Should -Be '999'
        }
        finally { Remove-Item Env:ATTREZZI_TASK -ErrorAction SilentlyContinue }
    }

    It 'parte dalla cartella data e scrive l uscita su sessioni\<id>.jsonl' {
        $ev = Join-Path $script:D 'ev.jsonl'
        Write-Events $ev @($script:EvInit)
        $x = Invoke-Launch -Data $script:D -Events $ev
        (Resolve-Path $x.Dashboard.cwd).Path | Should -Be (Resolve-Path $script:D).Path
        $f = Join-Path $script:D "sessioni/$($x.Session.Id).jsonl"
        Test-Path $f | Should -BeTrue
        (Get-Content $f -Raw) | Should -Match '"subtype":"init"'
    }

    It 'un ruolo sconosciuto e un errore' {
        { Start-RoleSession -Card 7 -Role 'scout' -Message 'x' -Folder $script:D -DataFolder $script:D } | Should -Throw '*scout*'
    }
}

Describe 'Get-SessionOutcome' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }
    BeforeAll {
        function New-Session($Lines, [string]$Id = 'sess-1') {
            Write-Events (Join-Path $script:D "sessioni/$Id.jsonl") $Lines
            $Id
        }
    }

    It 'su una sessione in corso: Finita falso e UltimoEvento valorizzato' {
        $id = New-Session @($script:EvInit, $script:EvTool)
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Finished | Should -BeFalse
        $e.LastEvent | Should -Not -BeNullOrEmpty
        $e.LastEvent | Should -BeOfType [datetime]
        $e.Outcome | Should -BeNullOrEmpty
    }

    It 'su una finita: esito, turni, durata e i quattro numeri di token (il result non e l ultima riga)' {
        $id = New-Session @($script:EvInit, $script:EvTool, (New-Result "Fatto.`nESITO=fatto"), $script:EvDopo)
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Finished | Should -BeTrue
        $e.Error | Should -BeFalse
        $e.Outcome | Should -Be 'fatto'
        $e.Text | Should -Match 'Fatto'
        $e.Turns | Should -Be 4
        $e.DurationMs | Should -Be 125000
        $e.TokenIn | Should -Be 10
        $e.TokenOut | Should -Be 200
        $e.CacheReads | Should -Be 3000
        $e.CacheWrites | Should -Be 400
    }

    It 'senza riga ESITO= l esito e nullo' {
        $id = New-Session @((New-Result 'Ho finito senza dire come.'))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Outcome | Should -BeNullOrEmpty
    }

    It 'con piu righe ESITO= vale l ultima' {
        $id = New-Session @((New-Result "ESITO=bivio`nripensandoci`nESITO=fatto"))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Outcome | Should -Be 'fatto'
    }

    It 'un evento finale con is_error vero da Errore vero' {
        $id = New-Session @((New-Result 'boom' $true))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Finished | Should -BeTrue
        $e.Error | Should -BeTrue
    }

    It 'comandi negati con un esito valido: la sessione non e fallita, i negati si contano per strumento' {
        # card 10: il reviewer si e visto negare una controverifica e ha concluso lo stesso con un esito valido
        $den = @(@{ tool_name = 'PowerShell'; tool_use_id = 't1'; tool_input = @{ command = 'git push' } }, @{ tool_name = 'Bash'; tool_use_id = 't2'; tool_input = @{ command = 'x' } })
        $id = New-Session @((New-Result "ESITO=fatto" $false $den))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Error | Should -BeFalse
        $e.Outcome | Should -Be 'fatto'
        @($e.Denied) | Should -Be @('PowerShell', 'Bash')
    }

    It 'comandi negati senza un esito: la sessione e fallita' {
        $den = @(@{ tool_name = 'PowerShell'; tool_use_id = 't1'; tool_input = @{ command = 'git push' } })
        $id = New-Session @((New-Result "non riesco" $false $den))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Error | Should -BeTrue
    }

    It 'un sottotipo diverso da success e un errore' {
        $id = New-Session @((New-Result 'x' $false @() 'error_max_turns'))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Error | Should -BeTrue
    }

    It 'ignora le righe che non sono JSON' {
        $id = New-Session @('rumore', $script:EvInit, (New-Result 'ESITO=fatto'))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Outcome | Should -Be 'fatto'
    }

    It 'dopo una ripresa vale l uscita piu recente della stessa sessione' {
        $id = New-Session @((New-Result 'ESITO=bivio')) 'sess-r'
        Start-Sleep -Milliseconds 50
        Write-Events (Join-Path $script:D 'sessioni/sess-r.r1.jsonl') @((New-Result 'ESITO=fatto'))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Outcome | Should -Be 'fatto'
    }

    It 'una sessione di cui non c e il file: Finita falso, nessun errore' {
        $e = Get-SessionOutcome -Id 'non-esiste' -DataFolder $script:D
        $e.Finished | Should -BeFalse
        $e.LastEvent | Should -BeNullOrEmpty
    }
}

Describe 'Start-SessioneRuolo: ripresa nello stesso file di uscita' {
    It 'la ripresa non cancella l uscita del primo lancio' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null
        $ev1 = Join-Path $d 'ev1.jsonl'; Write-Events $ev1 @((New-Result 'ESITO=bivio'))
        $ev2 = Join-Path $d 'ev2.jsonl'; Write-Events $ev2 @((New-Result 'ESITO=fatto'))
        $x = Invoke-Launch -Data $d -Events $ev1
        $y = Invoke-Launch -Data $d -Events $ev2 -Resume $x.Session.Id
        $y.Session.Id | Should -Be $x.Session.Id
        @(Get-ChildItem (Join-Path $d 'sessioni') -Filter "$($x.Session.Id)*.jsonl").Count | Should -Be 2
        (Get-SessionOutcome -Id $x.Session.Id -DataFolder $d).Outcome | Should -Be 'fatto'
    }
}

Describe 'Start-SessioneRuolo: cartella dati, strumenti, allegato' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'la cartella dati va al processo lanciato come ATTREZZI_DATI, e non resta nell ambiente di chi lancia' {
        $old = $env:ATTREZZI_DATI
        try {
            $env:ATTREZZI_DATI = $null
            $x = Invoke-Launch -Data $script:D
            $x.Dashboard.dati | Should -Be $script:D
            $env:ATTREZZI_DATI | Should -BeNullOrEmpty
        }
        finally { $env:ATTREZZI_DATI = $old }
    }

    It 'la sessione parte con AZURE_CONFIG_DIR su una cartella sua con il solo config dell organizzazione, e il valore di chi lancia torna' {
        $old = $env:AZURE_CONFIG_DIR
        try {
            $env:AZURE_CONFIG_DIR = 'C:/login-di-chi-lancia'
            $x = Invoke-Launch -Data $script:D
            $x.Dashboard.configAz | Should -BeLike (Join-Path (Join-Path $script:D 'az') '*')
            $x.Dashboard.configAz | Should -Be (Join-Path (Join-Path $script:D 'az') $x.Session.Id)
            $x.Dashboard.azConfigList | Should -Be @('config')
            $x.Dashboard.configAzFile | Should -Match '(?m)^\[defaults\]\r?\n^organization = https://\S+'
            $x.Dashboard.configAzFile | Should -Be ("[defaults]`norganization = $(Get-AdoOrganizationUrl)`n")
            $env:AZURE_CONFIG_DIR | Should -Be 'C:/login-di-chi-lancia'
        }
        finally { if ($null -eq $old) { Remove-Item Env:AZURE_CONFIG_DIR -ErrorAction SilentlyContinue } else { $env:AZURE_CONFIG_DIR = $old } }
    }

    It 'una ripresa riparte da una cartella di configurazione vuota: un az login rimasto dentro non resta' {
        $x = Invoke-Launch -Data $script:D
        Set-Content (Join-Path $x.Dashboard.configAz 'msal_token_cache.json') 'login-lasciato'
        $y = Invoke-Launch -Data $script:D -Resume $x.Session.Id
        $y.Dashboard.configAz | Should -Be $x.Dashboard.configAz
        $y.Dashboard.azConfigList | Should -Be @('config')
    }

    It 'AZURE_EXTENSION_DIR punta alle estensioni di az dell utente se ci sono, e il valore di chi lancia torna' {
        $extensions = Join-Path $HOME '.azure/cliextensions'
        $old = $env:AZURE_EXTENSION_DIR
        try {
            $env:AZURE_EXTENSION_DIR = 'C:/estensioni-di-chi-lancia'
            $x = Invoke-Launch -Data $script:D
            if (Test-Path -LiteralPath $extensions -PathType Container) { $x.Dashboard.azExtensions | Should -Be $extensions }
            else { $x.Dashboard.azExtensions | Should -BeNullOrEmpty }
            $env:AZURE_EXTENSION_DIR | Should -Be 'C:/estensioni-di-chi-lancia'
        }
        finally { if ($null -eq $old) { Remove-Item Env:AZURE_EXTENSION_DIR -ErrorAction SilentlyContinue } else { $env:AZURE_EXTENSION_DIR = $old } }
    }
    It 'il PAT in sola lettura cifrato con DPAPI va al processo lanciato in chiaro' {
        $old = $env:AZURE_DEVOPS_EXT_PAT
        try {
            $f = Join-Path $script:D 'pat-read-only.txt'
            Write-FilePat $f 'solo-lettura-cifrato'
            $x = Invoke-Launch -Data $script:D -ReadPat $f
            $x.Dashboard.adoReading | Should -Be 'solo-lettura-cifrato'
        }
        finally { $env:AZURE_DEVOPS_EXT_PAT = $old }
    }

    It 'il PAT in sola lettura va al processo lanciato come AZURE_DEVOPS_EXT_PAT, e non resta nell ambiente di chi lancia' {
        $old = $env:AZURE_DEVOPS_EXT_PAT
        try {
            $env:AZURE_DEVOPS_EXT_PAT = 'pieno-di-chi-lancia'
            $f = Join-Path $script:D 'pat-read-only.txt'
            Set-Content -LiteralPath $f -Value "  solo-lettura  `n" -NoNewline
            $x = Invoke-Launch -Data $script:D -ReadPat $f
            $x.Dashboard.adoReading | Should -Be 'solo-lettura'
            $env:AZURE_DEVOPS_EXT_PAT | Should -Be 'pieno-di-chi-lancia'
        }
        finally { $env:AZURE_DEVOPS_EXT_PAT = $old }
    }

    It 'le credenziali di collaudo vanno al collaudatore come COLLAUDO_CHIAVE, e non restano nell ambiente di chi lancia' {
        $f = Join-Path $script:D 'collaudo-repo.json'
        Set-Content -LiteralPath $f -Value '{ "utente": "prova", "password": "segreta", "tokenUrl": "https://kc.example.invalid/token" }'
        $env:COLLAUDO_RESIDUO = 'di chi lancia'
        try {
            $x = Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile $f
            @($x.Dashboard.acceptance) | Should -Be @('COLLAUDO_PASSWORD=segreta', 'COLLAUDO_TOKENURL=https://kc.example.invalid/token', 'COLLAUDO_UTENTE=prova')
            $env:COLLAUDO_UTENTE | Should -BeNullOrEmpty
            $env:COLLAUDO_RESIDUO | Should -Be 'di chi lancia'
        }
        finally { Remove-Item Env:COLLAUDO_RESIDUO -ErrorAction SilentlyContinue }
    }

    It 'il messaggio al collaudatore elenca i nomi delle variabili di collaudo, senza i valori' {
        $f = Join-Path $script:D 'collaudo-nomi.json'
        Set-Content -LiteralPath $f -Value '{ "utente": "tester-x9", "password": "changeme-x", "urlLogin": "https://kc.example.invalid/login" }'
        $x = Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile $f
        $text = @($x.Dashboard.args) -join ' '
        $text | Should -Match 'COLLAUDO_PASSWORD, COLLAUDO_URLLOGIN, COLLAUDO_UTENTE'
        $text | Should -Not -Match 'changeme|kc\.example|tester-x9'
    }

    It 'senza file delle credenziali il messaggio al collaudatore lo dice' {
        $x = Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile (Join-Path $script:D 'non-esiste.json')
        (@($x.Dashboard.args) -join ' ') | Should -Match 'nessuna credenziale di prova'
    }

    It 'un file delle credenziali malformato fa fallire il lancio senza riportarne il contenuto' {
        $f = Join-Path $script:D 'collaudo-rotto.json'
        Set-Content -LiteralPath $f -Value '{ "password": "segreta", '
        { Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile $f } | Should -Throw -ExpectedMessage '*credenziali di collaudo*'
        try { Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile $f } catch { $_.Exception.Message | Should -Not -Match 'segreta|password' }
    }

    It 'un valore non semplice nel file delle credenziali non diventa una variabile' {
        $f = Join-Path $script:D 'collaudo-annidato.json'
        Set-Content -LiteralPath $f -Value '{ "utente": "prova", "extra": { "to": 1 } }'
        $x = Invoke-Launch -Data $script:D -Role 'collaudatore' -AcceptanceFile $f
        @($x.Dashboard.acceptance) | Should -Be @('COLLAUDO_UTENTE=prova')
    }

    It 'un ruolo che non e il collaudatore non riceve credenziali di collaudo, nemmeno quelle di chi lancia' {
        $f = Join-Path $script:D 'collaudo-repo.json'
        Set-Content -LiteralPath $f -Value '{ "utente": "prova" }'
        $env:COLLAUDO_RESIDUO = 'di chi lancia'
        try {
            $x = Invoke-Launch -Data $script:D -Role 'dev' -AcceptanceFile $f
            @($x.Dashboard.acceptance).Count | Should -Be 0
        }
        finally { Remove-Item Env:COLLAUDO_RESIDUO -ErrorAction SilentlyContinue }
    }

    It 'senza il file del PAT in lettura il processo lanciato non eredita il PAT di chi lancia' {
        $old = $env:AZURE_DEVOPS_EXT_PAT
        try {
            $env:AZURE_DEVOPS_EXT_PAT = 'pieno-di-chi-lancia'
            $x = Invoke-Launch -Data $script:D -ReadPat (Join-Path $script:D 'manca.txt')
            $x.Dashboard.adoReading | Should -BeNullOrEmpty
            $env:AZURE_DEVOPS_EXT_PAT | Should -Be 'pieno-di-chi-lancia'
        }
        finally { $env:AZURE_DEVOPS_EXT_PAT = $old }
    }

    It '--tools limita gli strumenti disponibili a quelli del ruolo, come --allowedTools' {
        foreach ($role in 'responsabile', 'dev', 'reviewer') {
            $x = Invoke-Launch -Role $role -Data $script:D
            $a = @($x.Dashboard.args)
            $i = $a.IndexOf('--tools')
            $i | Should -BeGreaterThan 0 -Because $role
            $tools = @(); for ($k = $i + 1; $k -lt $a.Count -and -not $a[$k].StartsWith('--'); $k++) { $tools += $a[$k] }
            $ia = $a.IndexOf('--allowedTools')
            $allowed = @(); for ($k = $ia + 1; $k -lt $a.Count -and -not $a[$k].StartsWith('--'); $k++) { $allowed += $a[$k] }
            ($tools -join ',') | Should -Be ($allowed -join ',')
        }
        $r = Invoke-Launch -Role 'responsabile' -Data $script:D
        @($r.Dashboard.args) | Should -Not -Contain 'Write'
        @($r.Dashboard.args) | Should -Not -Contain 'Edit'
    }

    It 'con un allegato il messaggio resta di tre righe e la terza e il file con il testo intero' {
        $long = ('riga di rilievo ' * 4000)   # ben oltre i 32.767 caratteri di una riga di comando
        $d = $script:D
        $x = Invoke-Launch -Data $d -Message "Card 7 nel repo X.`nMotivo: rilievi." -Attachment $long
        $msg = [string]$x.Dashboard.args[1]
        $lines = @($msg -split "`n")
        $lines.Count | Should -Be 3
        $lines[0] | Should -Be 'Card 7 nel repo X.'
        $lines[1] | Should -Be 'Motivo: rilievi.'
        Test-Path -LiteralPath $lines[2] | Should -BeTrue
        (Get-Content -LiteralPath $lines[2] -Raw -Encoding UTF8).TrimEnd() | Should -Be $long.TrimEnd()
        ([string]$lines[2]) | Should -BeLike (Join-Path $d 'sessioni*')
        $msg.Length | Should -BeLessThan 1000
    }

    It 'senza allegato il messaggio e quello dato, due righe' {
        $x = Invoke-Launch -Data $script:D -Message "Card 7 nel repo X.`nMotivo: nuova."
        @([string]$x.Dashboard.args[1] -split "`n").Count | Should -Be 2
    }

    It 'il risultato porta l orario di avvio del processo, in UTC' {
        $x = Invoke-Launch -Data $script:D
        $x.Session.Startup | Should -Not -BeNullOrEmpty
        ([datetime]::Parse($x.Session.Startup).ToUniversalTime()) | Should -BeLessThan ((Get-Date).ToUniversalTime().AddSeconds(5))
    }
}

Describe 'Test-SessioneViva e Stop-Sessione: solo il processo che abbiamo lanciato' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null }

    It 'viva: stesso PID, stesso orario di avvio, stesso eseguibile' {
        $x = Invoke-Launch -Data $script:D -Hold 60000
        try { Test-AliveSession -ProcessId $x.Session.Pid -Startup $x.Session.Startup | Should -BeTrue }
        finally { Stop-Session -ProcessId $x.Session.Pid -Startup $x.Session.Startup }
    }

    It 'non viva: processo finito, PID inesistente, orario diverso (PID riusato), senza orario' {
        $x = Invoke-Launch -Data $script:D
        Test-AliveSession -ProcessId $x.Session.Pid -Startup $x.Session.Startup | Should -BeFalse
        Test-AliveSession -ProcessId 999999 -Startup $x.Session.Startup | Should -BeFalse
        $y = Invoke-Launch -Data $script:D -Hold 60000
        try {
            Test-AliveSession -ProcessId $y.Session.Pid -Startup ([datetime]::UtcNow.AddHours(-5).ToString('o')) | Should -BeFalse
            Test-AliveSession -ProcessId $y.Session.Pid -Startup '' | Should -BeFalse
        }
        finally { Stop-Session -ProcessId $y.Session.Pid -Startup $y.Session.Startup }
    }

    It 'non e viva se l eseguibile non e claude (un processo estraneo con lo stesso PID)' {
        $y = Invoke-Launch -Data $script:D -Hold 60000
        try {
            Set-SessionsExecutable -Path 'C:\altro\claude.exe'
            Test-AliveSession -ProcessId $y.Session.Pid -Startup $y.Session.Startup | Should -BeFalse
        }
        finally {
            Set-SessionsExecutable -Path $script:Pwsh -InitialArguments @('-NoProfile', '-File', $script:Fake)
            Stop-Session -ProcessId $y.Session.Pid -Startup $y.Session.Startup
        }
    }

    It 'Stop-Sessione non uccide un processo il cui orario di avvio non coincide' {
        $y = Invoke-Launch -Data $script:D -Hold 60000
        try {
            Stop-Session -ProcessId $y.Session.Pid -Startup ([datetime]::UtcNow.AddHours(-5).ToString('o'))
            Stop-Session -ProcessId $y.Session.Pid
            Get-Process -Id $y.Session.Pid -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        finally { Stop-Session -ProcessId $y.Session.Pid -Startup $y.Session.Startup }
    }
}

Describe 'Get-EsitoSessione: righe ESITO scritte con la formattazione' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }

    It 'la riga ESITO tra backtick o in grassetto vale come quella nuda' {
        $i = 0
        foreach ($line in '`ESITO=fatto`', '**ESITO=fatto**', '**`ESITO=fatto`**', '  `ESITO=fatto`  ') {
            $id = "fmt-$i"; $i++
            Write-Events (Join-Path $script:D "sessioni/$id.jsonl") @((New-Result "Finito.`n$line"))
            (Get-SessionOutcome -Id $id -DataFolder $script:D).Outcome | Should -Be 'fatto' -Because $line
        }
    }

    It 'una riga che cita ESITO=valore dentro una frase non vale' {
        Write-Events (Join-Path $script:D 'sessioni/frase.jsonl') @((New-Result 'Scrivero ESITO=fatto quando avro finito, per ora no.'))
        (Get-SessionOutcome -Id 'frase' -DataFolder $script:D).Outcome | Should -BeNullOrEmpty
    }

    It 'Eventi conta le righe JSON valide dell uscita' {
        Write-Events (Join-Path $script:D 'sessioni/ev.jsonl') @('rumore', $script:EvInit, $script:EvTool)
        (Get-SessionOutcome -Id 'ev' -DataFolder $script:D).Events | Should -Be 2
        Write-Events (Join-Path $script:D 'sessioni/vuoto.jsonl') @()
        (Get-SessionOutcome -Id 'vuoto' -DataFolder $script:D).Events | Should -Be 0
    }
}

Describe 'Get-EsitoSessione: le righe LEZIONE (D46)' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }

    It 'raccoglie una riga LEZIONE con l id per ogni lezione seguita, anche con la formattazione e una volta sola' {
        $text = "Fatto.`nLEZIONE: dev-003`n`n- non e una riga`n``LEZIONE: dev-004```n**LEZIONE: dev-003**`nESITO=fatto"
        Write-Events (Join-Path $script:D 'sessioni/lez.jsonl') @((New-Result $text))
        $e = Get-SessionOutcome -Id 'lez' -DataFolder $script:D
        @($e.Lessons) | Should -Be @('dev-003', 'dev-004')
        $e.Outcome | Should -Be 'fatto'
    }

    It 'accetta l id seguito da (in prova), il titolo che il ruolo vede: conta l id, il resto si ignora' {
        $text = "Fatto.`nLEZIONE: dev-003 (in prova)`n**LEZIONE: dev-004 (in prova)**`nLEZIONE: dev-003`nESITO=fatto"
        Write-Events (Join-Path $script:D 'sessioni/prova.jsonl') @((New-Result $text))
        @((Get-SessionOutcome -Id 'prova' -DataFolder $script:D).Lessons) | Should -Be @('dev-003', 'dev-004')
    }

    It 'l etichetta in prova e quella di Memoria.psm1: la riga LEZIONE col titolo come lo compone New-BriefConMemoria e riconosciuta' {
        $title = (New-BriefWithMemory -Brief '# B' -File @([pscustomobject]@{ Name = 'comune'; Develop = $null; InTrial = "### dev-005`n- Situazione: s`n- Cosa fare: c`n- Perché: p`n- Card: 5" })) -split "`n" | Where-Object { $_ -like '### dev-005*' }
        $label = $title -replace '^### dev-005\s*', ''
        $label | Should -Be (Get-InTrialLabel)
        Write-Events (Join-Path $script:D 'sessioni/etich.jsonl') @((New-Result "Fatto.`nLEZIONE: dev-005 $label`nESITO=fatto"))
        @((Get-SessionOutcome -Id 'etich' -DataFolder $script:D).Lessons) | Should -Be @('dev-005')
    }

    It 'una frase che cita LEZIONE con l id non vale, e senza righe l elenco e vuoto' {
        Write-Events (Join-Path $script:D 'sessioni/frase.jsonl') @((New-Result 'Ho seguito LEZIONE: dev-003 come previsto.'))
        @((Get-SessionOutcome -Id 'frase' -DataFolder $script:D).Lessons).Count | Should -Be 0
        @((Get-SessionOutcome -Id 'inesistente' -DataFolder $script:D).Lessons).Count | Should -Be 0
    }
}

Describe 'Start-SessioneRuolo: la memoria nel brief (D46)' {
    BeforeAll {
        # la lettura di git e di Azure DevOps si sostituisce: nessun git vero qui
        $global:MemLesson = { param($N, $T) "### dev-$N`n- Situazione: $T`n- Cosa fare: c`n- Perché: p`n- Card: 5" }
        function Get-FileBrief($Outcome) {
            $a = @($Outcome.Dashboard.args)
            $a[$a.IndexOf('--append-system-prompt-file') + 1]
        }
    }
    BeforeEach {
        $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $script:D | Out-Null
        $global:MemCalls = [System.Collections.Generic.List[object]]::new()
        Mock Get-RoleMemory -ModuleName Sessioni {
            param($Root, $Role, $Repo)
            $global:MemCalls.Add(@{ Root = $Root; Role = $Role; Repo = $Repo })
            [pscustomobject]@{ Role = $Role; Repo = $Repo; Available = $true; TrialUsed = $true; Reasons = @(); File = @(
                    [pscustomobject]@{ Name = 'comune'; Develop = (& $global:MemLesson 1 'testo-comune-zz'); InTrial = (& $global:MemLesson 1 'testo-comune-zz') }
                    [pscustomobject]@{ Name = $Repo; Develop = $null; InTrial = (& $global:MemLesson 2 'testo-repo-zz') }) }
        }
    }

    It 'il file passato a claude e quello composto: brief, poi comune, poi il repo, la lezione in prova marcata' {
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        $f = Get-FileBrief $x
        $f | Should -Not -Match 'ruoli[\\/]dev\.md$'
        $f | Should -BeLike (Join-Path $script:D 'sessioni/*')
        $t = Get-Content -LiteralPath $f -Raw -Encoding UTF8
        $brief = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ruoli/dev.md') -Raw -Encoding UTF8
        $t.StartsWith($brief.TrimEnd()) | Should -BeTrue
        $t.IndexOf('testo-comune-zz') | Should -BeGreaterThan ($brief.Length - 2)
        $t.IndexOf('testo-repo-zz') | Should -BeGreaterThan $t.IndexOf('testo-comune-zz')
        $t | Should -BeLike "*### dev-1`n*"
        $t | Should -BeLike "*### dev-2 (in prova)`n*"
    }

    It 'legge la memoria del ruolo e del repo dalla radice degli attrezzi' {
        [void](Invoke-Launch -Role 'reviewer' -Data $script:D -Repo 'Acme.AI')
        $global:MemCalls.Count | Should -Be 1
        $global:MemCalls[0].Role | Should -Be 'reviewer'
        $global:MemCalls[0].Repo | Should -Be 'Acme.AI'
        $global:MemCalls[0].Root | Should -Be (Split-Path -Parent $PSScriptRoot)
    }

    It 'senza il repo non legge niente e passa il brief del ruolo, come prima' {
        $x = Invoke-Launch -Role 'dev' -Data $script:D
        $global:MemCalls.Count | Should -Be 0
        Get-FileBrief $x | Should -Match 'ruoli[\\/]dev\.md$'
    }

    It 'memoria senza lezioni: il file del primo lancio e comunque quello composto (brief.md della sessione), con il testo del brief del ruolo e basta' {
        Mock Get-RoleMemory -ModuleName Sessioni {
            [pscustomobject]@{ Available = $true; TrialUsed = $false; Reasons = @(); File = @([pscustomobject]@{ Name = 'comune'; Develop = $null; InTrial = $null }, [pscustomobject]@{ Name = 'Acme.AI'; Develop = $null; InTrial = $null }) }
        }
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        Get-FileBrief $x | Should -BeLike (Join-Path $script:D "sessioni/$($x.Session.Id).brief.md")
        $brief = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ruoli/dev.md') -Raw -Encoding UTF8
        (Get-Content -LiteralPath (Get-FileBrief $x) -Raw -Encoding UTF8) | Should -Be $brief
        @($x.Session.MemoryNotices).Count | Should -Be 0
    }

    It 'la ripresa di un lancio senza lezioni riusa il brief del primo lancio anche se nel frattempo e nata una lezione' {
        Mock Get-RoleMemory -ModuleName Sessioni {
            [pscustomobject]@{ Available = $true; TrialUsed = $false; Reasons = @(); File = @([pscustomobject]@{ Name = 'comune'; Develop = $null; InTrial = $null }) }
        }
        $first = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        $textBefore = Get-Content -LiteralPath (Get-FileBrief $first) -Raw -Encoding UTF8
        Mock Get-RoleMemory -ModuleName Sessioni {
            [pscustomobject]@{ Available = $true; TrialUsed = $true; Reasons = @(); File = @([pscustomobject]@{ Name = 'comune'; Develop = $null; InTrial = (& $global:MemLesson 1 'nata-dopo-zz') }) }
        }
        $r = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI' -Resume $first.Session.Id
        (Get-FileBrief $r) | Should -Be (Get-FileBrief $first)
        (Get-Content -LiteralPath (Get-FileBrief $r) -Raw -Encoding UTF8) | Should -Be $textBefore
        $textBefore | Should -Not -BeLike '*nata-dopo-zz*'
    }

    It 'memoria non disponibile: il brief da solo, e i motivi vengono riportati nel risultato senza fermare il lancio' {
        Mock Get-RoleMemory -ModuleName Sessioni {
            [pscustomobject]@{ Available = $false; TrialUsed = $false; Reasons = @('origin/develop non si legge: niente memoria'); File = @() }
        }
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        Get-FileBrief $x | Should -BeLike '*.brief.md'
        (Get-Content -LiteralPath (Get-FileBrief $x) -Raw -Encoding UTF8) | Should -Be (Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ruoli/dev.md') -Raw -Encoding UTF8)
        @($x.Session.MemoryNotices) | Should -Be @('origin/develop non si legge: niente memoria')
        $x.Session.Pid | Should -BeGreaterThan 0
    }

    It 'le lezioni lette con un ripiego (fetch fallito) si usano e il motivo viene riportato' {
        Mock Get-RoleMemory -ModuleName Sessioni {
            [pscustomobject]@{ Available = $true; TrialUsed = $false; Reasons = @('fetch fallito'); File = @([pscustomobject]@{ Name = 'comune'; Develop = "### dev-001`n- Situazione: testo-comune-zz`n- Cosa fare: c`n- Perché: p`n- Card: 5"; InTrial = $null }) }
        }
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        (Get-Content -LiteralPath (Get-FileBrief $x) -Raw -Encoding UTF8) | Should -BeLike '*testo-comune-zz*'
        @($x.Session.MemoryNotices) | Should -Be @('fetch fallito')
    }

    It 'se la lettura lancia comunque, il lancio parte con il brief da solo e dice perche' {
        Mock Get-RoleMemory -ModuleName Sessioni { throw 'git esploso' }
        $x = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        Get-FileBrief $x | Should -BeLike '*.brief.md'
        (Get-Content -LiteralPath (Get-FileBrief $x) -Raw -Encoding UTF8) | Should -Be (Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ruoli/dev.md') -Raw -Encoding UTF8)
        @($x.Session.MemoryNotices)[0] | Should -BeLike '*git esploso*'
    }

    It 'la ripresa riusa il brief composto al primo lancio: stesso file, senza rileggere la memoria (la cache del prompt vale solo con opzioni identiche)' {
        $first = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        $global:MemCalls.Clear()
        $textBefore = Get-Content -LiteralPath (Get-FileBrief $first) -Raw -Encoding UTF8
        $r = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI' -Resume $first.Session.Id
        (Get-FileBrief $r) | Should -Be (Get-FileBrief $first)
        $global:MemCalls.Count | Should -Be 0
        (Get-Content -LiteralPath (Get-FileBrief $r) -Raw -Encoding UTF8) | Should -Be $textBefore
        @($r.Session.MemoryNotices).Count | Should -Be 0
    }

    It 'la ripresa senza il file composto (sessione di prima della memoria, o file tolto) lo compone adesso' {
        $first = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI'
        Remove-Item -LiteralPath (Get-FileBrief $first)
        $global:MemCalls.Clear()
        $r = Invoke-Launch -Role 'dev' -Data $script:D -Repo 'Acme.AI' -Resume $first.Session.Id
        $global:MemCalls.Count | Should -Be 1
        Test-Path (Get-FileBrief $r) | Should -BeTrue
        (Get-Content -LiteralPath (Get-FileBrief $r) -Raw -Encoding UTF8) | Should -BeLike '*testo-repo-zz*'
    }
}

Describe 'Get-SessionErrors' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }

    It 'restituisce le ultime righe del file degli errori della sessione' {
        Set-Content (Join-Path $script:D 'sessioni/e1.jsonl') ''
        Set-Content (Join-Path $script:D 'sessioni/e1.err') (1..20 | ForEach-Object { "errore $_" })
        $t = Get-SessionErrors -Id 'e1' -DataFolder $script:D -Lines 3
        @($t -split "`n").Count | Should -Be 3
        $t | Should -Match 'errore 20'
        $t | Should -Not -Match 'errore 17'
    }

    It 'senza file degli errori o vuoto: stringa vuota' {
        Get-SessionErrors -Id 'non-c-e' -DataFolder $script:D | Should -Be ''
        Set-Content (Join-Path $script:D 'sessioni/e2.jsonl') ''
        Set-Content (Join-Path $script:D 'sessioni/e2.err') ''
        Get-SessionErrors -Id 'e2' -DataFolder $script:D | Should -Be ''
    }
}

Describe 'Get-ClaudeExecutable' {
    BeforeAll {
        $script:Root = Join-Path $TestDrive 'npm'
        New-Item -ItemType Directory (Join-Path $script:Root 'node_modules/@anthropic-ai/claude-code/bin') -Force | Out-Null
        $script:ExeNpm = Join-Path $script:Root 'node_modules/@anthropic-ai/claude-code/bin/claude.exe'
        Set-Content $script:ExeNpm 'x'
        Set-Content (Join-Path $script:Root 'claude.cmd') 'x'
    }
    BeforeEach { Set-SessionsExecutable -Path $null }
    AfterEach { Set-SessionsExecutable -Path $script:Pwsh -InitialArguments @('-NoProfile', '-File', $script:Fake) }

    It 'se il comando e uno shim di npm, usa il claude.exe accanto allo shim' {
        Mock Get-Command -ModuleName Sessioni { [pscustomobject]@{ Source = (Join-Path $script:Root 'claude.cmd') } }
        Get-ClaudeExecutable | Should -Be $script:ExeNpm
    }
    It 'se il comando e gia un exe, usa quello' {
        Mock Get-Command -ModuleName Sessioni { [pscustomobject]@{ Source = 'C:\x\claude.exe' } }
        Get-ClaudeExecutable | Should -Be 'C:\x\claude.exe'
    }
    It 'senza claude da nessuna parte e un errore chiaro' {
        Mock Get-Command -ModuleName Sessioni { }
        { Get-ClaudeExecutable } | Should -Throw '*claude.exe non trovato*'
    }
}

Describe 'Stop-Session' {
    It 'chiude il processo' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null
        $x = Invoke-Launch -Data $d -Hold 60000
        Get-Process -Id $x.Session.Pid -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        Stop-Session -Pid $x.Session.Pid -Startup $x.Session.Startup
        Start-Sleep -Milliseconds 500
        Get-Process -Id $x.Session.Pid -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'un processo che non esiste piu non e un errore' {
        { Stop-Session -Pid 999999 } | Should -Not -Throw
    }
}

Describe 'Write-SessionLog' {
    It 'aggiunge una riga JSON valida senza riscrivere le precedenti' {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        Write-SessionLog -DataFolder $d -Line @{ card = 7; repo = 'R'; role = 'dev'; outcome = 'fatto'; tokenIn = 1 }
        $f = Join-Path $d 'registro-sessioni.jsonl'
        $prima = Get-Content $f -Raw
        Write-SessionLog -DataFolder $d -Line @{ card = 8; repo = 'R'; role = 'reviewer'; outcome = 'superata'; tokenIn = 2 }
        $lines = @(Get-Content $f)
        $lines.Count | Should -Be 2
        ($lines[0] + "`n") -replace "`r", '' | Should -Be ($prima -replace "`r", '')
        ($lines[1] | ConvertFrom-Json).card | Should -Be 8
        ($lines[0] | ConvertFrom-Json).role | Should -Be 'dev'
    }
}

Describe 'Test-Resumable' {
    BeforeAll {
        $script:Time = (Get-Date).ToUniversalTime()
    }
    It 'e falso con soglia 0, anche se la sessione e finita adesso' {
        Test-Resumable -LastSession @{ id = 'x'; end = $script:Time.ToString('o') } -Limits @{ resumeThresholdMinutes = 0 } | Should -BeFalse
    }
    It 'e vero se la fine e entro la soglia' {
        Test-Resumable -LastSession @{ id = 'x'; end = $script:Time.AddMinutes(-3).ToString('o') } -Limits ([pscustomobject]@{ resumeThresholdMinutes = 10 }) | Should -BeTrue
    }
    It 'e falso se la fine e oltre la soglia' {
        Test-Resumable -LastSession @{ id = 'x'; end = $script:Time.AddMinutes(-30).ToString('o') } -Limits @{ resumeThresholdMinutes = 10 } | Should -BeFalse
    }
    It 'e falso senza sessione, senza id o senza fine' {
        Test-Resumable -LastSession $null -Limits @{ resumeThresholdMinutes = 10 } | Should -BeFalse
        Test-Resumable -LastSession @{ end = $script:Time.ToString('o') } -Limits @{ resumeThresholdMinutes = 10 } | Should -BeFalse
        Test-Resumable -LastSession @{ id = 'x'; end = $null } -Limits @{ resumeThresholdMinutes = 10 } | Should -BeFalse
    }
}


Describe 'Get-ProgressoSessione: cosa sta facendo la sessione, dall uscita a eventi' {
    BeforeAll {
        function New-Assistant([string]$MsgId, $Content, $Usage = $null) {
            $m = [ordered]@{ id = $MsgId; role = 'assistant'; content = @($Content) }
            if ($Usage) { $m.usage = $Usage }
            ([ordered]@{ type = 'assistant'; message = $m } | ConvertTo-Json -Depth 10 -Compress)
        }
        function New-Tool([string]$Name, $Parameters) { [ordered]@{ type = 'tool_use'; id = "t-$Name"; name = $Name; input = $Parameters } }
        function Write-OutputFile([string]$Id, [string[]]$Lines) {
            [IO.File]::WriteAllText((Join-Path $script:D "sessioni/$Id.jsonl"), (($Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        }
    }
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }

    It 'riassume ogni strumento: descrizione, altrimenti file_path, altrimenti la prima riga del comando' {
        Write-OutputFile 's1' @(
            '{"type":"system","subtype":"init"}'
            (New-Assistant 'm1' (New-Tool 'Bash' @{ command = 'npm test'; description = 'Lancia i test' }))
            (New-Assistant 'm2' (New-Tool 'Read' @{ file_path = 'C:/repo/src/a.ps1' }))
            (New-Assistant 'm3' (New-Tool 'Bash' @{ command = "git status`ngit diff`ngit log" }))
        )
        $p = Get-SessionProgress -Id 's1' -DataFolder $script:D
        @($p.Actions) | Should -Be @('Bash: Lancia i test', 'Read: C:/repo/src/a.ps1', 'Bash: git status')
    }

    It 'un comando lungo si tronca a circa 100 caratteri' {
        Write-OutputFile 's1' @((New-Assistant 'm1' (New-Tool 'Bash' @{ command = ('x' * 300) })))
        $a = @((Get-SessionProgress -Id 's1' -DataFolder $script:D).Actions)[0]
        $a.Length | Should -BeLessOrEqual 110
        $a | Should -Match '^Bash: x+\.\.\.$'
    }

    It 'tiene solo le ultime N, la piu vecchia per prima; il testo libero dell assistente non conta' {
        $lines = 1..8 | ForEach-Object { New-Assistant "m$_" @((New-Tool 'Read' @{ file_path = "f$_" }), @{ type = 'text'; text = 'penso' }) }
        Write-OutputFile 's1' $lines
        @((Get-SessionProgress -Id 's1' -DataFolder $script:D -LatestItems 5).Actions) | Should -Be @('Read: f4', 'Read: f5', 'Read: f6', 'Read: f7', 'Read: f8')
    }

    It 'uno strumento senza niente da dire resta il solo nome' {
        Write-OutputFile 's1' @((New-Assistant 'm1' (New-Tool 'TodoWrite' @{})))
        @((Get-SessionProgress -Id 's1' -DataFolder $script:D).Actions) | Should -Be @('TodoWrite')
    }

    It 'i token si sommano per messaggio una volta sola, anche se lo stesso messaggio compare su piu righe' {
        $u1 = @{ input_tokens = 10; output_tokens = 5; cache_read_input_tokens = 100; cache_creation_input_tokens = 20 }
        $u2 = @{ input_tokens = 1; output_tokens = 7; cache_read_input_tokens = 200; cache_creation_input_tokens = 0 }
        Write-OutputFile 's1' @(
            (New-Assistant 'm1' @{ type = 'text'; text = 'a' } $u1)
            (New-Assistant 'm1' (New-Tool 'Read' @{ file_path = 'f' }) $u1)
            (New-Assistant 'm2' (New-Tool 'Read' @{ file_path = 'g' }) $u2)
        )
        $p = Get-SessionProgress -Id 's1' -DataFolder $script:D
        $p.Token | Should -Be (10 + 5 + 100 + 20 + 1 + 7 + 200)
    }

    It 'senza file o con righe illeggibili non fallisce: nessuna azione, token zero' {
        $p = Get-SessionProgress -Id 'non-c-e' -DataFolder $script:D
        @($p.Actions).Count | Should -Be 0
        $p.Token | Should -Be 0
        Write-OutputFile 's2' @('non json', '{"type":"assistant"}')
        @((Get-SessionProgress -Id 's2' -DataFolder $script:D).Actions).Count | Should -Be 0
    }

    It 'non scrive niente nella cartella dati' {
        Write-OutputFile 's1' @((New-Assistant 'm1' (New-Tool 'Read' @{ file_path = 'f' })))
        $prima = @(Get-ChildItem $script:D -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" })
        $null = Get-SessionProgress -Id 's1' -DataFolder $script:D
        @(Get-ChildItem $script:D -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }) | Should -Be $prima
    }
}

Describe 'Get-EventiSessione: lo stream della sessione, evento per evento' {
    BeforeAll {
        function New-AssistantLine($Content) { ([ordered]@{ type = 'assistant'; message = [ordered]@{ id = 'm'; role = 'assistant'; content = @($Content) } } | ConvertTo-Json -Depth 10 -Compress) }
        function New-ResultLine($Content, [bool]$Failure = $false) {
            ([ordered]@{ type = 'user'; message = [ordered]@{ role = 'user'; content = @([ordered]@{ type = 'tool_result'; tool_use_id = 't1'; content = $Content; is_error = $Failure }) } } | ConvertTo-Json -Depth 10 -Compress)
        }
        function Write-File([string]$Name, [string[]]$Lines) {
            [IO.File]::WriteAllText((Join-Path $script:D "sessioni/$Name"), (($Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        }
    }
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }

    It 'legge testo, strumento con parametri, risultato ed esito, nell ordine del file' {
        Write-File 's1.jsonl' @(
            '{"type":"system","subtype":"init"}'
            (New-AssistantLine @{ type = 'text'; text = 'Guardo il file' })
            (New-AssistantLine @{ type = 'tool_use'; id = 't1'; name = 'Bash'; input = @{ command = 'git status'; description = 'Stato' } })
            (New-ResultLine 'On branch x')
            '{"type":"result","subtype":"success","is_error":false,"result":"Fatto\nESITO=ok"}'
        )
        $r = Get-SessionEvents -Id 's1' -DataFolder $script:D
        $e = @($r.Events)
        @($e.Type) | Should -Be @('testo', 'strumento', 'risultato', 'esito')
        $e[0].Text | Should -Be 'Guardo il file'
        $e[1].Name | Should -Be 'Bash'
        $e[1].Text | Should -Match 'command: git status'
        $e[1].Text | Should -Match 'description: Stato'
        $e[2].Text | Should -Be 'On branch x'
        $e[2].Truncated | Should -BeFalse
        $e[3].Text | Should -Match 'ESITO=ok'
        $r.Skipped | Should -Be 0
    }

    It 'il risultato puo essere un elenco di blocchi di testo' {
        Write-File 's1.jsonl' @((New-ResultLine @(@{ type = 'text'; text = 'uno' }, @{ type = 'text'; text = 'due' })))
        @((Get-SessionEvents -Id 's1' -DataFolder $script:D).Events)[0].Text | Should -Be "uno`ndue"
    }

    It 'un risultato lungo si taglia a circa 1500 caratteri e lo dice' {
        Write-File 's1.jsonl' @((New-ResultLine ('x' * 5000)))
        $e = @((Get-SessionEvents -Id 's1' -DataFolder $script:D).Events)[0]
        $e.Truncated | Should -BeTrue
        $e.Text.Length | Should -BeLessOrEqual 1500
    }

    It 'i parametri lunghi di uno strumento (un Write di un file intero) si tagliano e lo dice' {
        $usage = [ordered]@{ type = 'tool_use'; id = 't1'; name = 'Write'; input = [ordered]@{ file_path = 'a.ps1'; content = ((1..200 | ForEach-Object { "riga $_" }) -join "`n") } }
        Write-File 's1.jsonl' @((New-AssistantLine $usage))
        $e = @((Get-SessionEvents -Id 's1' -DataFolder $script:D).Events)[0]
        $e.Truncated | Should -BeTrue
        $e.Text | Should -Match 'file_path: a.ps1'
        @($e.Text -split "`n").Count | Should -BeLessOrEqual 40
    }

    It 'un risultato con troppe righe si taglia a poche righe e lo dice' {
        Write-File 's1.jsonl' @((New-ResultLine ((1..100 | ForEach-Object { "riga $_" }) -join "`n")))
        $e = @((Get-SessionEvents -Id 's1' -DataFolder $script:D).Events)[0]
        $e.Truncated | Should -BeTrue
        @($e.Text -split "`n").Count | Should -BeLessOrEqual 20
        $e.Text | Should -Match 'riga 1'
        $e.Text | Should -Not -Match 'riga 100'
    }

    It 'tiene gli ultimi N eventi e dice quanti ne ha saltati' {
        Write-File 's1.jsonl' @(1..10 | ForEach-Object { New-AssistantLine @{ type = 'text'; text = "t$_" } })
        $r = Get-SessionEvents -Id 's1' -DataFolder $script:D -Last 4
        @($r.Events.Text) | Should -Be @('t7', 't8', 't9', 't10')
        $r.Skipped | Should -Be 6
    }

    It 'le riprese si leggono in ordine, ognuna dopo una riga ripresa N' {
        Write-File 's1.jsonl' @((New-AssistantLine @{ type = 'text'; text = 'primo' }))
        Write-File 's1.r2.jsonl' @((New-AssistantLine @{ type = 'text'; text = 'terzo' }))
        Write-File 's1.r1.jsonl' @((New-AssistantLine @{ type = 'text'; text = 'secondo' }))
        Write-File 's10.jsonl' @((New-AssistantLine @{ type = 'text'; text = 'altra sessione' }))
        $e = @((Get-SessionEvents -Id 's1' -DataFolder $script:D).Events)
        @($e.Type) | Should -Be @('testo', 'ripresa', 'testo', 'ripresa', 'testo')
        @($e.Text) | Should -Be @('primo', 'ripresa 1', 'secondo', 'ripresa 2', 'terzo')
    }

    It 'senza file o con righe illeggibili non fallisce' {
        $r = Get-SessionEvents -Id 'non-c-e' -DataFolder $script:D
        @($r.Events).Count | Should -Be 0
        $r.Skipped | Should -Be 0
        Write-File 's2.jsonl' @('non json', '{"type":"assistant"}')
        @((Get-SessionEvents -Id 's2' -DataFolder $script:D).Events).Count | Should -Be 0
    }
}

Describe 'Get-TotalTokens' {
    It 'somma i quattro numeri dell esito' {
        Get-TotalTokens ([pscustomobject]@{ TokenIn = 10; TokenOut = 200; CacheReads = 3000; CacheWrites = 400 }) | Should -Be 3610
    }
}

# D51: la quota e il limite di token si leggono dai rate_limit_event del jsonl (forma presa da sessioni vere) e dal testo del result.
Describe 'Get-EsitoSessione: quota e limite di token (D51)' {
    BeforeEach { $script:D = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory (Join-Path $script:D 'sessioni') | Out-Null }
    BeforeAll {
        function New-QuotaSession($Lines, [string]$Id = 'sess-q') {
            Write-Events (Join-Path $script:D "sessioni/$Id.jsonl") $Lines
            $Id
        }
        function New-QuotaEvent([string]$Status, [string]$Type, [double]$FiveHour, [double]$SevenDay, [long]$FiveHourReset = 1795186800, [long]$SevenDayReset = 1795658400) {
            @{ type = 'rate_limit_event'; rate_limit_info = @{
                status = $Status; resetsAt = $FiveHourReset; rateLimitType = $Type; overageStatus = 'rejected'
                unifiedWindows = @{
                    five_hour = @{ utilization = $FiveHour; resetsAt = $FiveHourReset; status = $Status }
                    seven_day = @{ utilization = $SevenDay; resetsAt = $SevenDayReset; status = 'allowed' }
                } } } | ConvertTo-Json -Compress -Depth 6
        }
        function New-LimitResult([string]$Text) {
            @{ type = 'result'; subtype = 'success'; is_error = $true; api_error_status = 429; result = $Text; num_turns = 1; duration_ms = 592
                permission_denials = @(); usage = @{ input_tokens = 0; output_tokens = 0; cache_read_input_tokens = 0; cache_creation_input_tokens = 0 } } | ConvertTo-Json -Compress -Depth 6
        }
    }

    It 'un rate_limit_event allowed: Quota con le due finestre (l ultimo evento vale) e Limite nullo' {
        $id = New-QuotaSession @($script:EvInit, (New-QuotaEvent 'allowed' 'five_hour' 0.20 0.10), (New-QuotaEvent 'allowed' 'five_hour' 0.38 0.26), (New-Result "Fatto.`nESITO=fatto"))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Limit | Should -BeNullOrEmpty
        $e.Quota.five_hour.Utilization | Should -Be 0.38
        $e.Quota.seven_day.Utilization | Should -Be 0.26
        $e.Quota.five_hour.ResetsAt | Should -BeOfType [datetime]
        $e.Quota.five_hour.ResetsAt.Kind | Should -Be 'Utc'
        $e.Quota.five_hour.ResetsAt | Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1795186800).UtcDateTime)
        $e.Quota.seven_day.ResetsAt | Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1795658400).UtcDateTime)
    }

    It 'senza rate_limit_event la Quota e nulla' {
        $id = New-QuotaSession @($script:EvInit, (New-Result "Fatto.`nESITO=fatto"))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Quota | Should -BeNullOrEmpty
    }

    It 'un evento rejected: Limite con la finestra e il reset dell evento' {
        $id = New-QuotaSession @($script:EvInit, (New-QuotaEvent 'rejected' 'five_hour' 1 0.37 1795204800), (New-LimitResult "You've hit your 5-hour limit · resets 9pm (Europe/Rome)"))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Finished | Should -BeTrue
        $e.Limit.Window | Should -Be 'five_hour'
        $e.Limit.Reset | Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1795204800).UtcDateTime)
        $e.Limit.Reset.Kind | Should -Be 'Utc'
        $e.Quota.five_hour.Utilization | Should -Be 1
    }

    It 'solo il testo "hit your ... limit": Limite dalla finestra con utilization piena' {
        $id = New-QuotaSession @($script:EvInit, (New-QuotaEvent 'allowed_warning' 'seven_day' 1 0.5 1795094400), (New-LimitResult "You've hit your 5-hour limit · resets 2:20pm (Europe/Rome)"))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Limit.Window | Should -Be 'five_hour'
        $e.Limit.Reset | Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1795094400).UtcDateTime)
    }

    It 'il testo del limite senza nessuna finestra piena: Limite nullo, resta un errore normale' {
        $id = New-QuotaSession @($script:EvInit, (New-QuotaEvent 'allowed' 'five_hour' 0.4 0.2), (New-LimitResult "You've hit your 5-hour limit · resets 9pm (Europe/Rome)"))
        $e = Get-SessionOutcome -Id $id -DataFolder $script:D
        $e.Limit | Should -BeNullOrEmpty
        $e.Error | Should -BeTrue
    }

    It 'il testo del limite senza rate_limit_event: Limite nullo' {
        $id = New-QuotaSession @($script:EvInit, (New-LimitResult "You've hit your 5-hour limit · resets 9pm (Europe/Rome)"))
        (Get-SessionOutcome -Id $id -DataFolder $script:D).Limit | Should -BeNullOrEmpty
    }
}

AfterAll { $env:ATTREZZI_DATI = $script:DataBeforeIsolation }
