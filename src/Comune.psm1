Set-StrictMode -Version Latest

# I fatti che servono a piu moduli e stanno qui una volta sola: la cartella dei dati locali, la lettura di un campo,
# la lettura di una data, il passaggio dal nome di uno stato alla sua chiave di config/stati.json.

# La cartella dati e una sola per lo smistatore, per card.ps1 e per gli avvisi. Chi lancia una sessione imposta
# ATTREZZI_DATI nel processo figlio: cosi card.ps1 scrive dove lo smistatore legge, anche con -CartellaDati.
function Get-DataFolder {
    if (-not [string]::IsNullOrWhiteSpace($env:ATTREZZI_DATI)) { return $env:ATTREZZI_DATI }
    Join-Path $env:LOCALAPPDATA 'DevOps.Agents'
}

# Un campo di un oggetto o di un dizionario; null se non c'e.
function Get-Field($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    $null
}

# Una data come DateTime UTC; una stringa senza fuso si legge come UTC. Null se vuota o illeggibile.
function ConvertTo-DataUtc($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return $d }
    $null
}

# I ruoli che lavorano una card, nell'ordine del flusso: chi la prende per primo e chi per ultimo. La vista ne fa le colonne degli agenti;
# l'ufficio ci riconosce una consegna in avanti da un rimando indietro. Un ruolo fuori da qui (mentore, supervisore) non e nel flusso.
function Get-FlowRoles { @('responsabile', 'dev', 'reviewer', 'collaudatore') }

# Dal nome vero di uno stato alla chiave di stati.json. Le chiavi tag* sono nomi di tag e le task* stati dei task: non sono stati di card.
function Get-StateKey($States, [string]$Name) {
    if (-not $Name) { return $null }
    $keys = if ($States -is [System.Collections.IDictionary]) { @($States.Keys) } else { @($States.PSObject.Properties.Name) }
    foreach ($k in $keys) {
        if ($k -like 'tag*' -or $k -like 'task*' -or $k -like 'feature*') { continue }
        if ((Get-Field $States $k) -ieq $Name) { return $k }
    }
    $null
}

# I tre stati in cui una card sta sull'ambiente di Test (chiavi di config/stati.json), nell'ordine del flusso: il deploy, la
# prova del collaudatore, la prova di una persona. L'ambiente e uno, quindi per i limiti contano tutti e tre allo stesso modo.
# E la sola definizione: chi deve chiedere "e in Test?" usa questa.
function Get-StatesInTest { @('deployingToTest', 'automatedTest', 'humanTest') }

# Gli stati in cui la card ha un ramo (e un worktree) che avanza verso develop: da In development a Ready to release. In feature
# branch (D52) e la card della funzionalita con la PR gia unita nel ramo della funzionalita: il worktree c'e ancora finche
# RimuoviWorktree non lo toglie.
# D62: il posto in sviluppo (cardInSviluppoPerRepo). Per una voce della mappa con il recinto (controllato sui file della PR) e
# con postoSviluppoPerComponente in config/limiti.json il posto e del componente: due card dello stesso repo su componenti
# diversi lavorano insieme. Altrimenti e del repo, come prima. E la sola definizione: la usano il giro, lo smistatore e Decisioni.
function Get-DevelopmentSlotKey($AreaEntry, $Limits) {
    $repo = [string](Get-Field $AreaEntry 'repo')
    if ((Get-Field $Limits 'developmentSlotPerComponent') -eq $true -and @(Get-Field $AreaEntry 'scope' | Where-Object { $_ }).Count -gt 0) {
        return "$repo/$([string](Get-Field $AreaEntry 'component'))"
    }
    $repo
}

function Get-StatesWithBranch { @('inDevelopment', 'inReview') + @(Get-StatesInTest) + @('readyToMerge', 'inFeatureBranch', 'readyToDeployTest', 'readyToRelease') }

# Il ramo verso cui va la PR della card (D52): quello salvato nello stato della card alla creazione del worktree (il ramo della
# funzionalita), develop per le card isolate e per lo stato di prima di D52, che non lo ha. E il solo posto da cui ApriPr, la lettura
# della PR, RimuoviWorktree e la sessione di dev e reviewer (ATTREZZI_BASE) sanno la destinazione.
function Get-CardDestination($Sc) {
    $d = Get-Field $Sc 'destination'
    if ([string]::IsNullOrWhiteSpace("$d")) { 'develop' } else { [string]$d }
}

# D52: il nome dei rami della funzionalita, in un posto solo: feature/f<id Feature>-<slug>, o bugfix/f<id>-<slug> per una correzione.
# Chi crea il nome (Worktree), chi lo cerca su origin per id (Ado, Worktree) e chi lo riconosce parte da qui.
function Get-FeatureGroupBranchPrefixes { @('feature', 'bugfix') }
function Get-FeatureGroupBranchPrefix([switch]$Correction) { if ($Correction) { 'bugfix' } else { 'feature' } }
function Get-FeatureGroupAbbreviation([int]$IdFeature) { "f$IdFeature" }
# La regex del nome completo di un ramo della Feature (con o senza slug). -Radice: un testo prima del nome (es. 'origin/').
function Get-FeatureGroupBranchRegex([int]$IdFeature, [string]$Root = '') {
    "^$([regex]::Escape($Root))($((Get-FeatureGroupBranchPrefixes) -join '|'))/$(Get-FeatureGroupAbbreviation $IdFeature)(-.*)?$"
}

# D52: com'e fatta una funzionalita, dalle figlie della Feature (id, stato, tag). La card di chiusura e la figlia con il tag
# tagChiusura (la prima per id, se ce ne fosse piu d'una) fra quelle non Removed; le sorelle sono le altre figlie non Removed.
# Null senza card di chiusura: la Feature non e una funzionalita D52 (e una Feature della spec, sezione 18). E il solo posto
# dove si decide cos'e la chiusura: lo usano chi legge la funzionalita di una card e chi crea le card della funzionalita.
function Get-FeatureGroupComposition($States, $Children) {
    $lives = @(@($Children) | Where-Object { $null -ne $_ -and $_.State -ine $States.removed })
    $closing = $lives | Where-Object { @($_.Tag) -contains [string]$States.tagClosing } | Sort-Object Id | Select-Object -First 1
    if ($null -eq $closing) { return $null }
    # le sorelle sono card: una figlia di un altro tipo (un Task, un Issue) non va in nessuno stato che la card di chiusura aspetta
    @{ Closing = $closing; Siblings = @($lives | Where-Object { $_.Id -ne $closing.Id -and $_.Type -in 'User Story', 'Bug' }) }
}

# L'operazione pianificata che lancia lo smistatore: un solo posto per il suo nome, per chi la registra, la toglie e ne legge
# il prossimo giro.
function Get-ScheduledTaskLocation {
    @{ Path = '\DevOps.Agents\'; Name = 'Smistatore' }
}

# I nomi delle attivita pianificate nello stesso percorso: lo smistatore, la vista e il supervisore (D51). Chi le registra, le
# toglie o le controlla li prende da qui.
function Get-ScheduledTaskNames {
    @{ Dispatcher = 'Smistatore'; Dashboard = 'Vista'; Supervisor = 'Supervisore' }
}

# ---- le righe di log che il supervisore riconosce ------------------------------------------------------------------
# Chi le scrive (lo smistatore) e chi le legge (il supervisore, D51) usano gli stessi modelli: {0}, {1}... sono i valori. Il
# lettore ne ricava l'espressione regolare dal modello stesso, cosi un testo cambiato da una parte cambia anche dall'altra
# (tests/Supervisione.Tests.ps1 lega i due).
$script:LogLinesModels = [ordered]@{
    OnHold             = 'card {0}: on-hold: {1} (per {2})'
    OnHoldFallito      = "card {0}: nemmeno l'on-hold e riuscito: {1}"
    LetturaNonRiuscita = 'card {0}: lettura non riuscita, la salto in questo giro: {1}'
    AzioneFallita      = "card {0}: l'azione {1} e fallita: {2}"
    GiroInterrotto     = 'giro interrotto: {0}'
    GiroFermato        = 'giro fermato: {0}'
    PatInScadenza      = 'il PAT scade il {0}: rilancia setup/Install-Attrezzi.ps1 -Pat'
}
# Il messaggio di un 401 (lo scrive Invoke-Ado) e come lo si riconosce nel log (anche nel testo originale di .NET).
$script:ExpiredPatText = 'PAT scaduto o revocato: rilancia setup/Install-Attrezzi.ps1 -Pat'
$script:RejectedRegexPat = 'PAT scaduto o revocato|401 \(Unauthorized\)'

function Get-ExpiredPatText { $script:ExpiredPatText }
function Get-RejectedPatRegex { $script:RejectedRegexPat }

# Il testo di una riga di log (senza data e livello) dal suo modello.
function Format-LogLine([Parameter(Mandatory)][string]$Model, [object[]]$Values = @()) {
    if (-not $script:LogLinesModels.Contains($Model)) { throw "Modello di riga di log sconosciuto: '$Model'" }
    $script:LogLinesModels[$Model] -f @($Values | ForEach-Object { [string]$_ })
}

# L'espressione regolare che riconosce quel modello (con un gruppo per ogni valore), ancorata all'inizio del testo.
function Get-LogLineRegex([Parameter(Mandatory)][string]$Model) {
    if (-not $script:LogLinesModels.Contains($Model)) { throw "Modello di riga di log sconosciuto: '$Model'" }
    $m = $script:LogLinesModels[$Model]
    $pieces = [regex]::Split($m, '(\{\d+\})')
    $re = ($pieces | ForEach-Object { if ($_ -match '^\{\d+\}$') { '(.*?)' } else { [regex]::Escape($_) } }) -join ''
    "^$re$"
}

function Get-LogLineModelNames { @($script:LogLinesModels.Keys) }

# Il file di un PAT: cifrato con DPAPI (ConvertFrom-SecureString senza chiave, legato all'utente Windows) oppure in chiaro.
# Prova a decifrarlo; se non e cifrato usa il contenuto com'e, cosi il pat.txt in chiaro di prima continua a funzionare.
# Restituisce il valore, o una stringa vuota se il file non c'e. Il valore non si stampa mai: chi chiama lo tiene in memoria.
function Read-FilePat([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $text = (Get-Content -LiteralPath $Path -Raw)
    if ($null -eq $text) { return '' }
    $text = $text.Trim()
    if ($text -eq '') { return '' }
    try {
        $safe = ConvertTo-SecureString -String $text -ErrorAction Stop
        return (New-Object System.Net.NetworkCredential('', $safe)).Password
    }
    catch {
        # l'intestazione DPAPI: un file cifrato che non si decifra (altro utente Windows, altro PC) non e un PAT in chiaro
        if ($text -match '^01000000d08c9ddf') {
            throw 'file PAT cifrato ma non decifrabile da questo utente Windows: rilancia setup/Install-Attrezzi.ps1 -Pat'
        }
        return $text
    }
}

# I registri jsonl (registro-sessioni.jsonl, registro-apprendimento.jsonl): una riga JSON per evento, solo aggiunta, perche li
# scrivono processi diversi (smistatore, card.ps1, mentore) e due processi che riscrivono lo stesso file si cancellano le
# scritture. Chi scrive passa la riga gia in JSON; la cartella si crea se manca.
function Add-LogLine([string]$Path, [string]$Json) {
    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
    [IO.File]::AppendAllText($Path, $Json + "`n", [Text.UTF8Encoding]::new($false))
}

# Le righe di un file letto mentre il processo che lo scrive lo tiene ancora aperto (l'uscita di una sessione, un registro).
function Read-SharedLines([string]$Path) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        $sr = [IO.StreamReader]::new($fs, [Text.Encoding]::UTF8)
        $sr.ReadToEnd() -split "`r?`n"
    }
    finally { $fs.Dispose() }
}

# I file dei PAT: -Pat scrive pat-smistatore.txt e pat-smistatore-lettura.txt e non tocca mai pat.txt (dell'utente, anche in
# chiaro, per i suoi az interattivi) ne pat-read-only.txt. Chi legge prende il nome nuovo se c'e, altrimenti quello di prima,
# cosi le installazioni di oggi continuano a funzionare. E la sola scelta: tipo 'smistatore' o 'lettura'.
function Get-FilePatNames([ValidateSet('smistatore', 'lettura')][string]$Type) {
    if ($Type -eq 'smistatore') { [pscustomobject]@{ Fresh = 'pat-smistatore.txt'; Vecchio = 'pat.txt' } }
    else { [pscustomobject]@{ Fresh = 'pat-smistatore-lettura.txt'; Vecchio = 'pat-read-only.txt' } }
}
function Get-FilePatPath([ValidateSet('smistatore', 'lettura')][string]$Type, [string]$ClaudeDir = (Join-Path $HOME '.claude')) {
    $n = Get-FilePatNames $Type
    $new = Join-Path $ClaudeDir $n.Fresh
    if (Test-Path -LiteralPath $new) { return $new }
    Join-Path $ClaudeDir $n.Vecchio
}

# Scrive un PAT cifrato con DPAPI: solo l'utente Windows che lo scrive lo puo rileggere, su questo PC.
function Write-FilePat([string]$Path, [string]$Value) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $encrypted = ConvertTo-SecureString -String $Value -AsPlainText -Force | ConvertFrom-SecureString
    [IO.File]::WriteAllText($Path, $encrypted, [Text.UTF8Encoding]::new($false))
}

# Il file di log dello smistatore per un giorno: uno per giorno, nella cartella log dei dati. Lo scrive lo smistatore, lo legge la vista.
function Get-FileLog([string]$DataFolder, [datetime]$Day) {
    Join-Path (Join-Path $DataFolder 'log') ('smistatore-{0}.log' -f $Day.ToString('yyyy-MM-dd'))
}

# ---- il deploy in Test scelto dal responsabile (D43) -------------------------------------------------------------
# Il responsabile sceglie i parametri del deploy in Test con card.ps1 deploy, che scrive un commento sulla card; lo smistatore
# lo rilegge per accodare la run. Il commento e il solo posto in cui la scelta vive: si vede sulla card e vale da ogni PC.
# Il formato sta qui, una volta sola: la prima riga dopo il prefisso [responsabile] e la marca seguita dai nomi, poi il perche.
$script:DeployMark = 'Parametri del deploy in Test:'

# Il testo del commento, senza prefisso e firma (li mette Add-CardCommento).
function ConvertTo-DeployCommentText([string[]]$Parameters, [string]$Why) {
    "$script:DeployMark $(@($Parameters) -join ', ')`n`nPerche: $($Why.Trim())"
}

# D59: gli URL dell'ambiente di collaudo di una card, "nome: url" uno per riga (da una tabella nome -> url, o dal suo salvataggio nello stato). Una
# riga sola per tutti i punti che li mostrano: il commento sulla card e l'allegato del collaudatore.
function ConvertTo-AcceptanceUrlList($Url) {
    if ($null -eq $Url) { return '' }
    $keys = if ($Url -is [System.Collections.IDictionary]) { @($Url.Keys) } else { @($Url.PSObject.Properties.Name) }
    (@($keys | ForEach-Object { "- ${_}: $(Get-Field $Url $_)" })) -join "`n"
}

# D59: la voce della mappa ha l'ambiente di collaudo: il Test non e un deploy ma un ambiente Docker per card. Una definizione sola, per
# le decisioni (Decisioni.psm1) e per card.ps1 (che non chiede una scelta di deploy a un componente cosi).
function Test-AcceptanceEnvironment($AreaEntry) { $null -ne (Get-Field $AreaEntry 'acceptance') }

# D59: il processo e quello che abbiamo lanciato noi: stesso PID e stesso orario di avvio (margine di due secondi per gli arrotondamenti).
# Un PID da solo non basta: dopo un riavvio del PC puo essere di un altro programma. Chi vuole anche l'eseguibile lo controlla dopo.
function Test-StartedProcess([int]$ProcessId, $Startup) {
    if ($ProcessId -le 0 -or "$Startup" -eq '') { return $false }
    $expected = ConvertTo-DataUtc $Startup
    if ($null -eq $expected) { return $false }
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try {
        if ($p.HasExited) { return $false }
        [math]::Abs(($p.StartTime.ToUniversalTime() - $expected).TotalSeconds) -le 2
    }
    catch { $false }   # processo scomparso nel frattempo, o non leggibile: non e il nostro
}

# I parametri dell'ultimo commento di deploy del responsabile (nell'ordine degli id), niente se non ce n'e o se non ha nomi:
# chi lo legge lo racchiude in @(). Il testo puo arrivare in html: si toglie, come in Get-UltimoCommentoDiRuolo.
# Valgono solo i commenti [responsabile] che si aprono con la marca: la scelta e sua, non dello smistatore ne di una persona.
function Get-DeployChoice($Comments) {
    $mark = [regex]::Escape($script:DeployMark)
    $choice = $null
    foreach ($c in @(@($Comments) | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Id') })) {
        $t = ConvertTo-SimpleCommentText (Get-Field $c 'Text')
        $prima = ($t -split '\r?\n', 2)[0]
        if ($prima -notmatch "^\[responsabile\]\s*$mark(.*)$") { continue }
        $choice = @(($Matches[1] -replace '[`*]', '') -split '[,\s]+' | Where-Object { $_ })
    }
    if ($null -ne $choice) { $choice }   # niente, e non un $null: @() di un $null avrebbe un elemento
}

# Il testo di un commento come semplice testo: Azure DevOps puo restituirlo in html (a capo e blocchi diventano righe, i tag spariscono).
function ConvertTo-SimpleCommentText($Text) {
    $h = "$Text" -replace '(?i)<br\s*/?>', "`n" -replace '(?i)</(?:div|p|li|ul|ol|h[1-6]|tr|table|blockquote|pre)\s*>', "`n"
    [System.Net.WebUtility]::HtmlDecode(($h -replace '<[^>]*>', '')).TrimStart()
}

# ---- la descrizione della PR scritta prima che la PR esista ---------------------------------------------------------
# card.ps1 descrizione-pr senza una PR attiva salva il testo in un commento sulla card, con la marca; lo smistatore, aprendo
# la PR, lo mette sotto il link alla card. Il commento e il solo posto in cui il testo vive (come per il deploy).
$script:PrDescriptionMark = 'Descrizione della PR:'

# Il testo del commento, senza prefisso e firma (li mette Add-CardCommento).
function ConvertTo-PrDescriptionCommentText([string]$Text) {
    "$script:PrDescriptionMark`n`n$($Text.Trim())"
}

# L'ultimo testo salvato (nell'ordine degli id) da dev o responsabile, senza marca ne firma; niente se non ce n'e.
function Get-SavedPrDescription($Comments) {
    $mark = [regex]::Escape($script:PrDescriptionMark)
    $text = $null
    foreach ($c in @(@($Comments) | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Id') })) {
        $t = ConvertTo-SimpleCommentText (Get-Field $c 'Text')
        foreach ($role in 'dev', 'responsabile') {
            if ($t -notmatch "^\[$role\]\s*$mark\s*\r?\n+") { continue }
            $body = $t.Substring($Matches[0].Length).TrimEnd()
            $signature = Get-CommentSignature $role
            if ($body.EndsWith($signature)) { $body = $body.Substring(0, $body.Length - $signature.Length).TrimEnd() }
            if ($body) { $text = $body }
        }
    }
    if ($null -ne $text) { $text }
}

# ---- la correzione scritta dal responsabile della card di chiusura (D52, gruppo 5) -------------------------------------
# Il responsabile scrive la correzione con card.ps1 correzione, che lascia un commento sulla card di chiusura; lo smistatore lo
# rilegge e ne fa una Bug figlia della Feature. Come per il deploy il formato sta qui, una volta sola: la prima riga dopo il
# prefisso [responsabile] e la marca seguita dalla natura (tecnico o prodotto), la seconda il titolo, poi la descrizione.
$script:CorrectionMark = 'Correzione:'
$script:CorrectionTitleMark = 'Titolo:'
$script:CorrectionNature = @('tecnico', 'prodotto')

function Get-CorrectionNature { $script:CorrectionNature }

# Il testo del commento, senza prefisso e firma (li mette Add-CardCommento).
function ConvertTo-CorrectionCommentText([string]$Type, [string]$Title, [string]$Description) {
    "$script:CorrectionMark $Type`n$script:CorrectionTitleMark $($Title.Trim())`n`n$($Description.Trim())"
}

# Le correzioni scritte nei commenti, nell'ordine degli id: Id del commento (la chiave con cui si ricorda che la Bug c'e), Tipo,
# Titolo e Descrizione. Niente se non ce n'e: chi le legge le racchiude in @(). Valgono solo i commenti [responsabile] che si aprono
# con la marca e hanno una natura valida e un titolo: la correzione e sua, non dello smistatore ne di una persona.
function Get-WrittenCorrections($Comments) {
    $mark = [regex]::Escape($script:CorrectionMark)
    $titleMark = [regex]::Escape($script:CorrectionTitleMark)
    $nature = $script:CorrectionNature -join '|'
    $signature = '^\s*' + [regex]::Escape((Get-CommentSignature 'responsabile')) + '\s*$'
    foreach ($c in @(@($Comments) | Where-Object { $null -ne $_ } | Sort-Object { [int](Get-Field $_ 'Id') })) {
        $lines = @((ConvertTo-SimpleCommentText (Get-Field $c 'Text')) -split '\r?\n')
        if ($lines[0] -notmatch "^\[responsabile\]\s*$mark\s*($nature)\s*$") { continue }
        $type = $Matches[1]
        $rest = @($lines | Select-Object -Skip 1)
        # le righe vuote prima del titolo non contano (l'html puo portarne)
        $titleIndex = 0
        while ($titleIndex -lt $rest.Count -and [string]::IsNullOrWhiteSpace($rest[$titleIndex])) { $titleIndex++ }
        if ($titleIndex -ge $rest.Count -or $rest[$titleIndex] -notmatch "^$titleMark\s*(\S.*?)\s*$") { continue }
        $title = $Matches[1]
        # la firma che Add-CardCommento mette in fondo non e parte della descrizione
        $body = @($rest | Select-Object -Skip ($titleIndex + 1) | Where-Object { $_ -notmatch $signature })
        [pscustomobject]@{ Id = [int](Get-Field $c 'Id'); Type = $type; Title = $title; Description = (($body -join "`n").Trim()) }
    }
}

# La firma che Add-CardCommento mette in fondo a ogni commento di un ruolo: un posto solo, per chi la scrive e per chi la toglie leggendo.
function Get-CommentSignature([string]$Role) { "$([char]0x2014) scritto da Claude ($Role)" }

# ---- la Bug creata dallo smistatore, segnata sulla card di chiusura (D52, gruppo 5) ------------------------------------
# Lo stato locale dello smistatore e di un PC solo: l'idempotenza di una Bug non puo stare li. Appena la Bug esiste, lo smistatore
# scrive sulla card di chiusura un commento [smistatore] con la marca: la chiave (l'id del commento della correzione, o il commit di
# testa della PR per allinea-develop) e l'id della Bug. Chi decide se farla rilegge i commenti: vale da ogni PC e dopo uno stato perso.
$script:CreatedBugMarks = @{ correzione = 'Correzione #'; allinea = 'Allinea-develop @' }

# Il testo, senza il prefisso [smistatore] (lo mette chi lo scrive).
function ConvertTo-CreatedBugCommentText([ValidateSet('correzione', 'allinea')][string]$Type, [string]$Key, [int]$Bug) {
    "$($script:CreatedBugMarks[$Type])$Key -> Bug $Bug"
}

# Le chiavi delle Bug gia create di un tipo, dai commenti [smistatore] che si aprono con la marca. Chi le legge le racchiude in @().
function Get-BugCreate($Comments, [ValidateSet('correzione', 'allinea')][string]$Type) {
    $mark = [regex]::Escape($script:CreatedBugMarks[$Type])
    foreach ($c in @(@($Comments) | Where-Object { $null -ne $_ })) {
        $prima = ((ConvertTo-SimpleCommentText (Get-Field $c 'Text')) -split '\r?\n', 2)[0]
        if ($prima -match "^\[smistatore\]\s*$mark(\S+)\s+->\s+Bug\s+\d+\s*$") { $Matches[1] }
    }
}

# ---- i processi della vista ---------------------------------------------------------------------------------------

# I processi pwsh in esecuzione con la riga di comando (l'unico punto che parla con Win32_Process: i test lo sostituiscono).
function Get-PwshProcesses {
    @(Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe'" -ErrorAction Stop | ForEach-Object {
        [pscustomobject]@{ ProcessId = [int]$_.ProcessId; ParentProcessId = [int]$_.ParentProcessId; CommandLine = [string]$_.CommandLine } })
}

# I processi pwsh che fanno girare uno script di QUESTA radice (percorso relativo, es. src/Vista.ps1): la riga di comando puo avere / o \ e
# maiuscole diverse, e il percorso deve cominciare dopo uno spazio o un apice (un'altra radice che finisce allo stesso modo non conta).
# Con -DiversiDa esclude quel processo e i suoi figli diretti (la vista che si guarda intorno non conta se stessa).
function Get-RootScriptProcesses([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Script, [int]$DifferentFrom = 0) {
    $path = ($Root.TrimEnd([char]92, '/') -replace [regex]::Escape([string][char]92), '/') + '/' + $Script
    $re = '(?i)(?<=^|[\s"''])' + [regex]::Escape($path) + '(?=$|[\s"''])'
    @(Get-PwshProcesses | Where-Object {
        $line = $_.CommandLine -replace [regex]::Escape([string][char]92), '/'
        $line -match $re -and
        -not ($DifferentFrom -and ($_.ProcessId -eq $DifferentFrom -or $_.ParentProcessId -eq $DifferentFrom))
    })
}

# I processi pwsh che fanno girare src/Vista.ps1 -Segui di QUESTA radice.
function Get-RootDashboardProcesses([Parameter(Mandatory)][string]$Root, [int]$DifferentFrom = 0) {
    @(Get-RootScriptProcesses -Root $Root -Script 'src/Vista.ps1' -DifferentFrom $DifferentFrom |
        Where-Object { ($_.CommandLine -replace [regex]::Escape([string][char]92), '/') -match '(?i)\s-(Follow|Segui)(\s|$)' })
}

# I processi pwsh che fanno girare src/Smistatore.ps1 di QUESTA radice: un giro dello smistatore in corso.
function Get-RootDispatcherProcesses([Parameter(Mandatory)][string]$Root) {
    @(Get-RootScriptProcesses -Root $Root -Script 'src/Smistatore.ps1')
}

Export-ModuleMember -Function Test-AcceptanceEnvironment, ConvertTo-AcceptanceUrlList, Test-StartedProcess, Add-LogLine, Read-SharedLines, ConvertTo-DeployCommentText, Get-DeployChoice, ConvertTo-PrDescriptionCommentText, Get-SavedPrDescription, ConvertTo-CorrectionCommentText, Get-WrittenCorrections, Get-CommentSignature, ConvertTo-CreatedBugCommentText, Get-BugCreate, Get-CorrectionNature, Get-StatesInTest, Get-StatesWithBranch, Get-DevelopmentSlotKey, Get-CardDestination, Get-FeatureGroupBranchPrefixes, Get-FeatureGroupBranchPrefix, Get-FeatureGroupAbbreviation, Get-FeatureGroupBranchRegex, Get-FeatureGroupComposition, Get-FileLog, Get-ScheduledTaskLocation, Get-ScheduledTaskNames, Get-ExpiredPatText, Get-RejectedPatRegex, Format-LogLine, Get-LogLineRegex, Get-LogLineModelNames, Get-DataFolder, Get-Field, ConvertTo-DataUtc, Get-StateKey, Get-FlowRoles, Read-FilePat, Write-FilePat, Get-FilePatNames, Get-FilePatPath, Get-PwshProcesses, Get-RootScriptProcesses, Get-RootDashboardProcesses, Get-RootDispatcherProcesses
