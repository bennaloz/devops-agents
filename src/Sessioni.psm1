Set-StrictMode -Version Latest

# Le sessioni dei ruoli: lancia `claude -p` come processo separato, ne legge l'esito dall'uscita a eventi, scrive il
# registro dei consumi. Nessuna regola di flusso: quando lanciare lo decide Decisioni.psm1, il giro le esegue.

Import-Module (Join-Path $PSScriptRoot 'Config.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Ado.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Memoria.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'MemoriaRepo.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Collaudo.psm1') -Global

$script:Executable = $null
$script:InitialArguments = @()
# Un solo valore per tutti i lanci: la cache del prompt alla ripresa si riusa solo con opzioni identiche.
$script:McpConfig = '{"mcpServers":{}}'
$script:ModePermissions = 'acceptEdits'

# Il binario vero di claude. `claude` sul PATH e uno shim (claude.cmd/.ps1 di npm) che Start-Process lancerebbe
# attraverso cmd, con un altro modo di passare gli argomenti: si usa il claude.exe accanto allo shim.
function Get-ClaudeExecutable {
    if ($script:Executable) { return $script:Executable }
    foreach ($c in @(Get-Command claude -All -ErrorAction SilentlyContinue)) {
        $source = [string]$c.Source
        if (-not $source) { continue }
        if ($source -match '\.exe$') { return $source }
        $exe = Join-Path (Split-Path -Parent $source) 'node_modules/@anthropic-ai/claude-code/bin/claude.exe'
        if (Test-Path -LiteralPath $exe) { return $exe }
    }
    throw 'claude.exe non trovato: installarlo o usare Set-SessioniEseguibile'
}

# Per i test: l'eseguibile (e gli argomenti che lo precedono, ad esempio -File claude-finto.ps1).
function Set-SessionsExecutable {
    [CmdletBinding()]
    param([string]$Path, [string[]]$InitialArguments = @())
    $script:Executable = if ($Path) { $Path } else { $null }
    $script:InitialArguments = @($InitialArguments)
}

# Una riga di comando di Windows e una stringa sola: l'escape e quello di CreateProcess (barre rovesciate prima delle
# virgolette raddoppiate). E il solo punto che costruisce la stringa, per il primo lancio e per la ripresa.
function ConvertTo-ProcessArgument([string]$Value) {
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $r = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $r = [regex]::Replace($r, '(\\+)$', '$1$1')
    '"' + $r + '"'
}

# Gli argomenti di claude, nell'ordine fisso. Primo lancio e ripresa passano da qui: cambia solo la coppia
# --session-id <id> / --resume <id>.
function Get-ClaudeArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)]$ConfigRole,
        [Parameter(Mandatory)][string]$Brief,
        [Parameter(Mandatory)][string]$SessionId,
        [bool]$IsResumed = $false
    )
    $a = [System.Collections.Generic.List[string]]::new()
    $a.Add('-p'); $a.Add($Message)
    $a.Add('--model'); $a.Add([string]$ConfigRole.model)
    if ($null -ne $ConfigRole.effort -and "$($ConfigRole.effort)" -ne '') { $a.Add('--effort'); $a.Add([string]$ConfigRole.effort) }
    # L'advisor (D55): un modello piu forte che la sessione consulta nei punti decisivi. Il ruolo che non lo ha parte senza.
    $adv = $ConfigRole.PSObject.Properties['advisor']; if ($null -ne $adv -and "$($adv.Value)" -ne '') { $a.Add('--advisor'); $a.Add([string]$adv.Value) }
    $a.Add('--output-format'); $a.Add('stream-json'); $a.Add('--verbose')
    $a.Add($(if ($IsResumed) { '--resume' } else { '--session-id' })); $a.Add($SessionId)
    $a.Add('--append-system-prompt-file'); $a.Add($Brief)
    # --tools toglie gli strumenti che il ruolo non ha (Write ed Edit a responsabile e reviewer); --allowedTools li approva.
    $a.Add('--tools'); foreach ($s in @($ConfigRole.tools)) { $a.Add([string]$s) }
    $a.Add('--allowedTools'); foreach ($s in @($ConfigRole.tools)) { $a.Add([string]$s) }
    $a.Add('--strict-mcp-config'); $a.Add('--mcp-config'); $a.Add($script:McpConfig)
    $a.Add('--permission-mode'); $a.Add($script:ModePermissions)
    , @($a)
}

# Il brief che la sessione riceve: quello del ruolo, e se il ruolo ha un repo (D46) un file composto accanto all'uscita
# della sessione, con il brief e in fondo la sezione Memoria. Il file si scrive sempre al primo lancio, anche senza lezioni
# (allora e il brief del ruolo e basta) o se la lettura non riesce: la memoria e un di piu e non ferma mai il lancio. I
# guasti della lettura tornano in Motivi.
# La lettura si fa dalla radice degli attrezzi, dove sta il clone con origin da cui si leggono develop e il ramo in prova.
# Il file composto si chiama <id>.brief.md, con l'id della sessione e non quello dell'uscita (che alla ripresa e <id>.r1):
# una ripresa lo riusa sempre cosi com'e se c'e, perche la cache del prompt vale solo con opzioni identiche e un brief
# diverso la butterebbe. Le lezioni nate nel frattempo arrivano alla sessione nuova, non alla ripresa. Se il file non c'e
# (sessione di prima della memoria, o tolto) la ripresa lo compone adesso.
function Get-SessionBrief {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Brief, [Parameter(Mandatory)][string]$Role, [string]$Repo, [Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Output,
        [Parameter(Mandatory)][string]$SessionId, [bool]$IsResumed)
    $reasons = @()
    if ([string]::IsNullOrWhiteSpace($Repo)) { return [pscustomobject]@{ File = $Brief; Reasons = $reasons } }
    $file = Join-Path (Split-Path -Parent $Output) "$SessionId.brief.md"
    if ($IsResumed -and (Test-Path -LiteralPath $file)) { return [pscustomobject]@{ File = $file; Reasons = $reasons } }
    try {
        $briefText = [IO.File]::ReadAllText($Brief, [Text.UTF8Encoding]::new($false))
        $composed = $briefText
        try {
            $m = Get-RoleMemory -Root $Root -Role $Role -Repo $Repo
            $reasons = @($m.Reasons)
            $composed = New-BriefWithMemory -Brief $briefText -File @($m.File)
        }
        catch { $reasons = @($reasons) + @("la memoria non si compone, il brief parte da solo: $($_.Exception.Message)") }
        [IO.File]::WriteAllText($file, $composed, [Text.UTF8Encoding]::new($false))
        [pscustomobject]@{ File = $file; Reasons = $reasons }
    }
    catch { [pscustomobject]@{ File = $Brief; Reasons = @($reasons) + @("il brief della sessione non si scrive, parte quello del ruolo: $($_.Exception.Message)") } }
}

function Get-OutputFile([string]$DataFolder, [string]$Id, [bool]$IsResumed) {
    $dir = Join-Path $DataFolder 'sessioni'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $base = Join-Path $dir "$Id.jsonl"
    if (-not (Test-Path -LiteralPath $base)) { return $base }
    $n = 1
    while (Test-Path -LiteralPath (Join-Path $dir "$Id.r$n.jsonl")) { $n++ }
    Join-Path $dir "$Id.r$n.jsonl"
}

function Start-RoleSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Card,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Message,
        [Parameter(Mandatory)][string]$Folder,
        [string]$Resume,
        $Config,
        [string]$Root = (Split-Path -Parent $PSScriptRoot),
        [string]$DataFolder = (Get-DataFolder),
        # Testo lungo (rilievi, bivio): sta in un file e nel messaggio va il percorso. La riga di comando ha un limite.
        [string]$Attachment,
        # Il task su cui lavora la sessione (solo dev), 0 = nessuno: va in ATTREZZI_TASK, che card.ps1 chiudi-task legge.
        [int]$Task = 0,
        # Il PAT in sola lettura (Build: Read, Code: Read) che la sessione riceve come AZURE_DEVOPS_EXT_PAT: con questo
        # az e gli script del repo leggono Azure DevOps (un -DryRun, lo stato delle build), ma non scrivono niente.
        # Le scritture passano da card.ps1, che legge da se il PAT pieno. Senza il file la sessione non ha nessun PAT.
        # Se manca: pat-smistatore-lettura.txt, altrimenti pat-read-only.txt (Get-PercorsoFilePat).
        [string]$ReadPatPath = (Get-FilePatPath 'lettura'),
        # Il token di GitHub in sola lettura, che la sessione riceve come GH_TOKEN (gh pr view, gh run view --log-failed) per i repo
        # delle aree su GitHub. Senza il file la sessione non ha nessun token di GitHub.
        [string]$GitHubReadPatPath = (Get-GitHubFilePatPath 'lettura'),
        # Le credenziali di prova dell'ambiente di Test (JSON, chiave -> valore), solo per il collaudatore: ogni chiave
        # diventa COLLAUDO_<CHIAVE> nell'ambiente della sessione. Il file sta fuori da ogni repo e il modello non lo legge.
        [string]$AcceptanceFile,
        # Il repo della card: con lui la sessione riceve in fondo al brief le lezioni del suo ruolo (D46). Senza, il brief da solo.
        [string]$Repo,
        # Il ramo verso cui va la PR della card (D52: il ramo della funzionalita; develop per le card isolate): va in ATTREZZI_BASE, e
        # dev e reviewer lo usano per il diff e per il merge dei conflitti al posto di origin/develop.
        [string]$Base = 'develop'
    )
    if (-not $Config) { $Config = Get-Config -Root $Root -DataFolder $DataFolder }
    $r = $Config.Roles.PSObject.Properties[$Role]
    if (-not $r) { throw "Ruolo sconosciuto: '$Role'" }
    $rc = $r.Value
    $brief = Join-Path $Root $rc.brief

    $isResumed = -not [string]::IsNullOrWhiteSpace($Resume)
    $id = if ($isResumed) { $Resume } else { [guid]::NewGuid().ToString() }

    $output = Get-OutputFile $DataFolder $id $isResumed
    $errors = [IO.Path]::ChangeExtension($output, 'err')
    if (-not [string]::IsNullOrEmpty($Attachment)) {
        $attachmentFile = [IO.Path]::ChangeExtension($output, 'allegato.txt')
        [IO.File]::WriteAllText($attachmentFile, $Attachment, [Text.UTF8Encoding]::new($false))
        $Message = $Message + "`n" + $attachmentFile
    }
    # Le credenziali si leggono qui per scrivere nel messaggio i nomi delle variabili (mai i valori): il collaudatore non
    # puo elencare l'ambiente, e senza i nomi non saprebbe quali usare.
    $acceptanceCred = @()
    if ($Role -eq 'collaudatore') {
        $acceptanceCred = @(Read-AcceptanceCredentials $AcceptanceFile)
        $Message += if ($acceptanceCred.Count -gt 0) {
            "`nCredenziali di prova nell'ambiente: " + ((@($acceptanceCred.Name) | Sort-Object) -join ', ') + '.'
        } else { "`nCredenziali di prova: nessuna credenziale di prova per questo repo." }
    }
    $briefContent = Get-SessionBrief -Brief $brief -Role $Role -Repo $Repo -Root $Root -Output $output -SessionId $id -IsResumed $isResumed
    $arguments = Get-ClaudeArguments -Message $Message -ConfigRole $rc -Brief $briefContent.File -SessionId $id -IsResumed $isResumed
    $line = (@($script:InitialArguments) + $arguments | ForEach-Object { ConvertTo-ProcessArgument ([string]$_) }) -join ' '

    # Le variabili per gli hook e per card.ps1 vanno nel processo lanciato. Start-Process eredita l'ambiente di chi lo
    # chiama: si impostano qui e si ripristinano subito dopo, cosi non restano nell'ambiente dello smistatore.
    $old = @{ ATTREZZI_CARD = $env:ATTREZZI_CARD; ATTREZZI_RUOLO = $env:ATTREZZI_RUOLO; ATTREZZI_DATI = $env:ATTREZZI_DATI; ATTREZZI_TASK = $env:ATTREZZI_TASK; ATTREZZI_BASE = $env:ATTREZZI_BASE
        AZURE_DEVOPS_EXT_PAT = $env:AZURE_DEVOPS_EXT_PAT; GH_TOKEN = $env:GH_TOKEN; GITHUB_TOKEN = $env:GITHUB_TOKEN; AZURE_CONFIG_DIR = $env:AZURE_CONFIG_DIR; AZURE_EXTENSION_DIR = $env:AZURE_EXTENSION_DIR }
    # le COLLAUDO_* di chi lancia non passano mai: si tolgono e si rimettono dopo
    foreach ($v in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'COLLAUDO_*' })) { $old[$v.Name] = $v.Value; Remove-Item "Env:$($v.Name)" }
    $newAcceptance = @()
    try {
        # mai il PAT di chi lancia: o quello in lettura, o nessuno
        $reading = if (Test-Path -LiteralPath $ReadPatPath) { Read-FilePat $ReadPatPath } else { '' }
        if ($reading) { $env:AZURE_DEVOPS_EXT_PAT = $reading } else { Remove-Item Env:AZURE_DEVOPS_EXT_PAT -ErrorAction SilentlyContinue }
        # come per Azure DevOps: mai il token GitHub di chi lancia, solo quello in lettura (o nessuno)
        Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
        $ghReading = if (Test-Path -LiteralPath $GitHubReadPatPath) { Read-FilePat $GitHubReadPatPath } else { '' }
        if ($ghReading) { $env:GH_TOKEN = $ghReading } else { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }
        $env:ATTREZZI_CARD = [string]$Card
        $env:ATTREZZI_RUOLO = $Role
        $env:ATTREZZI_DATI = $DataFolder   # card.ps1 scrive le revisioni nostre dove lo smistatore le legge
        $env:ATTREZZI_BASE = if ([string]::IsNullOrWhiteSpace($Base)) { 'develop' } else { $Base }
        # mai il login di az di chi lancia: la sessione parte con una cartella di configurazione sua, una per sessione e
        # ricreata vuota a ogni avvio (un az login fatto da un agente non resta alle sessioni dopo). Dentro, solo il
        # default dell'organizzazione (non segreto). Le estensioni di az (azure-devops: az pipelines, az devops invoke) si
        # cercano di solito in <config>/cliextensions, che qui e vuota: si punta alla cartella delle estensioni dell'utente.
        $azFolder = Join-Path (Join-Path $DataFolder 'az') $id
        if (Test-Path -LiteralPath $azFolder) { Remove-Item -LiteralPath $azFolder -Recurse -Force }
        New-Item -ItemType Directory -Path $azFolder -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $azFolder 'config'), "[defaults]`norganization = $(Get-AdoOrganizationUrl)`n", [Text.UTF8Encoding]::new($false))
        $env:AZURE_CONFIG_DIR = $azFolder
        $extensions = Join-Path $HOME '.azure/cliextensions'
        if (Test-Path -LiteralPath $extensions -PathType Container) { $env:AZURE_EXTENSION_DIR = $extensions }
        else { Remove-Item Env:AZURE_EXTENSION_DIR -ErrorAction SilentlyContinue }
        # una sessione che non e di un task non deve ereditare il task di chi lancia
        if ($Task -gt 0) { $env:ATTREZZI_TASK = [string]$Task } else { Remove-Item Env:ATTREZZI_TASK -ErrorAction SilentlyContinue }
        foreach ($c in $acceptanceCred) {
            Set-Item "Env:$($c.Name)" $c.Value
            $newAcceptance += $c.Name
        }
        $p = Start-Process -FilePath (Get-ClaudeExecutable) -ArgumentList $line -WorkingDirectory $Folder `
            -RedirectStandardOutput $output -RedirectStandardError $errors -WindowStyle Hidden -PassThru
    }
    finally {
        foreach ($n in $newAcceptance) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue }
        foreach ($k in $old.Keys) {
            if ($null -eq $old[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item "Env:$k" $old[$k] }
        }
    }
    # L'orario di avvio serve a riconoscere il processo piu tardi: un PID da solo, dopo un riavvio del PC, puo essere di un altro.
    [pscustomobject]@{ Id = $id; Pid = $p.Id; Startup = $p.StartTime.ToUniversalTime().ToString('o'); IsResumed = $isResumed; MemoryNotices = @($briefContent.Reasons) }
}

function Get-SessionFile([string]$DataFolder, [string]$Id) {
    $dir = Join-Path $DataFolder 'sessioni'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $f = @(Get-ChildItem -LiteralPath $dir -File -Filter '*.jsonl' |
        Where-Object { $_.Name -eq "$Id.jsonl" -or $_.Name -like "$Id.r*.jsonl" } |
        Sort-Object LastWriteTimeUtc, CreationTimeUtc, Name)
    if ($f.Count -eq 0) { return $null }
    $f[-1]
}

# I resetsAt dei rate_limit_event sono secondi dal 1970; null se il valore non c'e o non e un numero.
function ConvertFrom-EpochQuota($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    $n = 0.0
    if (-not [double]::TryParse("$Value", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $null }
    [DateTimeOffset]::FromUnixTimeSeconds([int64]$n).UtcDateTime
}

function Get-SessionOutcome {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [string]$DataFolder = (Get-DataFolder))
    $outcome = [ordered]@{
        Finished = $false; Error = $false; Outcome = $null; Lessons = @(); Text = $null; LastEvent = $null; Events = 0; Denied = @()
        Turns = 0; DurationMs = 0; TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0; Quota = $null; Limit = $null
    }
    $file = Get-SessionFile $DataFolder $Id
    if (-not $file) { return [pscustomobject]$outcome }
    $file.Refresh()
    $outcome.LastEvent = $file.LastWriteTimeUtc

    # L'evento finale si cerca per tipo: dopo di lui puo arrivare ancora un system/task_summary.
    $final = $null
    $rejected = $null
    foreach ($line in (Read-SharedLines $file.FullName)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        $outcome.Events++
        if ($e -and $e.PSObject.Properties['type'] -and $e.type -eq 'result') { $final = $e }
        # D51: l'uso delle finestre di quota arriva nei rate_limit_event; vale l'ultimo. Un evento rejected dice che la
        # finestra e piena e quando si libera.
        elseif ($e -and $e.PSObject.Properties['type'] -and $e.type -eq 'rate_limit_event') {
            $info = Get-Field $e 'rate_limit_info'
            $windows = Get-Field $info 'unifiedWindows'
            if ($windows) {
                $q = @{}
                foreach ($name in 'five_hour', 'seven_day') {
                    $w = Get-Field $windows $name
                    if ($w) { $q[$name] = @{ Utilization = [double](Get-Field $w 'utilization'); ResetsAt = ConvertFrom-EpochQuota (Get-Field $w 'resetsAt') } }
                }
                $outcome.Quota = $q
            }
            if ((Get-Field $info 'status') -eq 'rejected') { $rejected = $info }
        }
    }
    if (-not $final) { return [pscustomobject]$outcome }

    $outcome.Finished = $true
    $text = if ($final.PSObject.Properties['result']) { [string]$final.result } else { '' }
    $outcome.Text = $text
    # La riga ESITO= puo arrivare tra backtick o in grassetto, come la mostrano i brief: si tollerano ` e * intorno.
    $m = [regex]::Matches($text, '(?m)^[\s`*]*ESITO=([^\s`*]+)[\s`*]*$')
    if ($m.Count -gt 0) { $outcome.Outcome = $m[$m.Count - 1].Groups[1].Value }
    # Le lezioni che il ruolo dice di aver seguito (D46): una riga LEZIONE: <id> ciascuna, con la stessa tolleranza della riga ESITO; dopo l'id si accetta l'etichetta in prova di Memoria.psm1, perche e nel titolo che il ruolo vede e lo copia.
    $label = [regex]::Escape((Get-InTrialLabel))
    $outcome.Lessons = @([regex]::Matches($text, "(?m)^[\s``*]*LEZIONE:\s*([A-Za-z]+-\d+)(?:\s*$label)?[\s``*]*`$") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)

    $isError = $final.PSObject.Properties['is_error'] -and $final.is_error -eq $true
    $denied = @(if ($final.PSObject.Properties['permission_denials']) { $final.permission_denials | Where-Object { $null -ne $_ } })
    $koSubtype = $final.PSObject.Properties['subtype'] -and $final.subtype -and $final.subtype -ne 'success'
    # Un comando negato non risulta come errore (is_error resta falso). Se la sessione ha chiuso lo stesso con un esito,
    # vale l'esito: spesso il comando negato era una controverifica e l'agente ha concluso senza (card 10). Lo smistatore
    # lo dice sulla card. Senza esito la sessione e fallita. Dei negati si tiene solo lo strumento: il comando puo
    # contenere dati che non vanno in un commento.
    $outcome.Denied = @($denied | ForEach-Object { [string](Get-Field $_ 'tool_name') })
    $outcome.Error = [bool]($isError -or $koSubtype -or ($denied.Count -gt 0 -and -not $outcome.Outcome))

    # Il limite di token: l'evento rejected, o in mancanza il testo "hit your ... limit" con il reset della finestra piena.
    # Un limite senza un reset che si sappia leggere resta $null: lo smistatore lo tratta come un errore normale.
    if ($rejected) {
        $reset = ConvertFrom-EpochQuota (Get-Field $rejected 'resetsAt')
        if ($reset) { $outcome.Limit = @{ Window = [string](Get-Field $rejected 'rateLimitType'); Reset = $reset } }
    }
    elseif ($text -match 'hit your' -and $text -match 'limit' -and $outcome.Quota) {
        foreach ($name in 'five_hour', 'seven_day') {
            $w = $outcome.Quota[$name]
            if ($w -and $w.Utilization -ge 1 -and $w.ResetsAt) { $outcome.Limit = @{ Window = $name; Reset = $w.ResetsAt }; break }
        }
    }

    if ($final.PSObject.Properties['num_turns']) { $outcome.Turns = [int]$final.num_turns }
    if ($final.PSObject.Properties['duration_ms']) { $outcome.DurationMs = [int64]$final.duration_ms }
    if ($final.PSObject.Properties['usage'] -and $final.usage) {
        $u = $final.usage
        $num = { param($n) if ($u.PSObject.Properties[$n] -and $null -ne $u.$n) { [int64]$u.$n } else { 0 } }
        $outcome.TokenIn = & $num 'input_tokens'
        $outcome.TokenOut = & $num 'output_tokens'
        $outcome.CacheReads = & $num 'cache_read_input_tokens'
        $outcome.CacheWrites = & $num 'cache_creation_input_tokens'
    }
    [pscustomobject]$outcome
}

# Il totale dei token di un esito (o di un progresso): ingresso, uscita e le due cache. E la somma che si scrive sulla card.
function Get-TotalTokens($Outcome) {
    [int64]$Outcome.TokenIn + [int64]$Outcome.TokenOut + [int64]$Outcome.CacheReads + [int64]$Outcome.CacheWrites
}

# Una riga per ogni strumento che l'agente ha chiamato: il nome, poi la descrizione se c'e, altrimenti il file, altrimenti
# la prima riga del comando (troncata). Un riassunto da leggere in un colpo d'occhio, non il comando intero.
function Format-SessionAction($Usage) {
    $in = Get-Field $Usage 'input'
    $name = [string](Get-Field $Usage 'name')
    $detail = [string](Get-Field $in 'description')
    if (-not $detail) { $detail = [string](Get-Field $in 'file_path') }
    if (-not $detail) {
        $command = [string](Get-Field $in 'command')
        $prima = $command -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1
        if ($prima) { $detail = if ($prima.Length -gt 100) { $prima.Substring(0, 100) + '...' } else { $prima } }
    }
    if ($detail) { "${name}: $detail" } else { $name }
}

# Cosa sta facendo una sessione, letto dall'uscita a eventi senza toccarla: le ultime azioni (strumenti chiamati) e i token
# consumati finora. I token sono quelli dei messaggi dell'assistente, contati una volta per messaggio (lo stesso messaggio
# compare su piu righe, una per blocco di contenuto); il totale finale vero lo da Get-EsitoSessione a sessione chiusa.
function Get-SessionProgress {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [string]$DataFolder = (Get-DataFolder), [int]$LatestItems = 5)
    $r = [ordered]@{ Actions = @(); TokenIn = 0; TokenOut = 0; CacheReads = 0; CacheWrites = 0; Token = 0 }
    $file = Get-SessionFile $DataFolder $Id
    if (-not $file) { return [pscustomobject]$r }
    $actions = [System.Collections.Generic.List[string]]::new()
    $usage = @{}
    $senzaId = 0
    foreach ($line in (Read-SharedLines $file.FullName)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ((Get-Field $e 'type') -ne 'assistant') { continue }
        $m = Get-Field $e 'message'
        foreach ($c in @(Get-Field $m 'content')) {
            if ((Get-Field $c 'type') -eq 'tool_use') { $actions.Add((Format-SessionAction $c)) }
        }
        $u = Get-Field $m 'usage'
        if ($u) {
            $mid = [string](Get-Field $m 'id')
            if (-not $mid) { $senzaId++; $mid = "senza-id-$senzaId" }
            $usage[$mid] = $u   # l'ultima riga di un messaggio ha i conti piu aggiornati
        }
    }
    foreach ($u in $usage.Values) {
        foreach ($pair in @(@('TokenIn', 'input_tokens'), @('TokenOut', 'output_tokens'), @('CacheReads', 'cache_read_input_tokens'), @('CacheWrites', 'cache_creation_input_tokens'))) {
            $v = Get-Field $u $pair[1]
            if ($null -ne $v) { $r[$pair[0]] += [int64]$v }
        }
    }
    $r.Actions = @($actions | Select-Object -Last $LatestItems)
    $r.Token = Get-TotalTokens ([pscustomobject]$r)
    [pscustomobject]$r
}

# I file dello stream di una sessione in ordine di lettura: prima il primo lancio, poi le riprese r1, r2... (in ordine
# numerico, non per nome: r10 viene dopo r2). Ogni elemento porta il numero della ripresa (0 = il primo lancio).
function Get-SessionStreamFile([string]$DataFolder, [string]$Id) {
    $dir = Join-Path $DataFolder 'sessioni'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $found = foreach ($f in Get-ChildItem -LiteralPath $dir -File -Filter '*.jsonl') {
        if ($f.Name -eq "$Id.jsonl") { [pscustomobject]@{ N = 0; File = $f } }
        elseif ($f.Name -match ('^' + [regex]::Escape($Id) + '\.r(\d+)\.jsonl$')) { [pscustomobject]@{ N = [int]$Matches[1]; File = $f } }
    }
    @($found | Sort-Object N)
}

# Il testo di un tool_result: una stringa, oppure un elenco di blocchi {type:text,text}.
function Get-ResultText($Content) {
    if ($Content -is [string]) { return $Content }
    $parts = foreach ($b in @($Content)) {
        if ($b -is [string]) { $b }
        elseif ((Get-Field $b 'type') -eq 'text') { [string](Get-Field $b 'text') }
    }
    @($parts) -join "`n"
}

# I parametri di uno strumento, una riga per parametro: i comandi e i testi lunghi restano leggibili (un JSON li mostrerebbe con \n).
function Format-ToolParameters($Parameters) {
    if ($null -eq $Parameters) { return '' }
    $names = if ($Parameters -is [System.Collections.IDictionary]) { @($Parameters.Keys) } else { @($Parameters.PSObject.Properties.Name) }
    $lines = foreach ($n in $names) {
        $v = Get-Field $Parameters $n
        $t = if ($v -is [string]) { $v } else { ConvertTo-Json $v -Depth 5 -Compress }
        "${n}: $t"
    }
    @($lines) -join "`n"
}

# Un risultato di strumento puo essere enorme (un file letto per intero): la pagina ne mostra l'inizio, e dice che e tagliato.
function Limit-ResultText([string]$Text, [int]$MaxCharacters = 1500, [int]$MaxLines = 15) {
    $truncated = $false
    $lines = $Text -split "`r?`n"
    if ($lines.Count -gt $MaxLines) { $Text = ($lines | Select-Object -First $MaxLines) -join "`n"; $truncated = $true }
    if ($Text.Length -gt $MaxCharacters) { $Text = $Text.Substring(0, $MaxCharacters); $truncated = $true }
    [pscustomobject]@{ Text = $Text; Truncated = $truncated }
}

# Lo stream di una sessione, evento per evento, dal piu vecchio al piu recente, letto senza toccare i file: il testo
# dell'agente, gli strumenti con i parametri, i risultati (accorciati), l'esito finale. Le riprese sono separate da una
# riga 'ripresa N'. Restituisce gli ultimi -Ultimi eventi e quanti ne ha lasciati fuori.
function Get-SessionEvents {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [string]$DataFolder = (Get-DataFolder), [int]$Last = 300)
    $ev = [System.Collections.Generic.List[object]]::new()
    $new = { param($Type, $Text, $Name = $null, $Truncated = $false, $Failure = $false)
        [pscustomobject]@{ Type = $Type; Text = $Text; Name = $Name; Truncated = [bool]$Truncated; Error = [bool]$Failure } }
    foreach ($f in @(Get-SessionStreamFile $DataFolder $Id)) {
        if ($f.N -gt 0) { $ev.Add((& $new 'ripresa' "ripresa $($f.N)")) }
        foreach ($line in (Read-SharedLines $f.File.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $e = $line | ConvertFrom-Json } catch { continue }
            $type = Get-Field $e 'type'
            if ($type -eq 'result') {
                $ev.Add((& $new 'esito' ([string](Get-Field $e 'result')) $null $false ((Get-Field $e 'is_error') -eq $true)))
                continue
            }
            if ($type -notin 'assistant', 'user') { continue }
            foreach ($c in @(Get-Field (Get-Field $e 'message') 'content')) {
                switch (Get-Field $c 'type') {
                    'text' { if ($type -eq 'assistant') { $ev.Add((& $new 'testo' ([string](Get-Field $c 'text')))) } }
                    'tool_use' {
                        # un Write o un Edit porta il file intero nei parametri: la pagina ne mostra l'inizio, con piu margine dei risultati
                        $l = Limit-ResultText (Format-ToolParameters (Get-Field $c 'input')) 3000 30
                        $ev.Add((& $new 'strumento' $l.Text ([string](Get-Field $c 'name')) $l.Truncated))
                    }
                    'tool_result' {
                        $l = Limit-ResultText (Get-ResultText (Get-Field $c 'content'))
                        $ev.Add((& $new 'risultato' $l.Text $null $l.Truncated ((Get-Field $c 'is_error') -eq $true)))
                    }
                }
            }
        }
    }
    $skipped = [math]::Max(0, $ev.Count - $Last)
    [pscustomobject]@{ Events = @($ev | Select-Object -Skip $skipped); Skipped = $skipped }
}

# Il processo e quello che abbiamo lanciato noi: stesso PID, stesso orario di avvio (con un margine per gli arrotondamenti),
# stesso eseguibile. Un PID da solo non basta: dopo un riavvio del PC puo essere di un altro programma.
function Test-AliveSession {
    [CmdletBinding()]
    param([int]$ProcessId, $Startup)   # una stringa ISO o un DateTime: lo stato rilegge le date come DateTime
    if (-not (Test-StartedProcess -ProcessId $ProcessId -Startup $Startup)) { return $false }
    try { [string](Get-Process -Id $ProcessId -ErrorAction Stop).Path -ieq [string](Get-ClaudeExecutable) }
    catch { $false }   # processo scomparso nel frattempo, o non leggibile: non e il nostro
}

# Chiude il processo e i suoi figli, solo se Test-SessioneViva lo riconosce. Senza -Avvio non tocca niente.
function Stop-Session {
    [CmdletBinding()]
    param([Parameter(Mandatory)][Alias('Pid')][int]$ProcessId, $Startup)   # $Pid e una variabile automatica: il nome vero e un altro
    if (-not (Test-AliveSession -ProcessId $ProcessId -Startup $Startup)) { return }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return }
    try { $p.Kill($true) } catch { if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { throw } }
}

# Le ultime righe del file degli errori dell'uscita piu recente della sessione: per il log, non per la card.
function Get-SessionErrors {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [string]$DataFolder = (Get-DataFolder), [int]$Lines = 5)
    $file = Get-SessionFile $DataFolder $Id
    if (-not $file) { return '' }
    $err = [IO.Path]::ChangeExtension($file.FullName, 'err')
    if (-not (Test-Path -LiteralPath $err)) { return '' }
    $r = @(Read-SharedLines $err | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    ($r | Select-Object -Last $Lines) -join "`n"
}

function Write-SessionLog {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Line, [string]$DataFolder = (Get-DataFolder))
    Add-LogLine (Join-Path $DataFolder 'registro-sessioni.jsonl') ($Line | ConvertTo-Json -Compress -Depth 5)
}

# Dove e arrivata una sessione (della card o di un mentore), dall'uscita e dal processo:
#   inCorso         si aspetta
#   senzaRisultato  da chiudere senza un esito: Causa 'silenzio' (viva ma ferma da troppo) o 'errore' (il processo non c'e piu)
#   finita          c'e un result da registrare
# Un result senza riga ESITO con il processo ancora vivo e una pausa, non la fine: claude -p lo scrive quando la sessione
# aspetta un comando lanciato in background, e riprende quando il comando finisce. Si tratta come una sessione in corso,
# con il controllo del silenzio.
# $TestViva e $Adesso li passa chi chiama: i test dello smistatore sostituiscono Test-SessioneViva nel loro scope, e una funzione di
# questo modulo non vedrebbe la sostituzione.
function Get-SessionPhase($Cfg, $S, $Outcome, [scriptblock]$LivenessTest = { param($ProcessId, $Startup) Test-AliveSession -ProcessId $ProcessId -Startup $Startup }, [datetime]$Now = [datetime]::UtcNow) {
    $senzaResult = $null -eq $Outcome -or -not $Outcome.Finished
    $withoutLine = -not $senzaResult -and [string]::IsNullOrWhiteSpace([string]$Outcome.Outcome)
    $alive = $false
    if ($senzaResult -or $withoutLine) { $alive = [bool](& $LivenessTest ([int]$S['pid']) (Get-Field $S 'startup')) }
    $phase = { param($f, $cause, $silence) [pscustomobject]@{ Phase = $f; Cause = $cause; Alive = $alive; Silence = $silence } }
    if (-not $senzaResult -and -not ($withoutLine -and $alive)) { return & $phase 'finita' $null 0 }
    if (-not $alive) { return & $phase 'senzaRisultato' 'errore' 0 }
    $silence = [double]$Cfg.Limits.silenceMinutes
    $last = if ($Outcome -and $Outcome.LastEvent) { ([datetime]$Outcome.LastEvent).ToUniversalTime() } else { ConvertTo-DataUtc $S['start'] }
    if ($null -eq $last -or ($Now - $last).TotalMinutes -le $silence) { return & $phase 'inCorso' $null $silence }
    & $phase 'senzaRisultato' 'silenzio' $silence
}

function New-LogLine([int]$Id, $AreaEntry, $S, $Outcome, [string]$End, [string]$TextOutcome) {
    $r = [ordered]@{}
    $r['card'] = $Id; $r['repo'] = Get-Field $AreaEntry 'repo'; $r['role'] = $S['role']; $r['task'] = Get-Field $S 'task'; $r['model'] = $S['model']; $r['effort'] = $S['effort']
    $r['session'] = $S['id']; $r['isResumed'] = [bool]$S['isResumed']; $r['start'] = $S['start']; $r['end'] = $End
    $r['turns'] = $Outcome.Turns; $r['outcome'] = $TextOutcome
    $r['tokenIn'] = $Outcome.TokenIn; $r['tokenOut'] = $Outcome.TokenOut; $r['cacheReads'] = $Outcome.CacheReads; $r['cacheWrites'] = $Outcome.CacheWrites
    $r
}

function Test-Resumable {
    [CmdletBinding()]
    param($LastSession, $Limits)
    if ($null -eq $LastSession) { return $false }
    $id = Get-Field $LastSession 'id'
    $end = Get-Field $LastSession 'end'
    if ([string]::IsNullOrWhiteSpace("$id") -or $null -eq $end -or "$end" -eq '') { return $false }
    $threshold = Get-Field $Limits 'resumeThresholdMinutes'
    if ($null -eq $threshold -or [double]$threshold -le 0) { return $false }
    $d = ConvertTo-DataUtc $end
    if ($null -eq $d) { return $false }
    ((Get-Date).ToUniversalTime() - $d).TotalMinutes -le [double]$threshold
}

Export-ModuleMember -Function Start-RoleSession, Get-SessionOutcome, Get-SessionProgress, Get-SessionEvents, Get-TotalTokens, Stop-Session, Test-AliveSession, Get-SessionErrors,
    Write-SessionLog, Test-Resumable, Set-SessionsExecutable, Get-ClaudeArguments, Get-ClaudeExecutable, Get-SessionPhase, New-LogLine
