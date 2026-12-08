# Hook PreToolUse su Bash, PowerShell e WebFetch: nelle sessioni del collaudatore rifiuta un comando che nomina un host
# diverso da quelli ammessi. Ammessi: gli host degli urlTest di config/mappa.json (qualunque porta: sullo stesso host
# gira anche Keycloak di Test), l'host degli ambienti di collaudo Docker (D59, `host` di config/collaudo.json), Azure DevOps
# (per az in lettura), localhost e 127.0.0.1.
# L'elenco si ricava a ogni chiamata dalla mappa del repo da cui gira l'hook: una voce nuova vale subito.
# E' un presidio contro l'errore (un indirizzo di produzione copiato da una configurazione), non una recinzione: legge
# solo il testo del comando, quindi un URL costruito in una variabile non lo vede.
# Vale solo con ATTREZZI_RUOLO=collaudatore (lo imposta Start-SessioneRuolo). Altrove non fa niente.
# Exit 2 = chiamata bloccata, lo stderr torna al modello. Exit 0 = passa.
$ErrorActionPreference = 'Stop'

if ($env:ATTREZZI_RUOLO -ne 'collaudatore') { exit 0 }

function Deny([string] $message) {
    [Console]::Error.WriteLine($message)
    exit 2
}

try {
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
}
catch {
    [Console]::Error.WriteLine("hook: input non interpretabile, controllo saltato - $_")
    exit 0
}

$text = (@([string] $payload.tool_input.command, [string] $payload.tool_input.url) | Where-Object { $_ }) -join "`n"
if ([string]::IsNullOrWhiteSpace($text)) { exit 0 }

$map = Join-Path (Split-Path $PSScriptRoot -Parent) 'config/mappa.json'
$allowed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($h in 'acme.visualstudio.com', 'dev.azure.com', 'localhost', '127.0.0.1') { [void] $allowed.Add($h) }
try {
    $mapData = Get-Content -LiteralPath $map -Raw -Encoding UTF8 | ConvertFrom-Json
    # un'area con il codice su GitHub: il collaudatore legge PR e run da GitHub come da Azure DevOps
    if (@($mapData.areas | Where-Object { $_ -and $_.PSObject.Properties['source'] -and $_.source -eq 'github' }).Count -gt 0) { foreach ($h in 'github.com', 'api.github.com') { [void] $allowed.Add($h) } }
    if ($mapData.PSObject.Properties['organization'] -and $mapData.organization -and ([uri] $mapData.organization).Host) { [void] $allowed.Add(([uri] $mapData.organization).Host) }
    foreach ($a in $mapData.areas) {
        if ($a.urlTest -and ([uri] $a.urlTest).Host) { [void] $allowed.Add(([uri] $a.urlTest).Host) }
    }
}
catch {
    Deny "Bloccato: non riesco a leggere gli host di Test da $map ($_). Chiudi con ESITO=bloccato."
}

# D59: l'host degli ambienti Docker di collaudo (oggi localhost, domani un server)
$acceptanceFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'config/collaudo.json'
if (Test-Path -LiteralPath $acceptanceFile) {
    try {
        $acceptanceHost = [string](Get-Content -LiteralPath $acceptanceFile -Raw -Encoding UTF8 | ConvertFrom-Json).host
        if ($acceptanceHost) { [void] $allowed.Add($acceptanceHost) }
    }
    catch {
        Deny "Bloccato: non riesco a leggere l'host degli ambienti di collaudo da $acceptanceFile ($_). Chiudi con ESITO=bloccato."
    }
}

$found = [System.Collections.Generic.List[string]]::new()
# http(s)://[utente@]host[:porta]
foreach ($m in [regex]::Matches($text, '(?i)\bhttps?://(?:[^/\s@"''`]*@)?(?<h>[^/:\s"''`?#\)\]]+)')) { $found.Add($m.Groups['h'].Value) }
# host senza schema: dopo -Uri, o come primo argomento non-opzione di curl / wget
$senza = '(?i)(?:-Uri\s+|\b(?:curl|wget)(?:\.exe)?\s+(?:-\S+\s+)*)["'']?(?<h>[a-z0-9][a-z0-9-]*(?:\.[a-z0-9-]+)+)(?::\d+)?(?:[/"''\s;|&]|$)'
foreach ($m in [regex]::Matches($text, $senza)) {
    $h = $m.Groups['h'].Value
    if ($h -match '^(?i)https?$') { continue }
    $found.Add($h)
}

foreach ($h in $found) {
    # un host costruito con variabili ($, {, %) non si puo valutare: passa
    if ($h -match '[${}%]') { continue }
    if (-not $allowed.Contains($h.TrimEnd('.'))) {
        Deny @"
Bloccato: l'host '$h' non e' tra quelli che il collaudatore puo chiamare.

Gli host ammessi sono quelli degli urlTest di config/mappa.json (ambiente di Test, qualunque porta), l'host degli
ambienti di collaudo di config/collaudo.json, Azure DevOps, localhost e 127.0.0.1. Se per provare la card ti serviva davvero questo indirizzo, chiudi con ESITO=bloccato e scrivi
il motivo sulla card.
"@
    }
}
exit 0
