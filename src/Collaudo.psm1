Set-StrictMode -Version Latest

# D59: l'ambiente Docker di collaudo di una card. Solo gli effetti (lanciare docker, il processo che crea l'ambiente, leggerne
# l'esito): nessuna decisione, che sta in Decisioni.psm1. Docker si raggiunge da un solo punto, Invoke-Docker, che costruisce la
# riga di comando da `comandoDocker` di config/collaudo.json (oggi wsl -d <distro> --cd {cartella} -- docker, domani anche
# docker --context <server>): i test sostituiscono quel punto e non lanciano mai docker.
# Mai un valore di variabile d'ambiente nei log, nei commenti o nei file salvati: le variabili si ricalcolano dal file delle
# credenziali di prova (~/.claude/collaudo/<repo>.json) ogni volta che servono.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global

function Get-AcceptanceFolder([string]$DataFolder = (Get-DataFolder)) { Join-Path $DataFolder 'collaudo' }

# I file di una card: log di docker, esito del processo che crea l'ambiente, richiesta con cui il processo e partito.
function Get-AcceptancePaths([int]$Card, [string]$DataFolder = (Get-DataFolder)) {
    $dir = Get-AcceptanceFolder $DataFolder
    [pscustomobject]@{
        Project = "card-$Card"
        Log = Join-Path $dir "card-$Card.log"
        Outcome = Join-Path $dir "card-$Card.json"
        RequestFile = Join-Path $dir "card-$Card.richiesta.json"
    }
}

# Le credenziali di prova di un repo: chiave -> COLLAUDO_<CHIAVE>. Le legge anche Start-SessioneRuolo per il collaudatore: una
# lettura sola. Il messaggio di errore non cita il contenuto del file.
function Read-AcceptanceCredentials([string]$File) {
    if (-not $File -or -not (Test-Path -LiteralPath $File)) { return @() }
    $cred = try { Get-Content -LiteralPath $File -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "Il file delle credenziali di collaudo $File non e un JSON valido" }
    @(@($cred.PSObject.Properties | Where-Object { $null -eq $_.Value -or $_.Value -is [string] -or $_.Value -is [ValueType] }) | ForEach-Object {
        [pscustomobject]@{ Name = 'COLLAUDO_' + ($_.Name.ToUpperInvariant() -replace '[^A-Z0-9_]', '_'); Value = [string]$_.Value }
    })
}

# Tutto cio che serve a creare l'ambiente di una card, in una forma che si salva su file per il processo staccato (senza valori
# segreti: solo il percorso del file delle credenziali).
function New-AcceptanceRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$AreaEntry, [Parameter(Mandatory)][int]$Card, [Parameter(Mandatory)][int]$Slot,
        [Parameter(Mandatory)][string]$Folder, [string]$AcceptanceFile, [string]$DataFolder = (Get-DataFolder))
    $p = Get-AcceptancePaths $Card $DataFolder
    $urls = Get-Field $AreaEntry.acceptance 'url'
    [pscustomobject]@{
        Card = $Card; Project = $p.Project; Slot = $Slot; Folder = $Folder
        Compose = [string]$AreaEntry.acceptance.compose
        Ports = @($AreaEntry.acceptance.ports | ForEach-Object { [string]$_ })
        Url = @(if ($urls) { $urls.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Port = [string]$_.Value } } })
        Config = [pscustomobject]@{ dockerCommand = @($Config.dockerCommand | ForEach-Object { [string]$_ }); host = [string]$Config.host; basePort = [int]$Config.basePort; creationMinutes = [double]$Config.creationMinutes; commandsMinutes = [double]$Config.commandsMinutes }
        CredentialsFile = $AcceptanceFile
        Log = $p.Log; Outcome = $p.Outcome; RequestFile = $p.RequestFile
    }
}

# portaBase + slot*100 + indice del nome in porte
function Get-AcceptancePorts($Request) {
    $ports = [ordered]@{}
    $i = 0
    foreach ($name in @($Request.Ports)) { $ports[[string]$name] = [int]$Request.Config.basePort + [int]$Request.Slot * 100 + $i; $i++ }
    $ports
}

# nome dell'URL -> http://<host>:<porta>
function Get-AcceptanceUrl($Request) {
    $ports = Get-AcceptancePorts $Request
    $url = [ordered]@{}
    foreach ($u in @($Request.Url)) { $url[[string]$u.Name] = "http://$($Request.Config.host):$($ports[[string]$u.Port])" }
    $url
}

# COLLAUDO_HOST, COLLAUDO_PORTA_<NOME> e le chiavi del file delle credenziali come COLLAUDO_<CHIAVE>
function Get-AcceptanceVariables($Request) {
    $v = [ordered]@{ COLLAUDO_HOST = [string]$Request.Config.host }
    $ports = Get-AcceptancePorts $Request
    foreach ($n in $ports.Keys) { $v["COLLAUDO_PORTA_$(($n.ToUpperInvariant() -replace '[^A-Z0-9_]', '_'))"] = [string]$ports[$n] }
    foreach ($c in @(Read-AcceptanceCredentials $Request.CredentialsFile)) { $v[$c.Name] = $c.Value }
    $v
}

# La riga di comando per docker: il comando configurato con {cartella} sostituita, poi gli argomenti. Senza {cartella} nel comando
# si lavora nella cartella indicata (cartella di lavoro del processo).
function Get-DockerCommandLine($Config, [string]$Folder, [string[]]$Arguments) {
    $command = @($Config.dockerCommand | ForEach-Object { [string]$_ })
    if ($command.Count -eq 0) { throw "config/collaudo.json: 'dockerCommand' e vuoto" }
    $withFolder = @($command | Where-Object { $_.Contains('{cartella}') }).Count -gt 0
    $parts = @($command | ForEach-Object { $_.Replace('{cartella}', $Folder) })
    [pscustomobject]@{
        File = $parts[0]
        Arguments = @(@($parts | Select-Object -Skip 1) + @($Arguments))
        WorkFolder = $(if ($withFolder) { $null } else { $Folder })
    }
}

# L'unico punto che lancia docker. Le variabili vanno solo al processo figlio; wsl.exe non passa alla distro le variabili di Windows
# se non sono elencate in WSLENV, quindi i loro nomi (mai i valori) si aggiungono a WSLENV dello stesso figlio. L'uscita (standard
# e errori) si aggiunge a FileLog se c'e. Ritorna Codice, Uscita, Scaduto; lancia se il comando non si avvia.
function Invoke-Docker {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string[]]$Arguments,
        [System.Collections.IDictionary]$Variables, [string]$FileLog, [double]$TimeoutMinutes = 0)
    $line = Get-DockerCommandLine $Config $Folder $Arguments
    $psi = [System.Diagnostics.ProcessStartInfo]::new($line.File)
    foreach ($a in $line.Arguments) { $psi.ArgumentList.Add([string]$a) }
    if ($line.WorkFolder) { $psi.WorkingDirectory = $line.WorkFolder }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    if ($Variables -and $Variables.Count -gt 0) {
        foreach ($k in $Variables.Keys) { $psi.Environment[[string]$k] = [string]$Variables[$k] }
        $wslenv = @(@($psi.Environment['WSLENV']) | Where-Object { $_ }) + @($Variables.Keys | ForEach-Object { "$_/u" })
        $psi.Environment['WSLENV'] = $wslenv -join ':'
    }
    if ($FileLog) {
        $dir = Split-Path -Parent $FileLog
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::AppendAllText($FileLog, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') > $($line.File) $($line.Arguments -join ' ')`n", [Text.UTF8Encoding]::new($false))
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    $ms = if ($TimeoutMinutes -gt 0) { [int][math]::Ceiling($TimeoutMinutes * 60000) } else { -1 }
    $expired = -not $p.WaitForExit($ms)
    if ($expired) { try { $p.Kill($true) } catch { $null = $_ }; $p.WaitForExit() }
    $output = ($out.Result + $err.Result).TrimEnd()
    if ($FileLog -and $output) { [IO.File]::AppendAllText($FileLog, $output + "`n", [Text.UTF8Encoding]::new($false)) }
    [pscustomobject]@{ Code = $(if ($expired) { -1 } else { $p.ExitCode }); Output = $output; Expired = $expired }
}

function Add-AcceptanceLogLine([string]$Log, [string]$Line) {
    $dir = Split-Path -Parent $Log
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::AppendAllText($Log, "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Line`n", [Text.UTF8Encoding]::new($false))
}

# Il lavoro del processo staccato (l'avvio nel file di esito e quello del processo stesso: la card lo confronta con quello che ha salvato, cosi un
# esito di un tentativo precedente non vale per quello nuovo): down -v (un ambiente rimasto di un tentativo prima), poi up -d --build --wait, con il tempo
# massimo di minutiCreazione. Scrive il file di esito (succeeded o failed) alla fine, qualunque cosa sia successa.
function Invoke-EnvironmentCreation($Request) {
    $outcome = 'failed'
    try {
        $v = Get-AcceptanceVariables $Request
        $base = @('compose', '-p', [string]$Request.Project, '-f', [string]$Request.Compose)
        $down = Invoke-Docker -Config $Request.Config -Folder $Request.Folder -Arguments ($base + @('down', '-v')) -Variables $v -FileLog $Request.Log -TimeoutMinutes $Request.Config.commandsMinutes
        if ($down.Code -ne 0) { Add-AcceptanceLogLine $Request.Log "compose down: codice $($down.Code), si prosegue" }
        $su = Invoke-Docker -Config $Request.Config -Folder $Request.Folder -Arguments ($base + @('up', '-d', '--build', '--wait')) -Variables $v -FileLog $Request.Log -TimeoutMinutes $Request.Config.creationMinutes
        if ($su.Expired) { Add-AcceptanceLogLine $Request.Log "compose up: tempo scaduto dopo $($Request.Config.creationMinutes) minuti" }
        elseif ($su.Code -ne 0) { Add-AcceptanceLogLine $Request.Log "compose up: codice $($su.Code)" }
        else { $outcome = 'succeeded' }
    }
    catch { Add-AcceptanceLogLine $Request.Log "creazione dell'ambiente non riuscita: $($_.Exception.Message)" }
    $dir = Split-Path -Parent $Request.Outcome
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Request.Outcome + '.tmp'
    [IO.File]::WriteAllText($tmp, ([pscustomobject]@{ outcome = $outcome; startup = [System.Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToString('o'); end = [datetime]::UtcNow.ToString('o'); log = $Request.Log } | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Request.Outcome -Force
}

# Avvia il processo staccato che crea l'ambiente (src/Collaudo-Crea.ps1) e ritorna pid e avvio (come una sessione), il log e gli URL.
function Start-AcceptanceEnvironment {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Request)
    $dir = Split-Path -Parent $Request.RequestFile
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Remove-Item -LiteralPath $Request.Outcome -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Request.Log -Force -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($Request.RequestFile, ($Request | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $script = Join-Path $PSScriptRoot 'Collaudo-Crea.ps1'
    $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $p = Start-Process -FilePath $pwsh -ArgumentList "-NoProfile -File `"$script`" -Richiesta `"$($Request.RequestFile)`"" -WindowStyle Hidden -PassThru
    [pscustomobject]@{ Project = $Request.Project; Pid = $p.Id; Startup = $p.StartTime.ToUniversalTime().ToString('o'); Log = $Request.Log; Url = (Get-AcceptanceUrl $Request) }
}

# Stato ed esito dell'ambiente di una card, nella forma del run di deploy (Stato inProgress/completed, Esito succeeded/failed) piu il
# percorso del log. Dal file di esito, se e del processo che la card ha salvato (stesso avvio); senza file, il processo vivo e in corso,
# morto e un fallimento, ma prima di dichiararlo si rilegge il file (il processo puo aver scritto l'esito e chiuso fra le due letture).
function Get-AcceptanceEnvironmentOutcome {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Card, [string]$DataFolder = (Get-DataFolder), [int]$ProcessId, $Startup)
    $p = Get-AcceptancePaths $Card $DataFolder
    $read = {
        if (-not (Test-Path -LiteralPath $p.Outcome)) { return $null }
        $e = try { Get-Content -LiteralPath $p.Outcome -Raw -Encoding UTF8 | ConvertFrom-StoredJson } catch { $null }
        $expected = ConvertTo-DataUtc $Startup; $nelFile = ConvertTo-DataUtc (Get-Field $e 'startup')
        if ($null -ne $expected -and $null -ne $nelFile -and [math]::Abs(($expected - $nelFile).TotalSeconds) -gt 2) { return $null }
        [pscustomobject]@{ State = 'completed'; Outcome = $(if ($e -and (Get-Field $e 'outcome') -eq 'succeeded') { 'succeeded' } else { 'failed' }); Log = $p.Log; Url = $null }
    }
    $done = & $read
    if ($done) { return $done }
    if ($ProcessId -gt 0 -and (Test-StartedProcess -ProcessId $ProcessId -Startup $Startup)) {
        return [pscustomobject]@{ State = 'inProgress'; Outcome = $null; Log = $p.Log; Url = $null }
    }
    $done = & $read
    if ($done) { return $done }
    [pscustomobject]@{ State = 'completed'; Outcome = 'failed'; Log = $p.Log; Url = $null }
}

# Ferma il processo che crea l'ambiente (e i suoi figli: docker, build), solo se e quello che abbiamo lanciato noi.
function Stop-AcceptanceProcess {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$ProcessId, $Startup)
    if (-not (Test-StartedProcess -ProcessId $ProcessId -Startup $Startup)) { return }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return }
    try { $p.Kill($true) } catch { if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { throw } }
}

# Butta l'ambiente: ferma il processo di creazione se vive (ProcessoId e Avvio dallo stato della card), poi compose -p <progetto> down -v e
# i volumi rimasti con l'etichetta del progetto (un down interrotto o un build fallito ne lasciano). Sincrono; vero se e andato, falso (con
# l'errore nel log del progetto) se docker non risponde o esce con un errore: mai un'eccezione, il giro non si ferma per questo.
function Remove-AcceptanceEnvironment {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Project, [string]$DataFolder = (Get-DataFolder), [string]$Folder,
        [int]$ProcessId, $Startup)
    $dir = Get-AcceptanceFolder $DataFolder
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not $Folder) { $Folder = $dir }
    $log = Join-Path $dir "$Project.log"
    try {
        if ($ProcessId -gt 0) { Stop-AcceptanceProcess -ProcessId $ProcessId -Startup $Startup }
        $minutes = [double]$Config.commandsMinutes
        $r = Invoke-Docker -Config $Config -Folder $Folder -Arguments @('compose', '-p', $Project, 'down', '-v') -FileLog $log -TimeoutMinutes $minutes
        if ($r.Code -ne 0) { Add-AcceptanceLogLine $log "compose down -v: codice $($r.Code)"; return $false }
        $v = Invoke-Docker -Config $Config -Folder $Folder -Arguments @('volume', 'ls', '-q', '--filter', "label=com.docker.compose.project=$Project") -FileLog $log -TimeoutMinutes $minutes
        if ($v.Code -ne 0) { Add-AcceptanceLogLine $log "volume ls: codice $($v.Code)"; return $false }
        $volumes = @(@($v.Output -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($volumes.Count -gt 0) {
            $rm = Invoke-Docker -Config $Config -Folder $Folder -Arguments (@('volume', 'rm') + $volumes) -FileLog $log -TimeoutMinutes $minutes
            if ($rm.Code -ne 0) { Add-AcceptanceLogLine $log "volume rm: codice $($rm.Code)"; return $false }
        }
        $true
    }
    catch { Add-AcceptanceLogLine $log "compose down -v non riuscito: $($_.Exception.Message)"; $false }
}

# I progetti di collaudo che docker conosce: i nomi card-<id> dei contenitori con l'etichetta acme.collaudo e dei volumi con l'etichetta di
# progetto compose (un build fallito lascia volumi senza contenitori). Lancia se docker non risponde: lo smistatore ne fa un avviso nel log.
function Get-AcceptanceProjects {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [string]$DataFolder = (Get-DataFolder))
    $dir = Get-AcceptanceFolder $DataFolder
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $minutes = [double]$Config.commandsMinutes
    $projects = [System.Collections.Generic.List[string]]::new()
    foreach ($command in @(
            @('ps', '-a', '--filter', 'label=acme.collaudo', '--format', '{{.Labels}}'),
            @('volume', 'ls', '--filter', 'label=com.docker.compose.project', '--format', '{{.Labels}}'))) {
        $r = Invoke-Docker -Config $Config -Folder $dir -Arguments $command -TimeoutMinutes $minutes
        if ($r.Code -ne 0) { throw "docker $($command[0]) e uscito con codice $($r.Code)" }
        foreach ($line in @($r.Output -split "`r?`n")) { if ($line -match 'com\.docker\.compose\.project=(card-\d+)(?:,|$)') { $projects.Add($Matches[1]) } }
    }
    @($projects | Sort-Object -Unique)
}

Export-ModuleMember -Function Get-AcceptanceFolder, Get-AcceptancePaths, Read-AcceptanceCredentials, New-AcceptanceRequest, Get-AcceptancePorts, Get-AcceptanceUrl, Get-AcceptanceVariables, Get-DockerCommandLine, Invoke-Docker, Invoke-EnvironmentCreation, Start-AcceptanceEnvironment, Get-AcceptanceEnvironmentOutcome, Stop-AcceptanceProcess, Remove-AcceptanceEnvironment, Get-AcceptanceProjects
