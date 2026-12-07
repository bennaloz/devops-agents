Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'Comune.psm1') -Global
Import-Module (Join-Path $PSScriptRoot 'Aggiornamento.psm1') -Global

# D53: il riquadro Suite della vista. Qui le frasi e gli allarmi che la pagina mostra; i dati e le regole sono di Aggiornamento.psm1 (che
# scrive aggiornamento.json) e il disegno e di VistaHtml.psm1 (Format-SezioneSuite). La vista non aggiorna niente: legge.

# Una frase per requisito mancante, per la vista, il log e Telegram. Legge sia la forma di Get-RequisitiMancanti sia quella salvata in aggiornamento.json.
function Format-MissingRequirement($R) {
    $name = [string](Get-Field $R 'Name'); if (-not $name) { $name = [string](Get-Field $R 'name') }
    $request = [string](Get-Field $R 'Request'); if (-not $request) { $request = [string](Get-Field $R 'request') }
    $trov = [string](Get-Field $R 'Found'); if (-not $trov) { $trov = [string](Get-Field $R 'found') }
    if ($trov) { "$name`: serve la versione $request o piu nuova, c'e la $trov" } else { "$name`: serve la versione $request o piu nuova, ma non e installato o non risponde" }
}

# Cosa mostra la vista (riquadro Suite) dallo stato di aggiornamento.json e dall'interruttore di impostazioni.json. Solo regole di
# lettura: la vista non aggiorna niente. Stato e la frase dell'ultimo esito, Allarme dice se chi guarda deve fare qualcosa.
function ConvertTo-SuiteModel($State, [bool]$Automatic) {
    $m = [ordered]@{ Read = $false; Channel = $null; Automatic = $Automatic; Installed = 'non nota'; Available = $null; LastCheck = 'mai'
        CheckError = $null; Outcome = $null; State = 'nessun controllo ancora fatto dal supervisore'; Alarm = $false; Pr = @() }
    if ($null -eq $State -or @($State.Keys).Count -eq 0) { return [pscustomobject]$m }
    $m.Read = $true
    $m.Channel = [string](Get-Field $State 'channel')
    $m.Installed = Format-SuiteVersion (Get-Field $State 'installed')
    $disp = Get-Field $State 'available'
    $m.Available = if ($disp) { Format-SuiteVersion $disp } else { $null }
    $c = ConvertTo-DataUtc (Get-Field $State 'lastCheck')
    $m.LastCheck = if ($c) { $c.ToLocalTime().ToString('dd/MM HH:mm', [cultureinfo]::InvariantCulture) } else { 'mai' }
    $m.CheckError = [string](Get-Field $State 'checkError')
    $m.Pr = @(@(Get-Field $State 'incomingPr') | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ Numero = [int](Get-Field $_ 'numero'); Title = [string](Get-Field $_ 'title'); Url = [string](Get-Field $_ 'url') } })
    $e = Get-Field $State 'lastOutcome'
    $name = [string](Get-Field $e 'outcome')
    $m.Outcome = $name
    $channel = if ($m.Channel) { "origin/$($m.Channel)" } else { 'origin' }
    switch ($name) {
        'aggiornato' { $m.State = "aggiornata all'ultima versione$(if ($m.Available) { ' disponibile' })" }
        'daAggiornare' { $m.State = "c'e una versione nuova e l'aggiornamento automatico e spento: premi Aggiorna adesso" }
        'inAttesaSessioni' {
            $da = ConvertTo-DataUtc (Get-Field $e 'from')
            $m.State = "in attesa che finiscano le sessioni degli agenti$(if ($da) { ' (dal ' + $da.ToLocalTime().ToString('dd/MM HH:mm', [cultureinfo]::InvariantCulture) + ')' })"
            if ([bool](Get-Field $e 'beyondThreshold')) { $m.State += ': l''attesa dura da molto, non forzo'; $m.Alarm = $true }
        }
        'requisitiMancanti' { $m.State = 'non aggiorno, la versione nuova chiede di piu: ' + ((@(Get-Field $e 'list') | ForEach-Object { Format-MissingRequirement $_ }) -join '; '); $m.Alarm = $true }
        'modificheLocali' { $m.State = 'non aggiorno, la copia ha modifiche locali: ' + (@(Get-Field $e 'file') -join ', '); $m.Alarm = $true }
        'copiaAvanti' { $m.State = "non aggiorno: la copia e avanti rispetto a $channel"; $m.Alarm = $true }
        'divergente' { $m.State = "non aggiorno: la copia e divergente da $channel"; $m.Alarm = $true }
        'ramoCanaleDivergente' { $m.State = "non aggiorno: il ramo locale $($m.Channel) ha commit che $channel non ha, e passare al canale li perderebbe: sistemali a mano"; $m.Alarm = $true }
        'fallitoTornatoIndietro' {
            $m.State = "l'ultimo aggiornamento e fallito ed e tornato alla versione di prima (commit scartato $(([string](Get-Field $e 'discardedCommit')).Substring(0, [math]::Min(7, ([string](Get-Field $e 'discardedCommit')).Length)))): $(Get-Field $e 'error')"
            $m.Alarm = $true
        }
        'errore' { $m.State = "errore: $(Get-Field $e 'error')"; $m.Alarm = $true }
        default { $m.State = if ($name) { $name } else { $m.State } }
    }
    if ($m.CheckError) { $m.Alarm = $true }
    [pscustomobject]$m
}

Export-ModuleMember -Function Format-MissingRequirement, ConvertTo-SuiteModel
