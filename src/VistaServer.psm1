#requires -Version 7
# Il server locale della vista (con -Html -Segui): serve vista.html, sessione-*.html e brief-*.html dalla cartella dove la vista
# li scrive e accetta sei comandi: POST /giro, che avvia subito lo smistatore, POST /aggiorna, che fa rileggere alla vista agenti e
# card da Azure DevOps, POST /togli-attesa?id=<card>, che toglie il tag on-hold a una card (D37), POST /soglia, che alza la soglia
# della quota o ignora la riserva fino al reset settimanale (D51), POST /aggiorna-suite, che scrive la richiesta di aggiornamento
# della suite e avvia subito il supervisore, e POST /automatico?attivo=0|1, che accende o spegne l'aggiornamento automatico (D53).
# Ascolta solo su localhost.
# La logica (instradamento, controlli) sta in funzioni che non toccano la rete: Get-RispostaVista riceve i dati della richiesta e
# ritorna la risposta. Solo Start-ServerVista, Invoke-RichiesteVista e Stop-ServerVista parlano con HttpListener.
# Sicurezza: ogni pagina web aperta nel browser puo fare richieste a localhost, quindi (1) i due POST vogliono il token generato
# all'avvio della vista e scritto nella pagina (header X-Vista-Token), (2) l'header Host deve essere localhost sulla nostra
# porta (contro il DNS rebinding), (3) si servono solo tre nomi di file noti e si risponde solo a GET e ai POST dei comandi,
# (4) il corpo della richiesta non si legge. L'unico dato che arriva a un comando e l'id della card di /togli-attesa, in query:
# un intero, che deve essere fra le card che la vista, nell'ultima lettura di Azure DevOps, mostra in on-hold (lista bianca lato server).
# Fa eccezione anche /soglia, che porta nella query tre parametri noti (soglia, ignoraRiserva, ripristina), passati come stringhe
# e validati da Get-OverrideSogliaQuota (Decisioni.psm1). /automatico porta un solo parametro, attivo, che e 0 o 1 (D53); /aggiorna-suite
# nessuno.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global

# La porta di default della vista. Cambia con -Porta.
# 18799: le porte intorno a 8787 (8695-8794 su questo PC) sono riservate da Windows (Hyper-V/WinNAT) e HttpListener non le apre.
function Get-DashboardPort { 18799 }

# Un token casuale (32 byte, in esadecimale): vale finche vive il processo della vista.
function New-DashboardToken {
    $b = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($b)
    [Convert]::ToHexString($b).ToLowerInvariant()
}

# Confronto a tempo costante. Un token atteso vuoto non e mai valido.
function Test-DashboardToken([string]$Expected, [string]$ReceivedToken) {
    if ([string]::IsNullOrEmpty($Expected) -or [string]::IsNullOrEmpty($ReceivedToken)) { return $false }
    $a = [Text.Encoding]::UTF8.GetBytes($Expected); $r = [Text.Encoding]::UTF8.GetBytes($ReceivedToken)
    if ($a.Length -ne $r.Length) { return $false }
    [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($a, $r)
}

# Il nome del file per un percorso della richiesta, o null se non e uno dei cinque ammessi: vista.html, ufficio.html, ufficio.json, sessione-<id>.html,
# brief-<ruolo>.html. Il nome e fatto solo di lettere, cifre, punto, trattino e underscore, senza "..": niente directory.
function Resolve-DashboardFile([string]$Path) {
    if ($Path -match '^/(vista\.html|ufficio\.html|ufficio\.json|sessione-[\w.-]+\.html|brief-[\w.-]+\.html)\z' -and $Path -notmatch '\.\.') { return $Matches[1] }
    $null
}

function New-DashboardResponse([int]$Code, [string]$Type, [byte[]]$Body) {
    [pscustomobject]@{ Code = $Code; Type = $Type; Body = $Body }
}
function New-TextResponse([int]$Code, [string]$Text) {
    New-DashboardResponse $Code 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($Text))
}
function New-CycleResponse([int]$Code, [string]$Outcome, [string]$Message) {
    $json = [ordered]@{ outcome = $Outcome; message = $Message } | ConvertTo-Json -Compress
    New-DashboardResponse $Code 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($json))
}

# La risposta a una richiesta. $AvviaGiro e uno scriptblock che ritorna @{ Esito = avviato|inEsecuzione|errore; Messaggio };
# $Aggiorna chiede alla vista di rileggere subito Azure DevOps e ridisegnare (POST /aggiorna), senza dati della richiesta.
# $TogliAttesa (param $Id) toglie il tag on-hold a una card e $InAttesa sono gli id che la vista mostra in on-hold (POST /togli-attesa).
# $Percorso e quello della richiesta (con l'eventuale query, che si ignora); $TokenRicevuto e l'header X-Vista-Token.
# I nomi dei parametri nella query li scrive il JavaScript della pagina, che resta con i nomi vecchi finche' non si rinomina
# anche lui: si leggono come i dati salvati, con la mappa dei nomi vecchi (src/legacy-keys.json). Solo le chiavi, non i valori.
function ConvertFrom-PageNames([hashtable]$Query) {
    ConvertTo-CurrentKeys $Query -KeyMap (Get-LegacyKeyMap)['Keys'] -ValueMap @{}
}

function Get-DashboardResponse {
    [CmdletBinding()]
    param([string]$Method, [string]$Path, [string]$ReceivedToken, [string]$Token, [string]$Folder,
          [scriptblock]$StartCycle, [scriptblock]$Update, [string]$HostHeader, [int]$Port, [bool]$Local, [scriptblock]$UpdatePipeline, [scriptblock]$RemoveHold, [int[]]$OnHold, [scriptblock]$SetThreshold, [scriptblock]$UpdateSuite, [scriptblock]$SetAutomatic,
          [scriptblock]$SetOrder, [scriptblock]$SetPause, [int[]]$Feature, [scriptblock]$SetSystemPause)
    # http.sys con il prefisso localhost puo accettare connessioni da altre interfacce: chi non e locale non ha risposta (default: rifiuta)
    if (-not $Local) { return New-TextResponse 403 'solo richieste locali' }
    # con il prefisso localhost http.sys rifiuta gia Host 127.0.0.1 e [::1]: l'unico Host ammesso e localhost sulla nostra porta
    if ([string]::IsNullOrEmpty($HostHeader) -or $HostHeader -ne "localhost:$Port") { return New-TextResponse 403 'host non ammesso' }
    $only = if ($Path) { ($Path -split '\?', 2)[0] } else { '' }
    if ($only -eq '/giro') {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        try { $r = & $StartCycle }
        catch { $r = [pscustomobject]@{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
        if ($null -eq $r) { $r = [pscustomobject]@{ Outcome = 'errore'; Message = 'errore: nessuna risposta dall avvio' } }
        $code = switch ("$($r.Outcome)") { 'avviato' { 200 } 'inEsecuzione' { 409 } default { 500 } }
        $outcome = if ($code -eq 500) { 'errore' } else { "$($r.Outcome)" }
        return New-CycleResponse $code $outcome "$($r.Message)"
    }
    # POST /aggiorna-pipeline: rilegge solo le pipeline di tutti i progetti, come /aggiorna fa per agenti e card
    if ($only -eq '/aggiorna-pipeline' -and $UpdatePipeline) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        & $UpdatePipeline
        return New-CycleResponse 202 'accodato' 'rilettura delle pipeline in corso...'
    }
    # POST /soglia?soglia=0.8&ignoraRiserva=1 o ?ripristina=1: $ImpostaSoglia riceve i parametri noti e ritorna @{ Esito = ok|errore; Messaggio };
    # se e ok la pagina si ridisegna come per /aggiorna
    if ($only -eq '/soglia' -and $SetThreshold) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        $q = @{}
        $query = if ($Path -match '\?(.*)$') { $Matches[1] } else { '' }
        foreach ($pair in ($query -split '&')) {
            $kv = $pair -split '=', 2
            if ($kv[0] -in 'soglia', 'ignoraRiserva', 'ripristina', 'soglia5Ore') { $q[$kv[0]] = $(if ($kv.Count -gt 1) { [Uri]::UnescapeDataString($kv[1]) } else { '' }) }
        }
        $q = ConvertFrom-PageNames $q
        try { $r = & $SetThreshold $q }
        catch { $r = @{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
        if ($null -eq $r -or "$(Get-Field $r 'Outcome')" -ne 'ok') {
            $m = if ($null -eq $r) { 'errore: nessuna risposta' } else { "$(Get-Field $r 'Message')" }
            return New-CycleResponse 400 'errore' $m
        }
        if ($Update) { & $Update }
        return New-CycleResponse 202 'accodato' "$(Get-Field $r 'Message')"
    }
    # D60: POST /ordine?id=<feature>&dopo=<feature|0> sposta una Feature subito dopo un'altra (0 = in cima); POST /pausa?id=<feature>&attiva=0|1
    # mette o toglie il tag di pausa. Gli id sono interi e devono stare fra le Feature aperte dell'ultima lettura ($Feature, lista bianca).
    if ($only -in '/ordine', '/pausa' -and (($only -eq '/ordine' -and $SetOrder) -or ($only -eq '/pausa' -and $SetPause))) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        $q = @{}
        $query = if ($Path -match '\?(.*)$') { $Matches[1] } else { '' }
        foreach ($pair in ($query -split '&')) { $kv = $pair -split '=', 2; if ($kv.Count -eq 2) { $q[$kv[0]] = $kv[1] } }
        $q = ConvertFrom-PageNames $q
        $id = 0; $other = 0
        if (-not [int]::TryParse("$($q['id'])", [ref]$id) -or @($Feature) -notcontains $id) { return New-CycleResponse 400 'errore' 'Feature non valida: ricarica la pagina' }
        try {
            if ($only -eq '/ordine') {
                if (-not [int]::TryParse("$($q['dopo'])", [ref]$other) -or ($other -ne 0 -and @($Feature) -notcontains $other)) { return New-CycleResponse 400 'errore' 'posizione non valida: ricarica la pagina' }
                $r = & $SetOrder $id $other
            }
            else {
                if ("$($q['active'])" -notin '0', '1') { return New-CycleResponse 400 'errore' "attiva vale 0 o 1" }
                $r = & $SetPause $id ("$($q['active'])" -eq '1')
            }
        }
        catch { $r = @{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
        if ($null -eq $r -or "$(Get-Field $r 'Outcome')" -ne 'ok') {
            $m = if ($null -eq $r) { 'errore: nessuna risposta' } else { "$(Get-Field $r 'Message')" }
            return New-CycleResponse 500 'errore' $m
        }
        if ($Update) { & $Update }
        return New-CycleResponse 202 'accodato' "$(Get-Field $r 'Message')"
    }
    # POST /aggiorna-suite (D53): nessun dato dalla richiesta; $AggiornaSuite scrive la richiesta e avvia il supervisore e ritorna @{ Esito = ok|errore; Messaggio }.
    # Non ridisegna: lo stato lo scrive il supervisore, e la pagina lo mostra al prossimo disegno.
    if ($only -eq '/aggiorna-suite' -and $UpdateSuite) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        try { $r = & $UpdateSuite }
        catch { $r = @{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
        if ($null -eq $r -or "$(Get-Field $r 'Outcome')" -ne 'ok') {
            $m = if ($null -eq $r) { 'errore: nessuna risposta' } else { "$(Get-Field $r 'Message')" }
            return New-CycleResponse 500 'errore' $m
        }
        return New-CycleResponse 202 'accodato' "$(Get-Field $r 'Message')"
    }
    # POST /automatico?attivo=0|1 (D53): l'unico dato e attivo, 0 o 1; $ImpostaAutomatico (param $Attivo, bool) scrive impostazioni.json; poi rilegge come /aggiorna.
    # POST /pausa-sistema?attivo=0|1 (D60) e lo stesso per la pausa di tutto il sistema ($ImpostaPausaSistema).
    $yesNoCommand = if ($only -eq '/automatico') { $SetAutomatic } elseif ($only -eq '/pausa-sistema') { $SetSystemPause } else { $null }
    if ($only -in '/automatico', '/pausa-sistema' -and $yesNoCommand) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        $query = if ($Path -match '\?(.*)$') { $Matches[1] } else { '' }
        if ($query -notmatch '\Aattivo=([01])\z') { return New-CycleResponse 400 'errore' 'serve un solo parametro attivo, 0 o 1' }
        $active = $Matches[1] -eq '1'
        try { $r = & $yesNoCommand $active }
        catch { $r = @{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
        if ($null -eq $r -or "$(Get-Field $r 'Outcome')" -ne 'ok') {
            $m = if ($null -eq $r) { 'errore: nessuna risposta' } else { "$(Get-Field $r 'Message')" }
            return New-CycleResponse 400 'errore' $m
        }
        if ($Update) { & $Update }
        return New-CycleResponse 202 'accodato' "$(Get-Field $r 'Message')"
    }
    # POST /togli-attesa?id=<card>: l'unico dato e l'id, un intero fra le card che la vista mostra in on-hold; poi rilegge come /aggiorna
    if ($only -eq '/togli-attesa' -and $RemoveHold) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        $query = if ($Path -match '\?(.*)$') { $Matches[1] } else { '' }
        if ($query -notmatch '\Aid=([0-9]{1,9})\z') { return New-CycleResponse 400 'errore' 'serve un solo id di card intero' }
        $id = [int]$Matches[1]
        if ($id -notin @($OnHold)) { return New-CycleResponse 403 'errore' 'la card non risulta in on-hold nella vista: aggiorna la pagina' }
        try { & $RemoveHold $id }
        catch { return New-CycleResponse 500 'errore' "on-hold non tolto: $($_.Exception.Message)" }
        if ($Update) { & $Update }
        return New-CycleResponse 202 'accodato' "on-hold tolto dalla card $id, rilettura in corso..."
    }
    if ($only -eq '/aggiorna' -and $Update) {
        if ($Method -ne 'POST') { return New-TextResponse 405 'metodo non ammesso' }
        if (-not (Test-DashboardToken $Token $ReceivedToken)) { return New-CycleResponse 403 'errore' 'token non valido: ricarica la pagina' }
        & $Update
        return New-CycleResponse 202 'accodato' 'rilettura di agenti e card in corso...'
    }
    $name = Resolve-DashboardFile $only
    if ($name) {
        if ($Method -ne 'GET') { return New-TextResponse 405 'metodo non ammesso' }
        $file = Join-Path $Folder $name
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return New-TextResponse 404 'non trovato' }
        $type = if ($name.EndsWith('.json')) { 'application/json; charset=utf-8' } else { 'text/html; charset=utf-8' }
        try { return New-DashboardResponse 200 $type ([IO.File]::ReadAllBytes($file)) }
        catch { return New-TextResponse 404 'non trovato' }
    }
    if ($Method -notin 'GET', 'POST') { return New-TextResponse 405 'metodo non ammesso' }
    New-TextResponse 404 'non trovato'
}

# L'avvio anticipato di un'attivita pianificata di DevOps.Agents: lo stesso giro di sempre. Se gira gia non ne avvia un'altra.
function Start-EarlyTask([string]$Name, [string]$AlreadyRunningMessage, [string]$StartedMessage) {
    $path = (Get-ScheduledTaskLocation).Path
    try {
        $t = Get-ScheduledTask -TaskPath $path -TaskName $Name -ErrorAction Stop
        if ("$($t.State)" -eq 'Running') { return [pscustomobject]@{ Outcome = 'inEsecuzione'; Message = $AlreadyRunningMessage } }
        Start-ScheduledTask -TaskPath $path -TaskName $Name -ErrorAction Stop
        [pscustomobject]@{ Outcome = 'avviato'; Message = $StartedMessage }
    }
    catch { [pscustomobject]@{ Outcome = 'errore'; Message = "errore: $($_.Exception.Message)" } }
}

# L'avvio del giro: l'attivita pianificata dello smistatore, lo stesso giro di sempre anticipato.
function Start-ScheduledCycle { Start-EarlyTask (Get-ScheduledTaskLocation).Name 'lo smistatore e gia in esecuzione' 'smistatore avviato' }

# L'avvio anticipato del supervisore, che e chi aggiorna la suite (D53).
function Start-ScheduledSupervisor { Start-EarlyTask (Get-ScheduledTaskNames).Supervisor 'il supervisore e gia in esecuzione' 'supervisore avviato' }

# ---- la rete -----------------------------------------------------------------------------------------------------

# Il browser ha chiuso la connessione prima della risposta (una pagina ricaricata, una scheda chiusa): non e un errore della
# vista e non va in console. HttpListener lo segnala con ERROR_NETNAME_DELETED (64) o ERROR_CONNECTION_ABORTED (1229).
function Test-ClientGone([Exception]$Failure) {
    for ($e = $Failure; $null -ne $e; $e = $e.InnerException) {
        if ($e -is [System.Net.HttpListenerException] -and $e.ErrorCode -in 64, 1229) { return $true }
    }
    $false
}

# Una richiesta di HttpListener: la passa alla logica pura e scrive la risposta. Separata da Start-ServerVista per provarla con un
# contesto finto, senza porta. Un errore non si inghiotte: va in console e il client riceve 500 con un testo.
function Invoke-RequestManagement($Ctx, [string]$Token, [string]$Folder, [scriptblock]$StartCycle, [int]$Port, [scriptblock]$Update = $null, [scriptblock]$UpdatePipeline = $null, [scriptblock]$RemoveHold = $null, $Signals = $null, [scriptblock]$SetThreshold = $null, [scriptblock]$UpdateSuite = $null, [scriptblock]$SetAutomatic = $null, [scriptblock]$SetOrder = $null, [scriptblock]$SetPause = $null, [scriptblock]$SetSystemPause = $null) {
    try {
        try {
            $rq = $Ctx.Request
            $r = Get-DashboardResponse -Method $rq.HttpMethod -Path $rq.RawUrl -ReceivedToken $rq.Headers['X-Vista-Token'] -Token $Token `
                -Folder $Folder -StartCycle $StartCycle -Update $Update -HostHeader $rq.Headers['Host'] -Port $Port -Local ([bool]$rq.IsLocal) -UpdatePipeline $UpdatePipeline `
                -RemoveHold $RemoveHold -OnHold $(if ($Signals -and $Signals.PSObject.Properties['OnHold']) { [int[]]@($Signals.OnHold) } else { [int[]]@() }) -SetThreshold $SetThreshold -UpdateSuite $UpdateSuite -SetAutomatic $SetAutomatic `
                -SetOrder $SetOrder -SetPause $SetPause -SetSystemPause $SetSystemPause -Feature $(if ($Signals -and $Signals.PSObject.Properties['Feature']) { [int[]]@($Signals.Feature) } else { [int[]]@() })
        }
        catch {
            Write-Host "vista: errore nella richiesta: $($_.Exception.Message)"
            $r = New-TextResponse 500 'errore interno della vista'
        }
        try {
            $Ctx.Response.StatusCode = $r.Code
            $Ctx.Response.ContentType = $r.Type
            $Ctx.Response.Headers['Cache-Control'] = 'no-store'
            $Ctx.Response.Headers['X-Content-Type-Options'] = 'nosniff'
            $Ctx.Response.ContentLength64 = $r.Body.Length
            $Ctx.Response.OutputStream.Write($r.Body, 0, $r.Body.Length)
        }
        catch { if (-not (Test-ClientGone $_.Exception)) { Write-Host "vista: risposta non scritta: $($_.Exception.Message)" } }
    }
    finally { try { $Ctx.Response.Close() } catch { } }
}
# Apre il listener su http://localhost:<porta>/. Ritorna l'oggetto del server; se la porta e occupata lancia.
# Prendi e Gestisci sono i due scriptblock che Invoke-RichiesteVista usa: cosi il ciclo si prova senza una porta vera.
function Start-DashboardServer([int]$Port, [string]$Folder, [string]$Token, [scriptblock]$StartCycle, [scriptblock]$RemoveHold = $null, [scriptblock]$SetThreshold = $null, [scriptblock]$UpdateSuite = $null, [scriptblock]$SetAutomatic = $null, [scriptblock]$SetOrder = $null, [scriptblock]$SetPause = $null, [scriptblock]$SetSystemPause = $null) {
    $l = [System.Net.HttpListener]::new()
    $l.Prefixes.Add("http://localhost:$Port/")
    $l.Start()
    # Segnali.Aggiorna: POST /aggiorna lo accende, Invoke-RichiesteVista ritorna subito e la vista rilegge Azure DevOps e lo spegne.
    # Segnali.AggiornaPipeline: lo stesso per POST /aggiorna-pipeline, che fa rileggere solo le pipeline.
    # Segnali.InAttesa: gli id delle card che la vista mostra in on-hold, la lista bianca di POST /togli-attesa; la vista la riscrive a ogni lettura di Azure DevOps.
    # Segnali.Feature (D60): gli id delle Feature aperte dell'ultima lettura, la lista bianca di POST /ordine e /pausa.
    $signals = [pscustomobject]@{ Update = $false; UpdatePipeline = $false; OnHold = @(); Feature = @() }
    $update = { $signals.Update = $true }.GetNewClosure()
    $updatePipeline = { $signals.UpdatePipeline = $true }.GetNewClosure()
    $manage = { param($Ctx) Invoke-RequestManagement $Ctx $Token $Folder $StartCycle $Port $update $updatePipeline $RemoveHold $signals $SetThreshold $UpdateSuite $SetAutomatic $SetOrder $SetPause $SetSystemPause }.GetNewClosure()
    [pscustomobject]@{ Listener = $l; Port = $Port; Hold = $null; Signals = $signals; Take = { $l.GetContextAsync() }.GetNewClosure(); Manage = $manage }
}

# Serve le richieste che arrivano per $Secondi, poi ritorna: sostituisce l'attesa fra un disegno e l'altro. Non blocca mai piu
# di 200 ms su una richiesta sola, quindi il disegno riparte sempre in orario (a meno di quanto dura una richiesta).
function Invoke-DashboardRequests($Server, [int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        $rest = ($end - (Get-Date)).TotalMilliseconds
        if ($rest -le 0) { break }
        try {
            if ($null -eq $Server.Hold) { $Server.Hold = & $Server.Take }
            if ($Server.Hold.Wait([int][math]::Min(200, [math]::Ceiling($rest)))) {
                $ctx = $Server.Hold.Result
                $Server.Hold = $null
                & $Server.Manage $ctx
                # una rilettura chiesta dalla pagina non aspetta la fine dei secondi
                if ($Server.PSObject.Properties['Signals'] -and ($Server.Signals.Update -or ($Server.Signals.PSObject.Properties['UpdatePipeline'] -and $Server.Signals.UpdatePipeline))) { break }
            }
        }
        catch {
            # il listener e chiuso o la richiesta e fallita: si riprova al prossimo giro d'attesa senza girare a vuoto
            $Server.Hold = $null
            Start-Sleep -Milliseconds ([int][math]::Min(200, [math]::Max(1, $rest)))
        }
    }
}

# Libera la porta: Stop e Close. Sicuro se chiamato piu volte.
function Stop-DashboardServer($Server) {
    if ($null -eq $Server) { return }
    try { $Server.Listener.Stop() } catch { }
    try { $Server.Listener.Close() } catch { }
}

Export-ModuleMember -Function Get-DashboardPort, New-DashboardToken, Test-DashboardToken, Resolve-DashboardFile, Get-DashboardResponse, Start-ScheduledCycle, Start-ScheduledSupervisor, Start-EarlyTask,
    Invoke-RequestManagement, Start-DashboardServer, Invoke-DashboardRequests, Stop-DashboardServer
