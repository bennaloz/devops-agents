# Hook PreToolUse su Edit e Write, attivo in ogni sessione: quando il contesto della sessione supera una soglia di
# token, avvisa l'utente che e' un buon momento per /compact. Non blocca niente.
#
# Ogni chiamata al modello rilegge tutto il contesto: una sessione lunga costa di piu' a ogni passo. Compattare a
# fine fase (dopo l'esplorazione, a un pezzo finito) costa meno che lasciar decidere l'auto-compattazione a meta'
# lavoro. Idea presa da suggest-compact.js di ECC: si misura il contesto vero, non il numero di chiamate ai tool.
#
# Il contesto e' l'ultimo "usage" del transcript: input_tokens + cache_read_input_tokens + cache_creation_input_tokens.
# Avviso alla prima soglia, poi a ogni intervallo in piu'. Lo stato per sessione sta in un file nella cartella temp.
#   COMPACT_SOGLIA_TOKEN     prima soglia (default 150000)
#   COMPACT_INTERVALLO_TOKEN crescita fra un avviso e il successivo (default 75000)
# Exit sempre 0: un errore qui non deve fermare il lavoro.
$ErrorActionPreference = 'Stop'

function Get-Integer([string]$value, [int]$default) {
    $n = 0
    if ([int]::TryParse($value, [ref]$n) -and $n -gt 0) { $n } else { $default }
}

try {
    $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $transcript = [string] $payload.transcript_path
    $session = [string] $payload.session_id
    if ([string]::IsNullOrWhiteSpace($transcript) -or -not (Test-Path -LiteralPath $transcript)) { exit 0 }
    if ([string]::IsNullOrWhiteSpace($session)) { $session = [IO.Path]::GetFileNameWithoutExtension($transcript) }

    $threshold = Get-Integer $env:COMPACT_SOGLIA_TOKEN 150000
    $interval = Get-Integer $env:COMPACT_INTERVALLO_TOKEN 75000

    # Si legge solo la coda del file: il transcript arriva a decine di MB.
    $queue = 512KB
    $stream = [IO.File]::Open($transcript, 'Open', 'Read', 'ReadWrite')
    try {
        $start = [Math]::Max(0, $stream.Length - $queue)
        $stream.Seek($start, 'Begin') | Out-Null
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
    }
    finally { $stream.Dispose() }

    $token = 0
    $lines = $text -split "`n"
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if ($line -notmatch '"usage"' -or $line -match '"isSidechain":true') { continue }
        try { $areaEntry = $line | ConvertFrom-Json } catch { continue }  # la prima riga della coda puo' essere tagliata
        $u = $areaEntry.message.usage
        if (-not $u) { continue }
        $token = [int64]$u.input_tokens + [int64]$u.cache_read_input_tokens + [int64]$u.cache_creation_input_tokens
        break
    }
    if ($token -lt $threshold) { exit 0 }

    # Gradino raggiunto: 0 alla soglia, 1 a soglia+intervallo, ... Si avvisa una volta per gradino.
    $step = [Math]::Floor(($token - $threshold) / $interval)
    $safeName = $session -replace '[^\w-]', '_'
    $state = Join-Path ([IO.Path]::GetTempPath()) "claude-compact-$safeName.txt"
    $last = -1
    $read = 0
    if ((Test-Path -LiteralPath $state) -and [int]::TryParse((Get-Content -LiteralPath $state -Raw).Trim(), [ref]$read)) { $last = $read }
    if ($step -le $last) { exit 0 }
    Set-Content -LiteralPath $state -Value $step -NoNewline

    # I file di stato delle sessioni vecchie si tolgono dopo 14 giorni.
    Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'claude-compact-*.txt' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-14) } |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $k = [Math]::Round($token / 1000)
    $message = "Contesto a ${k}k token: se hai chiuso una fase, e' un buon momento per /compact."
    @{ systemMessage = $message } | ConvertTo-Json -Compress
}
catch {
    [Console]::Error.WriteLine("suggest-compact: controllo saltato - $_")
}
exit 0
