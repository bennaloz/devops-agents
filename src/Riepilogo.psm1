Set-StrictMode -Version Latest

# Il riepilogo per card e per settimana (D62): quanto costa una card e quante volte torna indietro, letto dai due registri che
# lo smistatore scrive gia (registro-sessioni.jsonl, registro-apprendimento.jsonl). Serve a vedere se un cambio (un modello,
# una lezione, un controllo nuovo) migliora qualcosa: senza un prima e un dopo non si sa. Funzioni pure, piu la lettura.

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global

# Le righe di un registro jsonl; un file che non c'e e un registro vuoto, una riga illeggibile si salta.
function Read-Registro([string]$Percorso) {
    if (-not (Test-Path -LiteralPath $Percorso)) { return @() }
    @(Read-RigheCondivise $Percorso | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
        try { $_ | ConvertFrom-Json } catch { }
    })
}

function Get-TokenRiga($R) {
    [int64](Get-Campo $R 'tokenIn') + [int64](Get-Campo $R 'tokenOut') + [int64](Get-Campo $R 'cacheLetti') + [int64](Get-Campo $R 'cacheScritti')
}

function Get-MinutiRiga($R) {
    $i = ConvertTo-DataUtc (Get-Campo $R 'inizio'); $f = ConvertTo-DataUtc (Get-Campo $R 'fine')
    if ($null -eq $i -or $null -eq $f -or $f -lt $i) { return 0.0 }
    ($f - $i).TotalMinutes
}

# Una riga per card. Revisione al primo colpo: la prima sessione del reviewer ha esito superata. Giri: le sessioni del
# reviewer con rilievi bloccanti e quelle del collaudatore respinte. On-hold e correzioni dal registro dell'apprendimento.
function Get-RiepilogoCard {
    [CmdletBinding()]
    param($Sessioni = @(), $Apprendimento = @())
    $perCard = @{}
    foreach ($s in @($Sessioni)) {
        if ($null -eq $s) { continue }
        $id = [int](Get-Campo $s 'card')
        if (-not $perCard.Contains($id)) { $perCard[$id] = [System.Collections.Generic.List[object]]::new() }
        $perCard[$id].Add($s)
    }
    $app = @(@($Apprendimento) | Where-Object { $null -ne $_ })
    foreach ($id in ($perCard.Keys | Sort-Object)) {
        $righe = @($perCard[$id] | Sort-Object { [string](Get-Campo $_ 'inizio') })
        $rev = @($righe | Where-Object { (Get-Campo $_ 'ruolo') -eq 'reviewer' -and (Get-Campo $_ 'esito') -ne 'errore' })
        $coll = @($righe | Where-Object { (Get-Campo $_ 'ruolo') -eq 'collaudatore' })
        $mie = @($app | Where-Object { [int](Get-Campo $_ 'card') -eq $id })
        $onHold = @($mie | Where-Object { (Get-Campo $_ 'tipo') -eq 'onHold' })
        $ruoli = [ordered]@{}
        foreach ($g in ($righe | Group-Object { [string](Get-Campo $_ 'ruolo') } | Sort-Object Name)) { $ruoli[$g.Name] = $g.Count }
        [pscustomobject]@{
            Card = $id
            Repo = [string](Get-Campo $righe[0] 'repo')
            Inizio = [string](Get-Campo $righe[0] 'inizio')
            Fine = [string](Get-Campo $righe[-1] 'fine')
            Sessioni = $righe.Count
            PerRuolo = $ruoli
            Token = [int64](($righe | ForEach-Object { Get-TokenRiga $_ } | Measure-Object -Sum).Sum)
            MinutiAgente = [math]::Round([double](($righe | ForEach-Object { Get-MinutiRiga $_ } | Measure-Object -Sum).Sum), 1)
            RevisionePrimoColpo = $(if ($rev.Count -gt 0) { (Get-Campo $rev[0] 'esito') -eq 'superata' } else { $null })
            GiriRevisione = @($rev | Where-Object { (Get-Campo $_ 'esito') -eq 'bloccante' }).Count
            CollaudiRespinti = @($coll | Where-Object { (Get-Campo $_ 'esito') -eq 'respinta' }).Count
            Errori = @($righe | Where-Object { (Get-Campo $_ 'esito') -in 'errore', 'limite' }).Count
            Bloccati = @($righe | Where-Object { (Get-Campo $_ 'esito') -eq 'bloccato' }).Count
            OnHold = $onHold.Count
            MotiviOnHold = @($onHold | ForEach-Object { [string](Get-Campo $_ 'motivo') } | Where-Object { $_ })
            Correzioni = @($mie | Where-Object { (Get-Campo $_ 'tipo') -eq 'correzione' }).Count
            LezioniApplicate = @($mie | Where-Object { (Get-Campo $_ 'tipo') -eq 'lezioneApplicata' }).Count
        }
    }
}

# Il lunedi (UTC) della settimana di una data.
function Get-InizioSettimana([datetime]$Data) {
    $d = $Data.ToUniversalTime().Date
    $d.AddDays(-(([int]$d.DayOfWeek + 6) % 7))
}

# Le card raggruppate per la settimana della loro ultima sessione: quante, quanto costano in media, quante passano la
# revisione al primo colpo, quante finiscono in on-hold. Una card ancora aperta conta nella settimana dell'ultima sessione.
function Get-RiepilogoSettimane {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Card)
    foreach ($g in (@($Card) | Where-Object { $_ -and (ConvertTo-DataUtc $_.Fine) } | Group-Object { (Get-InizioSettimana (ConvertTo-DataUtc $_.Fine)).ToString('yyyy-MM-dd') } | Sort-Object Name)) {
        $c = @($g.Group)
        $rivisti = @($c | Where-Object { $null -ne $_.RevisionePrimoColpo })
        [pscustomobject]@{
            Settimana = $g.Name
            Card = $c.Count
            TokenMedi = [int64](($c | Measure-Object Token -Average).Average)
            MinutiMedi = [math]::Round([double](($c | Measure-Object MinutiAgente -Average).Average), 1)
            PrimoColpo = $(if ($rivisti.Count) { [math]::Round(@($rivisti | Where-Object RevisionePrimoColpo).Count / $rivisti.Count, 2) } else { $null })
            GiriRevisioneMedi = [math]::Round([double](($c | Measure-Object GiriRevisione -Average).Average), 2)
            ConOnHold = @($c | Where-Object { $_.OnHold -gt 0 }).Count
            Errori = [int](($c | Measure-Object Errori -Sum).Sum)
        }
    }
}

Export-ModuleMember -Function Read-Registro, Get-RiepilogoCard, Get-RiepilogoSettimane, Get-InizioSettimana
