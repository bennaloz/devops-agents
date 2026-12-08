<#
.SYNOPSIS
    Estrae gli identificatori del repo (funzioni, parametri, variabili, chiavi, JavaScript, chiavi dei JSON) e li scrive nel dizionario.
.DESCRIPTION
    Legge ogni file con il parser di PowerShell (e un tokenizer per il JavaScript), conta gli usi di ogni nome e unisce il risultato al
    dizionario esistente: le righe gia' tradotte restano come sono, quelle nuove ricevono una proposta dal lessico (parola per parola)
    oppure restano vuote con la lista delle parole che il lessico non conosce. Non modifica nessun file di codice.
    Colonne del dizionario: Kind, Name, English, File, Count, Files, Flags. English '=' vuol dire "resta com'e'".
    Con -Check non scrive niente: elenca i nomi che contengono ancora parole italiane del lessico (serve dopo la rinomina).
.PARAMETER Root
    Radice del repo (default: la cartella sopra tools/rename).
.PARAMETER DictionaryPath
    Il dizionario (CSV). Default: tools/rename/dictionary.csv.
.PARAMETER LexiconPath
    Il lessico parola -> inglese (CSV Word,English). Default: tools/rename/lexicon.csv.
.PARAMETER EnglishWordsPath
    Le parole che sono gia' inglesi (o neutre), una per riga. Una parola che non sta ne' nel lessico ne' qui e' "sconosciuta".
.PARAMETER OverridesPath
    Le scelte fatte a mano (Name,English,Kinds,Reason): valgono al posto della proposta del lessico, e restano quando il dizionario si rigenera.
    Kinds e' l'elenco dei tipi di riga a cui si applica ('*' = tutti quelli di nome uguale).
.PARAMETER Regenerate
    Ignora le traduzioni gia' nel dizionario (tranne quelle segnate `manual` nei Flags) e le ricalcola dal lessico e da overrides.csv.
.PARAMETER Check
    Solo controllo: nessuna scrittura, codice di uscita 1 se restano nomi con parole italiane.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent),
    [string]$DictionaryPath = (Join-Path $PSScriptRoot 'dictionary.csv'),
    [string]$LexiconPath = (Join-Path $PSScriptRoot 'lexicon.csv'),
    [string]$EnglishWordsPath = (Join-Path $PSScriptRoot 'english-words.txt'),
    [string]$OverridesPath = (Join-Path $PSScriptRoot 'overrides.csv'),
    [string]$StateIdsPath = (Join-Path $PSScriptRoot 'state-ids.csv'),
    [switch]$Check,
    [switch]$Regenerate
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'IdentifierScan.psm1') -Force

function Split-NameWords([string]$Name) {
    # 'rosseDiFila' -> rosse, Di, Fila; 'Get-StatoCard' -> Get, Stato, Card; 'ERRORE' -> ERRORE
    [regex]::Matches($Name, '[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+') | ForEach-Object { $_.Value }
}

# Il lessico: Word,English,Scope (Scope vuoto = per ogni tipo di nome; 'js' = solo per gli identificatori JavaScript).
# Le parole gia' inglesi stanno a parte, in english-words.txt, una per riga: valgono '='.
function Read-Lexicon([string]$Path, [string]$EnglishWordsPath, [string]$Scope) {
    $table = @{}
    if (Test-Path -LiteralPath $EnglishWordsPath) { foreach ($w in [IO.File]::ReadAllLines($EnglishWordsPath)) { if ($w.Trim()) { $table[$w.Trim().ToLowerInvariant()] = '=' } } }
    if (Test-Path -LiteralPath $Path) {
        $rows = @(Import-Csv -LiteralPath $Path -Encoding utf8)
        foreach ($row in $rows | Where-Object { -not $_.Scope }) { $table[$row.Word.ToLowerInvariant()] = $row.English }
        foreach ($row in $rows | Where-Object { $_.Scope -and $_.Scope -eq $Scope }) { $table[$row.Word.ToLowerInvariant()] = $row.English }
    }
    $table
}

# Preposizioni e articoli: si traducono sempre uguali e non entrano nell'inversione dell'ordine.
# 'di' e simili sono il genitivo (StatoDiCard = CardState): i due lati si scambiano. Le altre restano dove sono (SuDevelop = OnDevelop).
$script:GenitiveWords = @('di', 'del', 'dello', 'della', 'dei', 'delle', 'dell')
$script:ConnectorWords = @{ per = 'For'; con = 'With'; su = 'On'; sul = 'On'; sulla = 'On'; in = 'In'; al = 'To'; alla = 'To'; allo = 'To'; ai = 'To'; da = 'From'; dal = 'From'; dalla = 'From'; nel = 'In'; nella = 'In'; fra = 'Between'; senza = 'Without'; oltre = 'Beyond'; fino = 'Until'; dopo = 'After'; a = 'To'; prima = 'Before'; non = 'Not' }
# Parole che in italiano stanno prima di cio' che specificano e restano al loro posto: gli aggettivi prima del nome (ultimaSessione = lastSession)
# e i verbi all'imperativo o all'infinito (togliAttesa = removeHold).
# Sigle e unita' tecniche che stanno in fondo al nome anche quando il resto si legge al contrario (padreId = parentId).
# Parole inglesi che in un nome qualificano (AdoCommenti = AdoComments, CardCommento = CardComment) e restano davanti; le altre (File, Config, Server, Run, Feature...)
# sono la testa del nome, e una parola italiana che le segue passa davanti (FileUscita = OutputFile, ServerVista = DashboardServer).
$script:QualifierWords = @('ado', 'feature', 'card', 'pr', 'telegram', 'pat', 'git', 'worktree', 'docker', 'claude', 'yaml', 'html', 'json', 'url', 'ci', 'az', 'azure', 'mock', 'pipeline', 'build', 'branch', 'develop', 'main', 'origin', 'task')
# Aggettivi italiani: passano sempre davanti a tutto il sintagma inglese (AdoCardAttive = ActiveAdoCards). Participi e forme in -bile/-ivo, meno i nomi che finiscono uguale.
$script:AdjectiveNotNouns = @('stato', 'stati', 'dato', 'dati', 'data', 'date', 'risultato', 'risultati', 'esito', 'esiti', 'attivita', 'ambiente', 'ambienti', 'formato', 'passata', 'passate', 'entrata', 'entrate', 'uscita', 'uscite', 'partenza', 'lista', 'liste', 'fase', 'fasi', 'ripresa', 'riprese', 'durata', 'chiusura', 'chiusure', 'creata', 'prova', 'prove', 'nota', 'note', 'storia', 'storie', 'sessione', 'sessioni', 'stile', 'ritardo', 'bonifica', 'unita', 'motivo', 'invito', 'versione', 'sorelle', 'sorella', 'rosse', 'rossa', 'risposta', 'proposta', 'ricerca', 'scelta', 'scelte', 'mappa', 'mappe', 'riga', 'righe', 'ricevuti', 'finita', 'finite', 'finito', 'finiti')
$script:AdjectivePattern = '(ato|ata|ati|ate|uto|uta|uti|ute|abile|abili|ibile|ibili|iva|ivo|ive|ivi|erta|erto|erte|erti|ita|ito|iti|ite|ale|ali)$'
function Test-ItalianAdjective($Token) { $Token.Italian -and $Token.Key -notin $script:AdjectiveNotNouns -and $Token.Key -match $script:AdjectivePattern }
$script:GroupingWords = @('ruolo', 'repo', 'componente', 'card', 'area', 'stato', 'fase', 'chiave', 'responsabile', 'utente', 'sessione', 'pipeline', 'progetto')
$script:UnitWords = @('secondi', 'minuti', 'giorni', 'ore', 'millisecondi', 'settimane', 'mesi', 'ms')
$script:SuffixWords = @('id', 'ids', 'ms', 'pid', 'url', 'fa') + $script:UnitWords
$script:PrefixWords = @(
    'consecutive', 'max', 'min', 'fx', 'api', 'tg',
    'ultimo', 'ultima', 'ultimi', 'ultime', 'primo', 'prossimo', 'prossima', 'nuovo', 'nuova', 'nuovi', 'nuove', 'vecchio', 'vecchia', 'vecchi', 'vecchie',
    'altro', 'altra', 'altre', 'ogni', 'massimo', 'massima', 'minimo', 'minima', 'sola', 'solo', 'tutti', 'tutte', 'stesso', 'stessa', 'medio', 'medi', 'media',
    'pochi', 'tante', 'quale', 'numero', 'finta', 'finto', 'finte', 'ha', 'non', 'anche', 'consenti', 'aggiungi', 'puo', 'completa',
    'togli', 'imposta', 'apri', 'crea', 'chiudi', 'avvia', 'salta', 'ricorda', 'metti', 'leggi', 'scrivi', 'aspetta', 'riempi', 'allinea', 'sblocca',
    'ripristina', 'rimuovi', 'segui', 'disegna', 'scegli', 'costruisci', 'manda', 'invia', 'prendi', 'ignora', 'forza', 'azzera', 'aggiorna', 'applica',
    'calcola', 'controlla', 'gestisci', 'butta', 'trascina', 'carica', 'lancia', 'riprova', 'riprendi', 'rilascia', 'rompi', 'muovi', 'mostra', 'cancella',
    'blocca', 'abilita', 'disabilita', 'installa', 'normalizza', 'prepara', 'accetta', 'sciogli', 'rivedi', 'rivaluta', 'esegui', 'vai', 'fai', 'vedi',
    'migra', 'nomina', 'avanza', 'chiama', 'segna', 'dimentica', 'menziona', 'collega', 'prenota', 'scosta', 'cammina', 'ordina', 'rispondi', 'unire', 'chiarire', 'rilasciare', 'fare', 'prendere', 'leggere', 'lanciare', 'esaminare', 'rilanciare', 'approvare', 'chiudere'
)
function Convert-NameWithLexicon([string]$Name, [hashtable]$Lexicon) {
    $unknown = [Collections.Generic.List[string]]::new()
    $translated = [Collections.Generic.List[string]]::new()
    $changed = $false
    # un nome che non ha nessuna parola italiana (solo preposizioni, sigle, parole inglesi) non si tocca: 'notASecret' resta com'e'
    $hasItalian = $false
    foreach ($candidate in @(Split-NameWords $Name)) {
        $ck = $candidate.ToLowerInvariant()
        if (-not $script:GenitiveWords.Contains($ck) -and -not $script:ConnectorWords.ContainsKey($ck) -and $Lexicon.ContainsKey($ck) -and $Lexicon[$ck] -ne '=') { $hasItalian = $true; break }
    }
    foreach ($segment in $Name.Split('-')) {
        $words = @(Split-NameWords $segment)
        $segmentFirstWord = if ($words.Count) { $words[0] } else { '' }
        # un'espressione sola ha una sola traduzione: cosa fare = whatToDo
        for ($w = 0; $w -lt $words.Count - 1; $w++) {
            if ($words[$w].ToLowerInvariant() -eq 'cosa' -and $words[$w + 1].ToLowerInvariant() -eq 'fare') {
                $words = @(@(if ($w -gt 0) { $words[0..($w - 1)] }) + @('CosaFare') + @(if ($w + 2 -lt $words.Count) { $words[($w + 2)..($words.Count - 1)] }))
                break
            }
        }
        # "di fila" = consecutivi: l'aggettivo passa davanti (rosseDiFila = consecutiveFailures)
        $lowerWords = @($words | ForEach-Object { $_.ToLowerInvariant() })
        for ($w = 0; $w -lt $lowerWords.Count - 1; $w++) {
            if ($lowerWords[$w] -eq 'di' -and $lowerWords[$w + 1] -eq 'fila') {
                $words = @('consecutive') + @($words[0..($w - 1)]) + @($(if ($w + 2 -lt $words.Count) { $words[($w + 2)..($words.Count - 1)] }))
                $words = @($words | Where-Object { $_ })
                break
            }
        }
        $tokens = [Collections.Generic.List[object]]::new()
        for ($w = 0; $w -lt $words.Count; $w++) {
            $word = $words[$w]
            $key = $word.ToLowerInvariant()
            $token = [pscustomobject]@{ Text = $word; Italian = $false; Kind = 'word'; Key = $key }
            if ($words.Count -gt 1 -and $script:GenitiveWords -contains $key) { $token.Kind = 'genitive'; $changed = $true }
            elseif ($words.Count -gt 1 -and $key -eq 'da' -and $w + 1 -lt $words.Count -and $words[$w + 1] -match '(?i)(are|ere|ire)$') { $token.Kind = 'connector'; $token.Text = 'To'; $changed = $true }
            elseif ($key -eq 'a' -and -not ($tokens.Count -gt 0 -and $tokens[$tokens.Count - 1].Italian -and ($w -lt $words.Count - 1 -or $words[$w - 1] -match '(?i)(ata|ato|ate|ati|uta|uto|ita|ito)$'))) { }   # in coda, o dopo una parola non italiana, e' un'etichetta   # una A che non segue una parola italiana e' un'etichetta (AreaA), non la preposizione
            elseif ($words.Count -gt 1 -and $script:ConnectorWords.ContainsKey($key)) {
                $token.Kind = 'connector'; $token.Text = $script:ConnectorWords[$key]; $changed = $true
                if ($key -eq 'in' -and $w + 1 -lt $words.Count -and $words[$w + 1].ToLowerInvariant() -eq 'attesa') { $token.Text = 'On' }   # inAttesa = onHold
                if ($key -eq 'senza' -and $w + 1 -lt $words.Count -and $words[$w + 1].ToLowerInvariant() -eq 'test') { $token.Text = 'No' }   # SenzaTest = NoTest (tabella dei comandi)
                $nextKey = if ($w + 1 -lt $words.Count) { $words[$w + 1].ToLowerInvariant() } else { '' }
                $prevWord = if ($w -gt 0) { $words[$w - 1] } else { '' }
                # per: distributivo (By) davanti a cio' per cui si raggruppa, a tempo (Per) davanti a un periodo; altrimenti For (il destinatario)
                if ($key -eq 'per' -and $nextKey -in $script:GroupingWords) { $token.Text = 'By' }
                elseif ($key -eq 'per' -and $nextKey -in @('giorno', 'settimana', 'ora', 'minuto', 'mese', 'anno')) { $token.Text = 'Per' }
                # al/alla: davanti a un momento o a un limite e' At; davanti a un periodo e' Per (diagnosiAlGiorno = diagnosesPerDay)
                if ($key -in @('al', 'alla', 'allo') -and $nextKey -in @('limite', 'lancio', 'partenza', 'revoca', 'avvio', 'riavvio')) { $token.Text = 'At' }
                elseif ($key -in @('al', 'alla', 'allo') -and $nextKey -in @('giorno', 'minuto', 'mese', 'anno')) { $token.Text = 'Per' }
                elseif ($key -eq 'al' -and $w -eq $words.Count - 1) { $token.Text = 'At' }
                # da: dopo un participio e' By (creataDa, toltaDa), davanti a una durata e' For (fermoDaMinuti)
                if ($key -eq 'da' -and $prevWord -ne 'Stato' -and $prevWord -ne 'stato' -and $prevWord -match '(?i)(ata|ato|ate|ati|uta|uto|ita|ito|olta|olto)$') { $token.Text = 'By' }
                elseif ($key -eq 'da' -and $nextKey -in $script:UnitWords) { $token.Text = 'For' }
            }
            elseif ($Lexicon.ContainsKey($key)) {
                $english = $Lexicon[$key]
                if ($english -ne '=') { $token.Text = $english; $token.Italian = $true; $changed = $true }
            }
            else { $unknown.Add($key) }
            $tokens.Add($token)
        }
        # le unita' di misura stanno in fondo (intervalloMinuti = intervalMinutes); se la parola in testa e' l'unita' di una locuzione (minutiSenzaGiro) restano dove sono
        if (-not ($tokens | Where-Object { $_.Kind -ne 'word' }) -and $tokens.Count -gt 1) {
            $units = @($tokens | Where-Object { $_.Key -in $script:UnitWords })
            if ($units.Count -eq 1 -and $tokens[$tokens.Count - 1] -ne $units[0] -and $tokens[$tokens.Count - 1].Key -ne 'fa') {
                $rest = @($tokens | Where-Object { $_ -ne $units[0] }); $tokens.Clear(); foreach ($t in $rest) { $tokens.Add($t) }; $tokens.Add($units[0])
            }
        }
        # il genitivo scambia i due lati: A di B -> B A
        $groups = [Collections.Generic.List[object]]::new(); $current = [Collections.Generic.List[object]]::new()
        foreach ($t in $tokens) { if ($t.Kind -eq 'genitive') { $groups.Add($current); $current = [Collections.Generic.List[object]]::new() } else { $current.Add($t) } }
        $groups.Add($current)
        $ordered = [Collections.Generic.List[object]]::new()
        for ($g = $groups.Count - 1; $g -ge 0; $g--) {
            $part = $groups[$g]; $i = 0; $tailEnglish = 0
            while ($i -lt $part.Count) {
                if ($part[$i].Kind -eq 'connector' -or -not ($part[$i].Italian -or $part[$i].Key -in $script:PrefixWords)) {
                    $ordered.Add($part[$i]); $i++
                    if ($ordered[$ordered.Count - 1].Kind -eq 'word') { $tailEnglish++ } else { $tailEnglish = 0 }
                    continue
                }
                # le parole inglesi appena prima (la testa del nome: File, Config, Server) entrano nell'inversione; i qualificatori soli (Ado, Card, Pr) restano davanti, tranne davanti a un aggettivo
                if ($tailEnglish -gt 0) {
                    $before = @($ordered[($ordered.Count - $tailEnglish)..($ordered.Count - 1)])
                    $qualifierOnly = -not ($before | Where-Object { $_.Key -notin $script:QualifierWords })
                    if (-not $qualifierOnly -or (Test-ItalianAdjective $part[$i])) {
                        $ordered.RemoveRange($ordered.Count - $tailEnglish, $tailEnglish); $i -= $tailEnglish
                    }
                    $tailEnglish = 0
                }
                $j = $i; while ($j + 1 -lt $part.Count -and $part[$j + 1].Kind -eq 'word') { $j++ }
                $tail = @()
                if ($j -gt $i + 1 -and $part[$j].Key -eq 'ore' -and $part[$j - 1].Key -match '^[0-9]+$') { $tail = @($part[$j - 1], $part[$j]); $j -= 2 }
                elseif ($j -gt $i -and ($part[$j].Key -in $script:SuffixWords -or $part[$j].Key -match '^[0-9]+$')) { $tail = @($part[$j]); $j-- }
                # frasi: una nuova comincia a ogni parola "in testa"; l'ordine delle frasi si inverte, dentro ognuna la parola in testa resta prima
                $phrases = [Collections.Generic.List[object]]::new(); $phrase = [Collections.Generic.List[object]]::new()
                for ($k = $i; $k -le $j; $k++) {
                    if ($phrase.Count -gt 0 -and $part[$k].Key -in $script:PrefixWords) { $phrases.Add($phrase); $phrase = [Collections.Generic.List[object]]::new() }
                    $phrase.Add($part[$k])
                }
                $phrases.Add($phrase)
                # una frase che comincia con Max/Min e ha altre parole (DomandaMaxCaratteri = QuestionMaxCharacters) resta dietro la frase che la precede
                $groups2 = [Collections.Generic.List[object]]::new()
                for ($p = 0; $p -lt $phrases.Count; $p++) {
                    if ($p -gt 0 -and $phrases[$p].Count -gt 1 -and $phrases[$p][0].Key -in @('max', 'min')) { $groups2[$groups2.Count - 1] += , $p } else { $groups2.Add(@($p)) }
                }
                $phraseOrder = @(for ($g2 = $groups2.Count - 1; $g2 -ge 0; $g2--) { $groups2[$g2] })
                foreach ($p in $phraseOrder) {
                    $items = $phrases[$p]; $start = 0
                    if ($items[0].Key -in $script:PrefixWords -and $items.Count -gt 1) { $ordered.Add($items[0]); $start = 1 }
                    # si inverte l'ordine dei blocchi: una parola italiana e' un blocco, le parole gia' inglesi di fila ne fanno uno solo e restano in ordine
                    $blocks = [Collections.Generic.List[object]]::new()
                    for ($k = $start; $k -lt $items.Count; $k++) {
                        if (-not $items[$k].Italian -and $blocks.Count -gt 0 -and -not $blocks[$blocks.Count - 1][0].Italian) { $blocks[$blocks.Count - 1] += , $items[$k] }
                        else { $blocks.Add(@($items[$k])) }
                    }
                    for ($b = $blocks.Count - 1; $b -ge 0; $b--) { foreach ($t in $blocks[$b]) { $ordered.Add($t) } }
                }
                foreach ($t in $tail) { $ordered.Add($t); $j++ }
                $i = $j + 1
            }
        }
        $built = ''
        for ($i = 0; $i -lt $ordered.Count; $i++) {
            $part = $ordered[$i].Text
            if ($part.Length -eq 0) { continue }
            if ($i -gt 0) { $part = $part.Substring(0, 1).ToUpperInvariant() + $part.Substring(1) }
            else {
                $firstWord = $segmentFirstWord
                if ($firstWord -cmatch '^[A-Z0-9]+$' -and $firstWord.Length -gt 1) { }
                elseif ([char]::IsUpper($firstWord[0])) { $part = $part.Substring(0, 1).ToUpperInvariant() + $part.Substring(1) }
                else { $part = $part.Substring(0, 1).ToLowerInvariant() + $part.Substring(1) }
            }
            $built += $part
        }
        $translated.Add($built)
    }
    [pscustomobject]@{ English = $(if ($changed -and $hasItalian) { $translated -join '-' } else { $Name }); Unknown = @($unknown | Select-Object -Unique); Changed = $changed }
}

function Get-JsonKeyOccurrences([string]$File, [string]$RelativeName) {
    $source = Read-SourceFile $File
    foreach ($m in [regex]::Matches($source.Text, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"\s*:')) {
        [pscustomobject]@{ File = $RelativeName; Kind = 'json-key'; Name = $m.Groups['k'].Value; Start = $m.Groups['k'].Index; Length = $m.Groups['k'].Length; Detail = 'json-key'; Context = '' }
    }
    # un identificatore di stato come valore (grafo.json, ruoli.json)
    if ($script:StateMap.Count -gt 0) {
        foreach ($m in [regex]::Matches($source.Text, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"(?!\s*:)')) {
            if ($script:StateMap.ContainsKey($m.Groups['k'].Value)) { [pscustomobject]@{ File = $RelativeName; Kind = 'json-key'; Name = $m.Groups['k'].Value; Start = $m.Groups['k'].Index; Length = $m.Groups['k'].Length; Detail = 'json-value'; Context = '' } }
        }
    }
}

$script:StateMap = [hashtable]::new([StringComparer]::Ordinal)
if (Test-Path -LiteralPath $StateIdsPath) { foreach ($r in Import-Csv -LiteralPath $StateIdsPath -Encoding utf8) { $script:StateMap[$r.Name] = $r.English } }
$mustResolve = @('state-id', 'state-id-token', 'string-function-name', 'string-dash-parameter', 'string-parameter-name', 'string-key-name', 'bareword-property', 'abbreviated-or-alias-parameter', 'embedded-json-key')
$Root = (Resolve-Path -LiteralPath $Root).Path
# gli strumenti e i loro test contengono parole italiane come dati: non si rinominano
$tracked = @(& git -C $Root ls-files | Where-Object { $_ -notlike 'tools/rename/*' -and $_ -ne 'tests/Rename.Tests.ps1' })
$powerShellFiles = @($tracked | Where-Object { $_ -match '\.(ps1|psm1)$' } | ForEach-Object { Join-Path $Root $_ })
$javaScriptFiles = @($tracked | Where-Object { $_ -match '\.js$' } | ForEach-Object { Join-Path $Root $_ })
$jsonFiles = @($tracked | Where-Object { $_ -match '^config/.*\.json$' } | ForEach-Object { Join-Path $Root $_ })

function Get-RelativePath([string]$Full) { $Full.Substring($Root.Length + 1).Replace('\', '/') }

$definitions = Get-RepoDefinitions $powerShellFiles
$occurrences = [Collections.Generic.List[object]]::new()
foreach ($file in $powerShellFiles) { foreach ($o in (Get-PowerShellOccurrences $file (Get-RelativePath $file) $definitions)) { $occurrences.Add($o) } }
foreach ($file in $javaScriptFiles) { foreach ($o in (Get-JavaScriptOccurrences $file (Get-RelativePath $file))) { $occurrences.Add($o) } }
foreach ($file in $jsonFiles) { foreach ($o in (Get-JsonKeyOccurrences $file (Get-RelativePath $file))) { $occurrences.Add($o) } }

# Nomi che il repo definisce: una funzione e' nostra solo se ha una definizione (le chiamate a cmdlet esterni non entrano nel dizionario).
$definedFunctions = @{}
foreach ($o in $occurrences) { if ($o.Kind -eq 'function' -and $o.Detail -eq 'definition') { $definedFunctions[$o.Name.ToLowerInvariant()] = $o.Name } }

$rows = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
function Add-Row([string]$Kind, [string]$Name, [string]$File, [string]$OccurrenceFile, [string]$Spelling = $Name) {
    $key = "$Kind|$Name|$File"
    if (-not $rows.ContainsKey($key)) { $rows[$key] = [pscustomobject]@{ Kind = $Kind; Name = $Name; File = $File; Count = 0; Files = [Collections.Generic.HashSet[string]]::new(); Declared = $false; Detail = [Collections.Generic.HashSet[string]]::new(); Spellings = @{} } }
    $r = $rows[$key]; $r.Count++; [void]$r.Files.Add($OccurrenceFile); $r.Spellings[$Spelling] = 1 + [int]$r.Spellings[$Spelling]; $r
}

$variableLikeKind = @{}
foreach ($o in $occurrences) {
    if ($o.Kind -eq 'parameter' -or ($o.Kind -eq 'variable' -and $o.Detail -eq 'parameter-declaration')) { $variableLikeKind[$o.Name.ToLowerInvariant()] = 'parameter' }
}
foreach ($o in $occurrences) {
    switch ($o.Kind) {
        'function' { if ($definedFunctions.ContainsKey($o.Name.ToLowerInvariant())) { [void](Add-Row 'function' $definedFunctions[$o.Name.ToLowerInvariant()] '' $o.File) } }
        { $_ -in 'variable', 'parameter' } {
            $lower = $o.Name.ToLowerInvariant()
            $kind = if ($variableLikeKind.ContainsKey($lower)) { 'parameter' } else { 'variable' }
            # un nome si scrive nel dizionario con la forma piu' frequente; il lookup nell'applicazione e' senza maiuscole
            $row = Add-Row $kind $lower '' $o.File $o.Name
            if ($o.Detail) { [void]$row.Detail.Add($o.Detail) }
        }
        'key' { [void](Add-Row 'key' $o.Name '' $o.File) }
        'js' { [void](Add-Row 'js' $o.Name '' $o.File) }
        'json-key' { [void](Add-Row 'json-key' $o.Name $o.File $o.File) }
    }
}

$flagRows = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
foreach ($o in $occurrences) {
    if ($o.Kind -ne 'flag' -or $o.Detail -notin $mustResolve) { continue }
    $kind = if ($o.Detail -eq 'embedded-json-key') { 'embedded-key' } else { 'string' }
    $id = "$kind|$($o.Name)|$($o.File)"
    if (-not $flagRows.ContainsKey($id)) { $flagRows[$id] = [pscustomobject]@{ Kind = $kind; Name = $o.Name; File = $o.File; Count = 0; Contexts = @{}; Detail = $o.Detail } }
    $flagRows[$id].Count++
    $c = if ($o.Context) { $o.Context } else { '-' }; $flagRows[$id].Contexts[$c] = 1 + $(if ($flagRows[$id].Contexts.ContainsKey($c)) { $flagRows[$id].Contexts[$c] } else { 0 })
}
foreach ($row in $rows.Values) {
    if ($row.Kind -in 'variable', 'parameter') { $row.Name = ($row.Spellings.GetEnumerator() | Sort-Object @{ Expression = { $_.Value }; Descending = $true }, @{ Expression = { $_.Key }; Descending = $false } | Select-Object -First 1).Key }
}
$lexicon = Read-Lexicon $LexiconPath $EnglishWordsPath ''
$lexiconJs = Read-Lexicon $LexiconPath $EnglishWordsPath 'js'
# gli identificatori di stato di config/stati.json sono chiavi del file e anche valori in tutto il codice: non si toccano finche' non si decide
$stateIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($o in $occurrences) { if ($o.Kind -eq 'json-key' -and $o.File -eq 'config/stati.json') { [void]$stateIds.Add($o.Name) } }
$overrides = @()
if (Test-Path -LiteralPath $OverridesPath) { $overrides = @(Import-Csv -LiteralPath $OverridesPath -Encoding utf8) }
# funzioni, variabili e parametri non distinguono le maiuscole; le altre righe si'
function Find-Override($Row) {
    $caseless = $Row.Kind -in 'function', 'variable', 'parameter'
    foreach ($o in $overrides) {
        $sameName = if ($caseless) { $o.Name -ieq $Row.Name } else { $o.Name -ceq $Row.Name }
        if ($sameName -and -not $o.Files -and ($o.Kinds -eq '*' -or -not $o.Kinds -or ($o.Kinds -split ',') -contains $Row.Kind)) { return $o }
    }
    $null
}
$existing = [hashtable]::new([StringComparer]::Ordinal)
if (Test-Path -LiteralPath $DictionaryPath) { foreach ($row in Import-Csv -LiteralPath $DictionaryPath -Encoding utf8) { $existing["$($row.Kind)|$($row.Name)|$($row.File)"] = $row } }

$result = [Collections.Generic.List[object]]::new()
$allUnknown = [Collections.Generic.Dictionary[string, int]]::new()
foreach ($row in $rows.Values) {
    $key = "$($row.Kind)|$($row.Name)|$($row.File)"
    $previous = $existing[$key]
    $flags = [Collections.Generic.List[string]]::new()
    $english = ''
    $override = Find-Override $row
    if ($row.Kind -in 'key', 'json-key', 'string', 'embedded-key' -and $script:StateMap.ContainsKey($row.Name)) { $english = $script:StateMap[$row.Name]; $flags.Add('state-id') }
    elseif ($override) {
        $english = $override.English; $flags.Add('override')
        # variabili e parametri non distinguono le maiuscole: la prima lettera segue quella del nome com'e' scritto
        if ($row.Kind -in 'variable', 'parameter' -and $english -ne '=' -and $english.Length -gt 0 -and $row.Name.Length -gt 0) {
            $english = $(if ([char]::IsUpper($row.Name[0])) { $english.Substring(0, 1).ToUpperInvariant() } else { $english.Substring(0, 1).ToLowerInvariant() }) + $english.Substring(1)
        }
    }
    elseif ($previous -and $previous.English -and -not $Check -and (-not $Regenerate -or $previous.Flags -match '(^|;)manual(;|$)')) { $english = $previous.English }
    if (-not $english) {
        $proposal = Convert-NameWithLexicon $row.Name $(if ($row.Kind -eq 'js') { $lexiconJs } else { $lexicon })
        if ($row.Kind -in 'key', 'variable', 'parameter', 'js' -and $row.Name -cmatch '^[A-Z][A-Z0-9]*(_[A-Z0-9]+)+$') { $english = '='; $flags.Add('env-var-or-constant') }
        elseif ($proposal.Unknown.Count -eq 0) { $english = if ($proposal.English -ceq $row.Name) { '=' } else { $proposal.English } }
        else { foreach ($w in $proposal.Unknown) { $allUnknown[$w] = 1 + $(if ($allUnknown.ContainsKey($w)) { $allUnknown[$w] } else { 0 }) }; $flags.Add('unknown:' + ($proposal.Unknown -join ',')) }
    }
    if ($Check) {
        $proposal = Convert-NameWithLexicon $row.Name $(if ($row.Kind -eq 'js') { $lexiconJs } else { $lexicon })
        if ($row.Kind -in 'function', 'variable', 'parameter', 'key', 'js' -and $proposal.Unknown.Count -eq 0 -and $proposal.English -cne $row.Name) { $result.Add([pscustomobject]@{ Kind = $row.Kind; Name = $row.Name; Italian = $proposal.English }) }
        continue
    }
    $result.Add([pscustomobject][ordered]@{ Kind = $row.Kind; Name = $row.Name; English = $english; File = $row.File; Count = $row.Count; Files = $row.Files.Count; Flags = ($flags -join ';') })
}
# righe con un file: la stessa parola vale due cose in due file diversi (Gesto: azione manuale o rimedio); la colonna Files di overrides.csv elenca i file (separati da ';')
foreach ($o in $overrides | Where-Object { $_.Files }) {
    foreach ($file in $o.Files -split ';') {
        foreach ($kind in $o.Kinds -split ',') {
            if ($kind -notin 'variable', 'parameter') { continue }
            $hits = @($occurrences | Where-Object { $_.File -eq $file -and $_.Kind -eq $kind -and $_.Name -ieq $o.Name })
            if ($hits.Count -eq 0) { continue }
            $spelling = ($hits | Group-Object Name | Sort-Object Count -Descending | Select-Object -First 1).Name
            $scoped = $o.English
            $scoped = $(if ([char]::IsUpper($spelling[0])) { $scoped.Substring(0, 1).ToUpperInvariant() } else { $scoped.Substring(0, 1).ToLowerInvariant() }) + $scoped.Substring(1)
            $result.Add([pscustomobject][ordered]@{ Kind = $kind; Name = $spelling; English = $scoped; File = $file; Count = $hits.Count; Files = 1; Flags = 'override;scoped' })
        }
    }
}
# stringhe segnalate: una riga per (file, testo) se il nome che nasconde cambia; la proposta e' la stessa traduzione del nome
if (-not $Check) {
    $english = [hashtable]::new([StringComparer]::Ordinal)
    # una chiave che il dizionario lascia com'e' (vocabolario di valori) resta com'e' anche citata: non prende la traduzione del parametro omonimo
    $keptKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in $result) { if ($r.Kind -eq 'key' -and $r.English -eq '=') { [void]$keptKeys.Add($r.Name) } }
    $jsonKeyNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in $result) { if ($r.Kind -eq 'json-key') { [void]$jsonKeyNames.Add($r.Name) } }
    foreach ($r in $result) {
        if ($r.English -and $r.English -ne '=') {
            if ($r.Kind -eq 'key') { $english["key|$($r.Name)"] = $r.English }
            elseif ($r.Kind -eq 'json-key' -and -not $english.ContainsKey("key|$($r.Name)")) { $english["key|$($r.Name)"] = $r.English }
            elseif ($r.Kind -eq 'function') { $english["function|$($r.Name.ToLowerInvariant())"] = $r.English }
            elseif ($r.Kind -in 'variable', 'parameter') { $english["var|$($r.Name.ToLowerInvariant())"] = $r.English }
        }
    }
    $structuralByFile = @{}
    foreach ($o in $occurrences) {
        if ($o.Kind -in 'key', 'parameter') {
            if (-not $structuralByFile.ContainsKey($o.File)) { $structuralByFile[$o.File] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
            [void]$structuralByFile[$o.File].Add($o.Name)
        }
    }
    foreach ($f in $flagRows.Values) {
        $name = $f.Name; $proposal = $null
        switch ($f.Detail) {
            # una parola sola che coincide con il nome di una funzione e' di solito una chiave (Storia, Voce): la traduzione e' quella della chiave, non quella della funzione
            'string-function-name' { $proposal = $english["function|$($name.ToLowerInvariant())"]; if (-not $name.Contains('-')) { $keyEnglish = $english["key|$name"]; if (-not $keyEnglish) { $keyEnglish = $english["var|$($name.ToLowerInvariant())"] }; if ($keyEnglish) { $proposal = $keyEnglish } } }
            'string-dash-parameter' { $p = $english["var|$($name.TrimStart('-').ToLowerInvariant())"]; if ($p) { $proposal = '-' + $p } }
            'abbreviated-or-alias-parameter' { $proposal = $english["var|$($name.ToLowerInvariant())"] }
            { $_ -in 'state-id', 'state-id-token' } { $proposal = $script:StateMap[$name] }
            default { $proposal = $english["key|$name"]; if (-not $proposal) { $proposal = $english["var|$($name.ToLowerInvariant())"] }; if (-not $proposal) { $proposal = $script:StateMap[$name] }; if ($proposal -and -not $english["key|$name"] -and $keptKeys.Contains($name)) { $proposal = '=' } }
        }
        if (-not $proposal) { continue }
        $id = "$($f.Kind)|$name|$($f.File)"
        $previous = $existing[$id]
        $contextList = @($f.Contexts.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { $_.Key })
        $contexts = ($contextList | Select-Object -First 3) -join ' '
        # perche' si propone di rinominare: la stringa e' la chiave di un accessore, una proprieta' nominata da un comando, un nome che il file usa come chiave;
        # altrimenti e' un valore (uno stato, un ruolo, un testo) e resta com'e'.
        $isNamingFunction = $f.Detail -in 'string-dash-parameter', 'abbreviated-or-alias-parameter' -or ($f.Detail -eq 'string-function-name' -and $name.Contains('-'))
        $basis = 'value'
        if ($f.Detail -in 'state-id', 'state-id-token') { $basis = 'state-id' }
        elseif ($isNamingFunction -or $f.Detail -eq 'embedded-json-key') { $basis = 'name' }
        elseif ($f.Detail -eq 'bareword-property') { $basis = 'property' }
        elseif ($contextList | Where-Object { $_ -match '^(script:)?(Get-Campo|Set-Impostazione)' }) { $basis = 'accessor' }
        elseif ($contextList | Where-Object { $_ -in 'Format-Table', 'Format-List', 'Sort-Object', 'Select-Object', 'Group-Object', 'Measure-Object' }) { $basis = 'property' }
        elseif ($structuralByFile["$($f.File)"] -and $structuralByFile["$($f.File)"].Contains($name)) { $basis = if ($name -cmatch '^[a-zA-Z][a-z0-9]*[A-Z_]|^[A-Z][a-z]+[A-Z]') { 'structural' } else { 'structural-single' } }
        # un nome composto che e' una chiave di un config/*.json e' una chiave anche in una stringa del codice (un elenco di chiavi da controllare), non un valore
        elseif ($name -cmatch '^[a-zA-Z][a-z0-9]*[A-Z_]|^[A-Z][a-z]+[A-Z]' -and $jsonKeyNames.Contains($name)) { $basis = 'structural' }
        # una parola sola che coincide con una chiave o un parametro del file puo' essere un valore (un ruolo, uno stato, un nome di file): resta com'e' finche' una persona non decide
        $default = if ($basis -in 'value', 'structural-single') { '=' } else { $proposal }
        if ($basis -eq 'structural-single') { $contexts = "$contexts;review:parola-singola" }
        # un '=' di overrides.csv per questo tipo di riga vale anche qui (le traduzioni delle stringhe si decidono per riga o per occorrenza)
        $flagOverride = Find-Override ([pscustomobject]@{ Kind = $f.Kind; Name = $name })
        $flagOverrideEnglish = $null
        if ($flagOverride -and $flagOverride.Kinds -and ($flagOverride.Kinds -split ',') -contains $f.Kind -and $flagOverride.English -eq '=') { $flagOverrideEnglish = $flagOverride.English; $contexts = "$contexts;override" }
        $result.Add([pscustomobject][ordered]@{ Kind = $f.Kind; Name = $name; English = $(if ($null -ne $flagOverrideEnglish) { $flagOverrideEnglish } elseif ($previous -and $previous.English -and (-not $Regenerate -or $previous.Flags -match '(^|;)manual(;|$)')) { $previous.English } else { $default }); File = $f.File; Count = $f.Count; Files = 1; Flags = "basis:$basis;context:$contexts;$($f.Detail)" })
    }
}
# righe del dizionario che il codice non produce (ruoli, comandi, file, stringhe): si tengono come sono
if (-not $Check) {
    $produced = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $result) { $produced["$($r.Kind)|$($r.Name)|$($r.File)"] = $true }
    foreach ($k in $existing.Keys) {
        $row = $existing[$k]
        if (-not $produced.ContainsKey($k) -and $row.Kind -in 'role', 'command', 'file') { $result.Add([pscustomobject][ordered]@{ Kind = $row.Kind; Name = $row.Name; English = $row.English; File = $row.File; Count = $row.Count; Files = $row.Files; Flags = $row.Flags }) }
    }
}

if ($Check) {
    if ($result.Count) { $result | Sort-Object Kind, Name | Format-Table -AutoSize | Out-String -Width 200 | Write-Host; Write-Host "Nomi con parole italiane: $($result.Count)"; exit 1 }
    Write-Host 'Nessun nome con parole italiane del lessico.'; exit 0
}

$sorted = $result | Sort-Object @{ Expression = { @('function', 'parameter', 'variable', 'key', 'js', 'json-key', 'string', 'embedded-key', 'role', 'command', 'file').IndexOf($_.Kind) } }, @{ Expression = { $_.Name.ToLowerInvariant() } }, File
$sorted | Export-Csv -LiteralPath $DictionaryPath -Encoding utf8
$byKind = $sorted | Group-Object Kind | ForEach-Object { "$($_.Name)=$($_.Count)" }
$open = @($sorted | Where-Object { -not $_.English }).Count
Write-Host "Dizionario: $($sorted.Count) righe ($($byKind -join ', ')), $open senza traduzione."
if ($allUnknown.Count) {
    $unknownPath = Join-Path (Split-Path $DictionaryPath -Parent) 'unknown-words.txt'
    ($allUnknown.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { '{0},{1}' -f $_.Key, $_.Value }) | Set-Content -LiteralPath $unknownPath -Encoding utf8
    Write-Host "Parole che il lessico non conosce: $($allUnknown.Count) (in $unknownPath)"
}
