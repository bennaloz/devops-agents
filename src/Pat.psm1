Set-StrictMode -Version Latest

# La creazione dei PAT dell'installazione (setup/Install-Attrezzi.ps1 -Pat). Il login di az serve solo qui: un token Entra
# per Azure DevOps, tenuto in memoria, con cui l'API dei PAT crea i due PAT che lo smistatore usera' poi senza az.
# Nessun token o PAT va mai in un messaggio, in un log o nell'output.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Ado.psm1') -Global

$script:AdoResourceId = '499b84ac-1321-427f-aa17-267ca6975798'
$script:ApiVersion = '7.1-preview.1'

# ---- i punti che toccano il mondo fuori (i test li sostituiscono) -------------------------------------------------

function Test-AzPresent { [bool](Get-Command az -ErrorAction SilentlyContinue) }

# L'unico punto che lancia az. Lo stdout si cattura (puo essere il token: mai stamparlo); lo stderr va al terminale, dove
# az chiede il login. Con -Silenzioso lo stderr si scarta (account show senza login scrive un avviso inutile).
function Invoke-Az([string[]]$Arguments, [switch]$Silent) {
    if ($Silent) { $output = & az @Arguments 2>$null } else { $output = & az @Arguments }
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = (@($output) -join "`n").Trim() }
}

# L'unico punto che chiama l'API dei PAT. Il token entra solo nell'header; nel messaggio d'errore non finisce (e non
# finisce nemmeno il PAT creato: la risposta non e nell'errore).
function Invoke-ApiPat([string]$Method, [string]$Url, [string]$Token, $Body = $null) {
    $call = @{ Method = $Method; Uri = $Url; Headers = @{ Authorization = "Bearer $Token" }; TimeoutSec = 30 }
    if ($null -ne $Body) { $call.Body = ($Body | ConvertTo-Json -Depth 5 -Compress); $call.ContentType = 'application/json' }
    try { Invoke-RestMethod @call }
    catch {
        $msg = [string]$_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            $errorBody = [string]$_.ErrorDetails.Message
            if ($errorBody.Length -gt 500) { $errorBody = $errorBody.Substring(0, 500) + '...' }
            $msg = "$msg - $errorBody"
        }
        if ($Token) { $msg = $msg.Replace($Token, '***') }
        $e = [Exception]::new("Chiamata all'API dei PAT fallita ($Method $Url): $msg")
        # il codice HTTP serve a chi chiama: un DELETE su un PAT gia sparito (404) non e un errore
        if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $e.Data['State'] = [int]$_.Exception.Response.StatusCode }
        throw $e
    }
}

# ---- la procedura ------------------------------------------------------------------------------------------------

# Il nome dell'organizzazione dall'URL che Ado.psm1 conosce: <org>.visualstudio.com oppure dev.azure.com/<org>.
function Get-OrganizationName {
    $uri = [uri](Get-AdoOrganizationUrl)
    if ($uri.Host -like '*.visualstudio.com') { return $uri.Host.Split('.')[0] }
    $first = @($uri.AbsolutePath.Trim('/').Split('/'))[0]
    if ($first) { return $first }
    throw "Non riesco a ricavare il nome dell'organizzazione da $uri"
}

function Get-UrlApiPat([string]$Org) { "https://vssps.dev.azure.com/$Org/_apis/tokens/pats" }

# La scadenza in ISO UTC, qualunque sia la forma in cui arriva (l'API la da come data, i test anche come stringa).
function ConvertTo-IsoDeadline($Value) {
    $d = ConvertTo-DataUtc $Value
    if ($null -eq $d) { return [string]$Value }
    $d.ToString('o')
}

function New-PatAdo([string]$Org, [string]$Token, [string]$Name, [string[]]$Scope, [datetime]$ValidTo) {
    $body = [ordered]@{ displayName = $Name; scope = ($Scope -join ' '); validTo = $ValidTo.ToUniversalTime().ToString('o'); allOrgs = $false }
    $r = Invoke-ApiPat 'POST' ((Get-UrlApiPat $Org) + "?api-version=$script:ApiVersion") $Token $body
    $t = if ($r -and $r.PSObject.Properties['patToken']) { $r.patToken } else { $null }
    if ($null -eq $t -or -not $t.PSObject.Properties['token'] -or [string]::IsNullOrWhiteSpace([string]$t.token)) {
        throw "L'API dei PAT non ha restituito il PAT '$Name'."
    }
    [pscustomobject]@{ Value = [string]$t.token; AuthorizationId = [string]$t.authorizationId; ValidTo = (ConvertTo-IsoDeadline $t.validTo) }
}

# Un PAT gia sparito (revocato a mano, scaduto da tempo) risponde 404: e gia l'esito voluto, non si riprova.
function Remove-PatAdo([string]$Org, [string]$Token, [string]$AuthorizationId) {
    try { [void](Invoke-ApiPat 'DELETE' ((Get-UrlApiPat $Org) + "?authorizationId=$([uri]::EscapeDataString($AuthorizationId))&api-version=$script:ApiVersion") $Token) }
    catch { if ($_.Exception.Data['State'] -ne 404) { throw } }
}

function Write-InfoPat([string]$Path, [string]$Json) {
    [IO.File]::WriteAllText($Path, $Json, [Text.UTF8Encoding]::new($false))
}

# La config letta e controllata prima di qualunque login: durata, e per ciascun PAT nome e scope.
function Read-ConfigPat([string]$Path) {
    $cfg = try { Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "Config dei PAT illeggibile ($Path): $($_.Exception.Message)" }
    $duration = 0
    if (-not [int]::TryParse([string](Get-Field $cfg 'durationDays'), [ref]$duration) -or $duration -le 0) {
        throw "Config dei PAT ($Path): durationDays manca o non e un numero maggiore di zero. Nessun login fatto."
    }
    foreach ($key in 'dispatcher', 'readOnly') {
        $areaEntry = Get-Field $cfg $key
        if ([string]::IsNullOrWhiteSpace([string](Get-Field $areaEntry 'name'))) { throw "Config dei PAT ($Path): manca il nome di '$key'. Nessun login fatto." }
        $scope = @(Get-Field $areaEntry 'scope' | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($scope.Count -eq 0) { throw "Config dei PAT ($Path): mancano gli scope di '$key'. Nessun login fatto." }
    }
    $cfg
}

# Mette al loro posto i file nuovi (gia scritti con estensione .nuovo accanto alla destinazione). Se uno spostamento
# fallisce, i file gia sostituiti tornano com'erano: o tutto o niente.
function Publish-NewFile([string[]]$Destinations) {
    $done = @()
    try {
        foreach ($d in $Destinations) {
            $previous = $null
            if (Test-Path -LiteralPath $d) { $previous = "$d.prec"; Move-Item -LiteralPath $d -Destination $previous -Force }
            try { Move-Item -LiteralPath "$d.nuovo" -Destination $d -Force }
            catch { if ($previous) { Move-Item -LiteralPath $previous -Destination $d -Force }; throw }
            $done += [pscustomobject]@{ Destination = $d; Previous = $previous }
        }
    }
    catch {
        foreach ($f in $done) {
            Remove-Item -LiteralPath $f.Destination -Force -ErrorAction SilentlyContinue
            if ($f.Previous) { Move-Item -LiteralPath $f.Previous -Destination $f.Destination -Force -ErrorAction SilentlyContinue }
        }
        throw
    }
    foreach ($f in $done) { if ($f.Previous) { Remove-Item -LiteralPath $f.Previous -Force -ErrorAction SilentlyContinue } }
}

# Crea i due PAT e li scrive cifrati (DPAPI) in <ClaudeDir>/pat-smistatore.txt e pat-smistatore-lettura.txt, con la scadenza
# non segreta in pat-info.json. pat.txt e pat-read-only.txt sono dell'utente e non si toccano mai. Se il login di az l'ha
# fatto questa procedura, lo toglie alla fine (anche se qualcosa fallisce); se c'era gia, non lo tocca. Al giro dopo revoca i
# PAT vecchi elencati in pat-info.json (e quelli rimasti in daRevocare), dopo aver salvato i nuovi.
function Install-Pat {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ClaudeDir, [Parameter(Mandatory)][string]$ConfigPath)

    # la config prima di tutto: un errore qui non deve aprire il browser
    $cfg = Read-ConfigPat $ConfigPath
    if (-not (Test-AzPresent)) {
        throw 'Azure CLI (az) non c''e. Installala (https://aka.ms/installazurecliwindows), poi rilancia setup/Install-Attrezzi.ps1 -Pat.'
    }
    $doneLogin = $false
    $created = [ordered]@{}
    $token = $null
    $org = Get-OrganizationName
    try {
        if ((Invoke-Az @('account', 'show', '--output', 'none') -Silent).Code -ne 0) {
            Write-Host 'Pat: nessun login az: lo faccio ora (serve solo per creare i PAT, poi lo tolgo).'
            $doneLogin = $true   # da qui il logout spetta a noi, anche se il login resta a meta
            # senza subscription Azure il login standard fallisce: l'API dei PAT non ne ha bisogno
            if ((Invoke-Az @('login', '--allow-no-subscriptions', '--output', 'none')).Code -ne 0) { throw 'az login non riuscito: nessun PAT creato.' }
        }
        $r = Invoke-Az @('account', 'get-access-token', '--resource', $script:AdoResourceId, '--query', 'accessToken', '--output', 'tsv')
        if ($r.Code -ne 0 -or [string]::IsNullOrWhiteSpace($r.Output)) { throw 'az non ha dato il token per Azure DevOps: nessun PAT creato.' }
        $token = $r.Output

        $newRevocation = {
            foreach ($c in @($created.Keys)) {
                try { Remove-PatAdo $org $token $created[$c].AuthorizationId }
                catch { Write-Warning "Pat: non sono riuscito a revocare il PAT appena creato '$c' (authorizationId $($created[$c].AuthorizationId))." }
            }
        }

        $validTo = [datetime]::UtcNow.AddDays([int]$cfg.durationDays)
        try {
            foreach ($key in 'dispatcher', 'readOnly') {
                $areaEntry = $cfg.$key
                $created[$key] = New-PatAdo $org $token ([string]$areaEntry.name) @($areaEntry.scope) $validTo
                Write-Host "Pat: creato '$($areaEntry.name)' (scade $($created[$key].ValidTo))"
            }
        }
        catch {
            # i due PAT vanno insieme: se il secondo non nasce, il primo non serve a nessuno e non si lascia attivo
            & $newRevocation
            throw
        }

        # i vecchi: letti prima di sovrascrivere pat-info.json
        $infoPath = Join-Path $ClaudeDir 'pat-info.json'
        $old = @()
        if (Test-Path -LiteralPath $infoPath) {
            try {
                $info = Get-Content -LiteralPath $infoPath -Raw | ConvertFrom-StoredJson
                foreach ($key in 'dispatcher', 'readOnly') {
                    $id = [string](Get-Field (Get-Field $info $key) 'authorizationId')
                    if ($id) { $old += $id }
                }
                foreach ($id in @(Get-Field $info 'toRevoke')) { if ($id) { $old += [string]$id } }
            }
            catch { Write-Warning 'Pat: pat-info.json illeggibile, i PAT vecchi non si revocano da qui.' }
        }
        $old = @($old | Select-Object -Unique)

        $names = @{ dispatcher = (Get-FilePatNames 'smistatore').Fresh; readOnly = (Get-FilePatNames 'lettura').Fresh }
        $infoJson = {
            param($ToRevoke)
            $n = [ordered]@{}
            foreach ($key in $created.Keys) { $n[$key] = [ordered]@{ authorizationId = $created[$key].AuthorizationId; validTo = $created[$key].ValidTo } }
            if (@($ToRevoke).Count -gt 0) { $n['toRevoke'] = @($ToRevoke) }
            $n | ConvertTo-Json -Depth 4
        }

        # solo ora, con entrambi i PAT in mano, si scrive su disco: prima tutto in file .nuovo, poi si mettono al posto
        # dei veri. Se qualcosa fallisce i file di prima restano come erano e i PAT nuovi si revocano.
        $destinations = @((Join-Path $ClaudeDir $names.dispatcher), (Join-Path $ClaudeDir $names.readOnly), $infoPath)
        try {
            Write-FilePat "$($destinations[0]).nuovo" $created['dispatcher'].Value
            Write-FilePat "$($destinations[1]).nuovo" $created['readOnly'].Value
            # i vecchi da revocare stanno gia nel file nuovo: se il processo muore a meta, il giro dopo li riprova
            Write-InfoPat "$($destinations[2]).nuovo" (& $infoJson $old)
            Publish-NewFile $destinations
        }
        catch {
            $failure = $_.Exception.Message
            foreach ($d in $destinations) { Remove-Item -LiteralPath "$d.nuovo" -Force -ErrorAction SilentlyContinue }
            & $newRevocation
            throw "Pat: scrittura dei file fallita, i PAT appena creati sono stati revocati e i file di prima sono rimasti com'erano: $failure"
        }
        Write-Host "Pat: scritti $($names.dispatcher) e $($names.readOnly) (cifrati con DPAPI) e pat-info.json. pat.txt resta tuo, -Pat non lo tocca."

        $notRevoked = @()
        foreach ($id in $old) {
            try { Remove-PatAdo $org $token $id; Write-Host "Pat: revocato il PAT vecchio $id" }
            catch {
                $notRevoked += $id
                Write-Warning "Pat: il PAT vecchio $id non si e revocato ($($_.Exception.Message)). Resta in pat-info.json (toRevoke): il prossimo -Pat lo riprova."
            }
        }
        if ($old.Count -gt 0 -and $notRevoked.Count -ne $old.Count) {
            try { Write-InfoPat $infoPath (& $infoJson $notRevoked) }
            catch { Write-Warning "Pat: non sono riuscito ad aggiornare toRevoke in pat-info.json: $($_.Exception.Message)" }
        }
    }
    finally {
        $token = $null
        if ($doneLogin) {
            if ((Invoke-Az @('logout') -Silent).Code -eq 0) { Write-Host 'Pat: login az tolto.' }
            else { Write-Warning 'Pat: az logout non e riuscito: il login az e ancora attivo. Fai az logout a mano.' }
        }
    }
}

Export-ModuleMember -Function Install-Pat, Test-AzPresent, Invoke-Az, Invoke-ApiPat, Get-OrganizationName
