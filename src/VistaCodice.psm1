#requires -Version 7
# Il riavvio della vista quando cambia il suo codice. Funzioni pure sulle date dei file: Vista.ps1 le chiama a ogni giro
# di -Segui. Dopo un merge e un git pull la vista altrimenti continuerebbe a disegnare con il codice caricato all'avvio.
Set-StrictMode -Version Latest

# Le date di scrittura dei file che fanno la vista: src/*.ps1, src/*.psm1 e config/*.json sotto la radice, per percorso relativo.
function Get-CodeDate([string]$Root) {
    $d = @{}
    foreach ($sp in @(@('src', '*.ps1'), @('src', '*.psm1'), @('config', '*.json'))) {
        $folder = Join-Path $Root $sp[0]
        foreach ($f in @(Get-ChildItem -LiteralPath $folder -File -Filter $sp[1] -ErrorAction SilentlyContinue)) {
            $d["$($sp[0])/$($f.Name)"] = $f.LastWriteTimeUtc
        }
    }
    $d
}

# Cosa e cambiato rispetto all'avvio, come testo stabile (stessi cambiamenti = stesso testo); $null se niente e cambiato.
function Get-CodeChange($Base, $Current) {
    $diff = foreach ($k in @(@($Base.Keys) + @($Current.Keys) | Sort-Object -Unique)) {
        $a = if ($Base.ContainsKey($k)) { $Base[$k].Ticks } else { 'assente' }
        $b = if ($Current.ContainsKey($k)) { $Current[$k].Ticks } else { 'assente' }
        if ($a -ne $b) { "$k=$b" }
    }
    if ($diff) { @($diff) -join ';' } else { $null }
}

# Riavvia solo se lo stesso cambiamento si vede in due giri di fila: un pull a meta scrittura cambia ancora al giro dopo.
function Get-RestartOutcome($Base, $Current, $PreviousChange) {
    $change = Get-CodeChange $Base $Current
    [pscustomobject]@{ Change = $change; Restart = ($null -ne $change -and $change -eq $PreviousChange) }
}

# ---- il supervisore -------------------------------------------------------------------------------------------------
# Con -Segui il processo lanciato dall'utente non disegna: lancia la vista come figlio e lo rilancia ogni volta che esce con
# il codice di riavvio. I processi restano due qualunque sia il numero di riavvii (un rilancio dal figlio li annidarebbe).

# Il codice con cui il figlio dice "il mio codice e cambiato, rilanciami". Un codice qualunque non e un riavvio.
function Get-RestartCode { 75 }

# Gli argomenti da dare al figlio: gli stessi dell'utente (switch senza valore, gli altri col valore). -Apri solo al primo
# figlio: la pagina gia aperta si aggiorna da sola e a ogni merge si aprirebbe una scheda nuova.
function Get-ChildArguments($Parameters, [bool]$First) {
    $a = [System.Collections.Generic.List[string]]::new()
    foreach ($k in @($Parameters.Keys | Sort-Object)) {
        if ($k -eq 'Open' -and -not $First) { continue }
        $v = $Parameters[$k]
        if ($v -is [switch]) { if ($v.IsPresent) { $a.Add("-$k") } }
        else { $a.Add("-$k"); $a.Add([string]$v) }
    }
    $a.ToArray()
}

# Il ciclo: $AvviaFiglio riceve $true al primo giro e restituisce il codice di uscita del figlio (lo fa girare e aspetta).
# Ritorna il codice con cui il supervisore deve terminare.
function Invoke-DashboardSupervisor([scriptblock]$StartChild) {
    $first = $true
    while ($true) {
        $code = [int](& $StartChild $first)
        if ($code -ne (Get-RestartCode)) { return $code }
        $first = $false
    }
}

Export-ModuleMember -Function Get-CodeDate, Get-CodeChange, Get-RestartOutcome, Get-RestartCode, Get-ChildArguments, Invoke-DashboardSupervisor
