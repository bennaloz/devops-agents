#requires -Version 7
<#
.SYNOPSIS
    Collega regole e hook degli attrezzi nella cartella ~/.claude dell'utente.
.DESCRIPTION
    -Regole  crea le giunzioni delle skill del sistema: <ClaudeDir>/skills/regole-sviluppo -> regole/ e
             <ClaudeDir>/skills/devops-agents -> skills/devops-agents/ di questo repo. Toglie la giunzione del nome
             che la skill aveva prima (card-agenti), se puntava a questo repo.
    -Hook    aggiunge a <ClaudeDir>/settings.json le cinque voci PreToolUse (senza toccare le altre chiavi, senza
             duplicare una voce gia presente) dopo aver salvato una copia del file accanto all'originale.
    -Pianificazione  registra l'operazione pianificata DevOps.Agents\Smistatore: lancia src/Smistatore.ps1 della
             working copy principale ogni intervalloMinuti (config/limiti.json), a utente collegato, senza finestra.
             Rilanciato, aggiorna l'operazione esistente. Registra anche DevOps.Agents\Vista: all'accesso
             dell'utente lancia src/Vista.ps1 -Html -Segui -Apri della stessa copia, senza finestra e senza limite di durata,
             cosi la pagina della vista c'e tutte le volte che c'e lo smistatore.
             Registra anche DevOps.Agents\Supervisore (D51): lancia src/Supervisore.ps1 ogni intervalloMinuti di
             config/supervisore.json, a utente collegato e senza finestra, come lo smistatore: controlla lo smistatore, la vista,
             le card, le pipeline, la quota e il PAT, e avvisa su Telegram solo per cio che serve.
    -RimuoviPianificazione  le toglie tutte e tre.
    -Pat     crea i due PAT di Azure DevOps (config/pat.json: scope, durata, nomi) e li salva cifrati con DPAPI in
             <ClaudeDir>/pat-smistatore.txt e pat-smistatore-lettura.txt, con la scadenza in pat-info.json. pat.txt resta
             tuo: -Pat non lo tocca. Gira per ultimo, cosi un login interrotto non blocca -Regole e -Hook.
             Serve az: se non c'e un login lo fa lo script e alla fine lo toglie; se c'era, lo lascia com'e. Rilanciato,
             crea PAT nuovi e revoca i vecchi. Il login az non resta mai: lo smistatore lavora coi PAT.
    -PatGitHub  salva i due token di GitHub per le aree con il codice su GitHub (config/mappa.json, "source": "github"),
             cifrati come i PAT: <ClaudeDir>/pat-github.txt (lo smistatore: Contents, Pull requests, Checks e Actions in
             scrittura sui repo della mappa) e pat-github-lettura.txt (le sessioni, come GH_TOKEN: gli stessi permessi in
             lettura). GitHub non li crea via API: si creano a mano come fine-grained PAT e lo script li chiede senza mostrarli.
             -TokenGitHub e -TokenGitHubLettura servono ai test.
    -ClaudeDir serve ai test (cartella finta); di norma e' ~/.claude. Hook e operazione pianificata puntano sempre
    alla working copy principale, -RadicePrincipale.
#>
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
[CmdletBinding()]
param(
    [switch]$Hook,
    [Alias('Regole')][switch]$Rules,
    [Alias('Pianificazione')][switch]$Schedule,
    [Alias('RimuoviPianificazione')][switch]$RemoveSchedule,
    [switch]$Pat,
    [switch]$PatGitHub,
    [securestring]$GitHubToken,
    [securestring]$GitHubReadToken,
    [string]$ClaudeDir = (Join-Path $HOME '.claude'),
    # Scope, durata e nomi dei PAT; serve ai test.
    [string]$ConfigPat = (Join-Path $PSScriptRoot '../config/pat.json'),
    # La working copy principale: mai un worktree, che sparisce a PR mergiata.
    [Alias('RadicePrincipale')][string]$MainRoot = 'C:/develop/GIT/DevOps.Agents',
    [string]$HooksDir = "$MainRoot/hooks"
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

if (-not ($Hook -or $Rules -or $Schedule -or $RemoveSchedule -or $Pat -or $PatGitHub)) { throw 'Indica cosa installare: -Hook, -Regole, -Pianificazione, -RimuoviPianificazione, -Pat o -PatGitHub' }


if ($Rules) {
    $skills = Join-Path $ClaudeDir 'skills'
    if (-not (Test-Path -LiteralPath $skills)) { New-Item -ItemType Directory -Path $skills -Force | Out-Null }
    # nome della skill -> cartella del repo con il suo SKILL.md
    foreach ($areaEntry in @(@('regole-sviluppo', 'regole'), @('devops-agents', 'skills/devops-agents'))) {
        $junction = Join-Path $skills $areaEntry[0]
        $target = (Resolve-Path (Join-Path $repo $areaEntry[1])).Path
        if (Test-Path -LiteralPath $junction) {
            $existing = Get-Item -LiteralPath $junction -Force
            if ($existing.LinkType -eq 'Junction' -and (Resolve-Path $existing.Target).Path -eq $target) {
                Write-Host "Regole: giunzione gia presente ($junction)"
            }
            else { throw "Esiste gia $junction e non e la giunzione attesa verso ${target}: non la tocco" }
        }
        else {
            New-Item -ItemType Junction -Path $junction -Target $target | Out-Null
            Write-Host "Regole: creata la giunzione $junction -> $target"
        }
    }
    # Una skill rinominata lascia la giunzione del nome vecchio, che punta a una cartella sparita dal repo. Si toglie
    # solo se e una giunzione verso questo repo: una cartella con quel nome messa da altri non e nostra.
    # Get-Item e non Test-Path: per Test-Path una giunzione senza bersaglio non esiste.
    $repoRoot = [IO.Path]::GetFullPath($repo).TrimEnd('\') + '\'
    foreach ($old in @('card-agenti')) {
        $existing = Get-Item -LiteralPath (Join-Path $skills $old) -Force -ErrorAction SilentlyContinue
        if (-not $existing -or $existing.LinkType -ne 'Junction') { continue }
        $tip = [IO.Path]::GetFullPath([string]@($existing.Target)[0])
        if (-not $tip.StartsWith($repoRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $existing.Delete()
        Write-Host "Regole: tolta la giunzione del nome vecchio $($existing.FullName)"
    }
}

if ($Hook) {
    $entries = @(
        @{ Matcher = 'Bash|PowerShell'; File = 'deny-commit-outside-worktree.ps1' }
        @{ Matcher = 'Write|Edit'; File = 'deny-secrets-in-repo.ps1' }
        @{ Matcher = 'Bash|PowerShell|Read'; File = 'deny-pat.ps1' }
        @{ Matcher = 'Bash|PowerShell'; File = 'deny-identita.ps1' }
        @{ Matcher = 'Bash|PowerShell|WebFetch'; File = 'deny-host-collaudo.ps1' }
        @{ Matcher = 'Bash|PowerShell'; File = 'deny-no-verify.ps1' }
        @{ Matcher = 'Edit|Write'; File = 'suggest-compact.ps1' }
    )
    $file = Join-Path $ClaudeDir 'settings.json'
    if (-not (Test-Path -LiteralPath $ClaudeDir)) { New-Item -ItemType Directory -Path $ClaudeDir -Force | Out-Null }

    $settings = [ordered]@{}
    if (Test-Path -LiteralPath $file) {
        $text = Get-Content -LiteralPath $file -Raw -Encoding UTF8
        if (-not [string]::IsNullOrWhiteSpace($text)) { $settings = $text | ConvertFrom-Json -AsHashtable }
    }
    if (-not $settings.Contains('hooks') -or $null -eq $settings['hooks']) { $settings['hooks'] = [ordered]@{} }
    if (-not $settings['hooks'].Contains('PreToolUse') -or $null -eq $settings['hooks']['PreToolUse']) {
        $settings['hooks']['PreToolUse'] = @()
    }
    $pre = [System.Collections.Generic.List[object]]::new()
    foreach ($v in @($settings['hooks']['PreToolUse'])) { $pre.Add($v) }

    # Il confronto non guarda le barre ne' le maiuscole: C:\x e c:/X sono lo stesso percorso (D53: l'aggiornamento puo' rilanciare l'installazione
    # con la radice in forma Windows, e settings.json ha la forma con le barre in avanti). Le voci nuove si scrivono con le barre in avanti.
    $normalize = { param($c) ([string]$c).Replace('\', '/').ToLowerInvariant() }
    $existingCommands = @($pre | ForEach-Object { @($_['hooks']) } | ForEach-Object { & $normalize $_['command'] })
    $added = 0
    foreach ($v in $entries) {
        $command = "pwsh -NoProfile -File `"$($HooksDir.Replace('\', '/').TrimEnd('/'))/$($v.File)`""
        if ((& $normalize $command) -in $existingCommands) { continue }
        $pre.Add([ordered]@{ matcher = $v.Matcher; hooks = @([ordered]@{ type = 'command'; command = $command }) })
        $added++
    }

    if ($added -eq 0) { Write-Host 'Hook: tutte le voci erano gia presenti, niente da fare' }
    else {
        if (Test-Path -LiteralPath $file) {
            $copy = "$file.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
            Copy-Item -LiteralPath $file -Destination $copy
            Write-Host "Hook: copia di salvataggio in $copy"
        }
        $settings['hooks']['PreToolUse'] = @($pre)
        $json = $settings | ConvertTo-Json -Depth 20
        [IO.File]::WriteAllText($file, $json, [Text.UTF8Encoding]::new($false))
        Write-Host "Hook: aggiunte $added voci a $file"
    }
}

# Registrare un'attivita che c'e gia con -Force la rifa abilitata. Una disabilitata da una persona (o dall'aggiornamento, D53, per il tempo della
# verifica) deve restare com'era: si guarda prima e si rimette dopo.
function Test-DisabledTask([string]$Name, [string]$Path) {
    $t = Get-ScheduledTask -TaskName $Name -TaskPath $Path -ErrorAction SilentlyContinue
    [bool]($t -and "$($t.State)" -eq 'Disabled')
}
function Restore-DisabledTask([string]$Name, [string]$Path, [bool]$WasDisabled) {
    if ($WasDisabled) { Disable-ScheduledTask -TaskName $Name -TaskPath $Path | Out-Null; Write-Host "Pianificazione: $Path$Name era disabilitata e resta disabilitata" }
}

# L'operazione pianificata: stesso nome per registrarla e per toglierla.
Import-Module (Join-Path $repo 'src/Comune.psm1')
$scheduledTaskPath = (Get-ScheduledTaskLocation).Path
$scheduledTaskName = (Get-ScheduledTaskLocation).Name
$dashboardName = (Get-ScheduledTaskNames).Dashboard
$supervisorName = (Get-ScheduledTaskNames).Supervisor

if ($Schedule) {
    # Tutto si legge dalla copia principale: e l'unico posto da cui l'operazione girera, non il repo da cui si lancia
    # l'installazione (che puo essere un worktree con file diversi).
    $root = $MainRoot.TrimEnd('/', '\')
    $script = "$root/src/Smistatore.ps1"
    if (-not (Test-Path -LiteralPath $script)) {
        throw "Manca ${script}: la copia principale non ha ancora lo smistatore (il ramo non e in develop?). L'operazione non si registra: girerebbe ogni giro senza fare niente e senza un log."
    }
    # D53: gli intervalli sono quelli di config con gli override di impostazioni.json (cartella dati) sopra: lo stesso valore che leggono i servizi.
    Import-Module (Join-Path $repo 'src/Impostazioni.psm1')
    $minutes = [int](Read-ConfigConOverride -Root $root -Name 'limiti').intervalMinutes
    if ($minutes -lt 1) { throw "$root/config/limiti.json: intervalMinutes deve essere almeno 1" }
    # Percorso completo: l'Utilita di pianificazione non ha il PATH della shell dell'utente.
    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
    # Senza finestra: pwsh -WindowStyle Hidden apre comunque la console per un istante a ogni giro. conhost --headless
    # ospita il processo senza crearne nessuna.
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$pwsh`" -NoProfile -NonInteractive -File `"$script`""
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $minutes)
    # Interactive = solo a utente collegato, con i suoi permessi; niente password salvata.
    $main = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    # IgnoreNew: se un giro e ancora in corso quello nuovo non parte (lo smistatore ha anche un suo blocco).
    $taskSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    # -Force: se l'operazione esiste la sostituisce con questa definizione.
    $dispatcherWas = Test-DisabledTask $scheduledTaskName $scheduledTaskPath
    Register-ScheduledTask -TaskName $scheduledTaskName -TaskPath $scheduledTaskPath -Action $action -Trigger $trigger `
        -Principal $main -Settings $taskSettings -Description 'Un giro dello smistatore: fa avanzare le card degli agenti.' -Force | Out-Null
    Restore-DisabledTask $scheduledTaskName $scheduledTaskPath $dispatcherWas
    Write-Host "Pianificazione: $scheduledTaskPath$scheduledTaskName ogni $minutes min -> $script"

    # La vista: parte all'accesso, come lo smistatore che a utente collegato riprende i suoi giri, e resta accesa finche
    # l'utente e collegato (-Segui non finisce mai: niente limite di durata). Se e gia accesa non ne parte un'altra.
    $dashboard = "$root/src/Vista.ps1"
    if (-not (Test-Path -LiteralPath $dashboard)) { throw "Manca ${dashboard}: la copia principale non ha la vista. Lo smistatore e registrato, la vista no." }
    $dashboardAction = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$pwsh`" -NoProfile -NonInteractive -File `"$dashboard`" -Html -Segui -Apri"
    $dashboardTrigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $dashboardSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    $dashboardWas = Test-DisabledTask $dashboardName $scheduledTaskPath
    Register-ScheduledTask -TaskName $dashboardName -TaskPath $scheduledTaskPath -Action $dashboardAction -Trigger $dashboardTrigger `
        -Principal $main -Settings $dashboardSettings -Description 'La vista degli agenti (http://localhost:18799/vista.html), accesa all''accesso.' -Force | Out-Null
    Restore-DisabledTask $dashboardName $scheduledTaskPath $dashboardWas
    Write-Host "Pianificazione: $scheduledTaskPath$dashboardName all'accesso -> $dashboard"

    # Il supervisore (D51): attivita a parte, perche deve vedere anche uno smistatore che non gira. Stesso modo dello smistatore.
    $supervisor = "$root/src/Supervisore.ps1"
    if (-not (Test-Path -LiteralPath $supervisor)) { throw "Manca ${supervisor}: la copia principale non ha ancora il supervisore (il ramo non e in develop?). Lo smistatore e la vista sono registrati, il supervisore no." }
    $supervisorMinutes = [int](Read-ConfigConOverride -Root $root -Name 'supervisore').intervalMinutes
    if ($supervisorMinutes -lt 1) { throw "$root/config/supervisore.json: intervalMinutes deve essere almeno 1" }
    $supervisorAction = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$pwsh`" -NoProfile -NonInteractive -File `"$supervisor`""
    $supervisorTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $supervisorMinutes)
    $supervisorWas = Test-DisabledTask $supervisorName $scheduledTaskPath
    Register-ScheduledTask -TaskName $supervisorName -TaskPath $scheduledTaskPath -Action $supervisorAction -Trigger $supervisorTrigger `
        -Principal $main -Settings $taskSettings -Description 'Il supervisore: controlla smistatore, vista, card, pipeline, quota e PAT e avvisa su Telegram solo per cio che serve.' -Force | Out-Null
    Restore-DisabledTask $supervisorName $scheduledTaskPath $supervisorWas
    Write-Host "Pianificazione: $scheduledTaskPath$supervisorName ogni $supervisorMinutes min -> $supervisor"
}

if ($RemoveSchedule) {
    foreach ($name in $scheduledTaskName, $dashboardName, $supervisorName) {
        if (Get-ScheduledTask -TaskName $name -TaskPath $scheduledTaskPath -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $name -TaskPath $scheduledTaskPath -Confirm:$false
            Write-Host "Pianificazione: tolta $scheduledTaskPath$name"
        }
        else { Write-Host "Pianificazione: $scheduledTaskPath$name non c'era, niente da fare" }
    }
}

# -Pat per ultimo: apre il browser per il login di az, e un login interrotto non deve bloccare -Regole e -Hook.
if ($Pat) {
    Import-Module (Join-Path $repo 'src/Pat.psm1') -Force
    Install-Pat -ClaudeDir $ClaudeDir -ConfigPath $ConfigPat
}

# -PatGitHub: i token di GitHub non si creano via API. Si chiedono senza eco e si salvano cifrati come i PAT; niente si stampa.
if ($PatGitHub) {
    Import-Module (Join-Path $repo 'src/GitHub.psm1') -Force
    $ask = { param($already, [string]$what) if ($already) { $already } else { Read-Host -AsSecureString "Incolla il token di GitHub $what (non si vede)" } }
    foreach ($t in @(
            @{ Type = 'smistatore'; Value = (& $ask $GitHubToken 'per lo smistatore (scrittura)') },
            @{ Type = 'lettura'; Value = (& $ask $GitHubReadToken 'per le sessioni (sola lettura)') })) {
        $plain = [System.Net.NetworkCredential]::new('', $t.Value).Password
        if ([string]::IsNullOrWhiteSpace($plain)) { throw "Token di GitHub ($($t.Type)) vuoto: niente salvato" }
        $where = Get-GitHubFilePatPath $t.Type -ClaudeDir $ClaudeDir
        Write-FilePat $where $plain.Trim()
        Write-Host "PatGitHub: salvato $where"
    }
}
