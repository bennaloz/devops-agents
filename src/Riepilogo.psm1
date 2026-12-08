Set-StrictMode -Version Latest

# Il riepilogo per card e per settimana (D62): quanto costa una card e quante volte torna indietro, letto dai due registri che
# lo smistatore scrive gia (registro-sessioni.jsonl, registro-apprendimento.jsonl). Serve a vedere se un cambio (un modello,
# una lezione, un controllo nuovo) migliora qualcosa: senza un prima e un dopo non si sa. Funzioni pure, piu la lettura.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'StoredData.psm1') -Global

# Le righe di un registro jsonl; un file che non c'e e un registro vuoto, una riga illeggibile si salta.
function Read-Log([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    @(Read-SharedLines $Path | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
        try { $_ | ConvertFrom-StoredJson } catch { }
    })
}

function Get-LineToken($R) {
    [int64](Get-Field $R 'tokenIn') + [int64](Get-Field $R 'tokenOut') + [int64](Get-Field $R 'cacheReads') + [int64](Get-Field $R 'cacheWrites')
}

function Get-LineMinutes($R) {
    $i = ConvertTo-DataUtc (Get-Field $R 'start'); $f = ConvertTo-DataUtc (Get-Field $R 'end')
    if ($null -eq $i -or $null -eq $f -or $f -lt $i) { return 0.0 }
    ($f - $i).TotalMinutes
}

# Una riga per card. Revisione al primo colpo: la prima sessione del reviewer ha esito superata. Giri: le sessioni del
# reviewer con rilievi bloccanti e quelle del collaudatore respinte. On-hold e correzioni dal registro dell'apprendimento.
function Get-CardSummary {
    [CmdletBinding()]
    param($Sessions = @(), $Learning = @())
    $perCard = @{}
    foreach ($s in @($Sessions)) {
        if ($null -eq $s) { continue }
        $id = [int](Get-Field $s 'card')
        if (-not $perCard.Contains($id)) { $perCard[$id] = [System.Collections.Generic.List[object]]::new() }
        $perCard[$id].Add($s)
    }
    $app = @(@($Learning) | Where-Object { $null -ne $_ })
    foreach ($id in ($perCard.Keys | Sort-Object)) {
        $lines = @($perCard[$id] | Sort-Object { [string](Get-Field $_ 'start') })
        $revision = @($lines | Where-Object { (Get-Field $_ 'role') -eq 'reviewer' -and (Get-Field $_ 'outcome') -ne 'errore' })
        $acceptance = @($lines | Where-Object { (Get-Field $_ 'role') -eq 'collaudatore' })
        $my = @($app | Where-Object { [int](Get-Field $_ 'card') -eq $id })
        $onHold = @($my | Where-Object { (Get-Field $_ 'type') -eq 'onHold' })
        $roles = [ordered]@{}
        foreach ($g in ($lines | Group-Object { [string](Get-Field $_ 'role') } | Sort-Object Name)) { $roles[$g.Name] = $g.Count }
        [pscustomobject]@{
            Card = $id
            Repo = [string](Get-Field $lines[0] 'repo')
            Start = [string](Get-Field $lines[0] 'start')
            End = [string](Get-Field $lines[-1] 'end')
            Sessions = $lines.Count
            ByRole = $roles
            Token = [int64](($lines | ForEach-Object { Get-LineToken $_ } | Measure-Object -Sum).Sum)
            AgentMinutes = [math]::Round([double](($lines | ForEach-Object { Get-LineMinutes $_ } | Measure-Object -Sum).Sum), 1)
            FirstTryReview = $(if ($revision.Count -gt 0) { (Get-Field $revision[0] 'outcome') -eq 'superata' } else { $null })
            ReviewCycles = @($revision | Where-Object { (Get-Field $_ 'outcome') -eq 'bloccante' }).Count
            RejectedAcceptances = @($acceptance | Where-Object { (Get-Field $_ 'outcome') -eq 'respinta' }).Count
            Errors = @($lines | Where-Object { (Get-Field $_ 'outcome') -in 'errore', 'limite' }).Count
            Blocked = @($lines | Where-Object { (Get-Field $_ 'outcome') -eq 'bloccato' }).Count
            OnHold = $onHold.Count
            OnHoldReasons = @($onHold | ForEach-Object { [string](Get-Field $_ 'reason') } | Where-Object { $_ })
            Corrections = @($my | Where-Object { (Get-Field $_ 'type') -eq 'correzione' }).Count
            AppliedLessons = @($my | Where-Object { (Get-Field $_ 'type') -eq 'lezioneApplicata' }).Count
        }
    }
}

# Il lunedi (UTC) della settimana di una data.
function Get-WeekStart([datetime]$Data) {
    $d = $Data.ToUniversalTime().Date
    $d.AddDays(-(([int]$d.DayOfWeek + 6) % 7))
}

# Le card raggruppate per la settimana della loro ultima sessione: quante, quanto costano in media, quante passano la
# revisione al primo colpo, quante finiscono in on-hold. Una card ancora aperta conta nella settimana dell'ultima sessione.
function Get-WeeksSummary {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Card)
    foreach ($g in (@($Card) | Where-Object { $_ -and (ConvertTo-DataUtc $_.End) } | Group-Object { (Get-WeekStart (ConvertTo-DataUtc $_.End)).ToString('yyyy-MM-dd') } | Sort-Object Name)) {
        $c = @($g.Group)
        $reviewed = @($c | Where-Object { $null -ne $_.FirstTryReview })
        [pscustomobject]@{
            Week = $g.Name
            Card = $c.Count
            AverageTokens = [int64](($c | Measure-Object Token -Average).Average)
            AverageMinutes = [math]::Round([double](($c | Measure-Object AgentMinutes -Average).Average), 1)
            FirstTry = $(if ($reviewed.Count) { [math]::Round(@($reviewed | Where-Object FirstTryReview).Count / $reviewed.Count, 2) } else { $null })
            AverageReviewCycles = [math]::Round([double](($c | Measure-Object ReviewCycles -Average).Average), 2)
            ConOnHold = @($c | Where-Object { $_.OnHold -gt 0 }).Count
            Errors = [int](($c | Measure-Object Errors -Sum).Sum)
        }
    }
}

Export-ModuleMember -Function Read-Log, Get-CardSummary, Get-WeeksSummary, Get-WeekStart
