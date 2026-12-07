<#
.SYNOPSIS
    Applica il dizionario dei nomi sulle posizioni esatte che da' il parser; con -CheckOnly controlla soltanto il dizionario.
.DESCRIPTION
    Non fa sostituzioni di testo: ogni modifica e' una posizione (inizio, lunghezza) trovata dal parser di PowerShell o dal
    tokenizer del JavaScript. Le stringhe non si toccano se il dizionario non le elenca (righe `string` e `embedded-key`, file per file).
    Senza -Apply scrive soltanto il riepilogo di cio' che farebbe. Con -CheckOnly controlla il dizionario: righe senza traduzione,
    nomi inglesi che finiscono uguali, nomi riservati di PowerShell, collisioni con nomi che restano, stringhe segnalate e non decise.
    Un controllo che trova un problema esce con codice 1 e non scrive niente.
.PARAMETER Root
    Radice del repo (default: la cartella sopra tools/rename).
.PARAMETER DictionaryPath
    Il dizionario (CSV: Kind, Name, English, File, Count, Files, Flags).
.PARAMETER Kind
    Quali tipi di riga applicare (default: tutti quelli che il dizionario ha). Serve a fare un passo alla volta.
.PARAMETER StringDetail
    Con la riga `string`: rinomina solo le stringhe di questo tipo di segnalazione (per esempio solo i nomi di funzione e di parametro nel passo 3).
.PARAMETER StringBasis
    Con la riga `string`: rinomina solo le righe con questa base (`name`: nomi di funzione e di parametro, passo 3; `accessor`, `structural`, `property`: chiavi di dati, passo 5).
.PARAMETER Path
    Limita l'applicazione ai file il cui percorso relativo corrisponde a uno di questi pattern (-like), per fare un modulo alla volta.
.PARAMETER Apply
    Scrive i file. Senza, mostra soltanto il riepilogo.
.PARAMETER CheckOnly
    Controlla il dizionario e il codice, non modifica niente.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent),
    [string]$DictionaryPath = (Join-Path $PSScriptRoot 'dictionary.csv'),
    [ValidateSet('function', 'parameter', 'variable', 'key', 'js', 'json-key', 'string', 'embedded-key')][string[]]$Kind,
    [ValidateSet('string-function-name', 'string-dash-parameter', 'string-parameter-name', 'string-key-name', 'bareword-property', 'abbreviated-or-alias-parameter', 'embedded-json-key', 'state-id', 'state-id-token')][string[]]$StringDetail,
    [ValidateSet('name', 'accessor', 'structural', 'structural-single', 'property', 'value')][string[]]$StringBasis,
    [string[]]$Path,
    [switch]$Apply,
    [switch]$CheckOnly
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'IdentifierScan.psm1') -Force

# Segnalazioni che chiedono una decisione scritta nel dizionario (le altre sono solo informative).
$MustResolve = @('state-id', 'state-id-token', 'string-function-name', 'string-dash-parameter', 'string-parameter-name', 'string-key-name', 'bareword-property', 'abbreviated-or-alias-parameter', 'embedded-json-key')
$IdentifierPattern = '^[A-Za-z_][A-Za-z0-9_]*$'
$FunctionPattern = '^[A-Za-z_][A-Za-z0-9_]*(-[A-Za-z0-9_]+)*$'

$Root = (Resolve-Path -LiteralPath $Root).Path
# parole che in JavaScript non sono nomi validi (ES2015 + quelle riservate in modo stretto)
$script:JavaScriptReserved = 'arguments','await','break','case','catch','class','const','continue','debugger','default','delete','do','else','enum','eval','export','extends','false','finally','for','function','if','implements','import','in','instanceof','interface','let','new','null','package','private','protected','public','return','static','super','switch','this','throw','true','try','typeof','var','void','while','with','yield'
$problems = [Collections.Generic.List[string]]::new()

# ---- dizionario -------------------------------------------------------------------------------------------------------------------
$rows = @(Import-Csv -LiteralPath $DictionaryPath -Encoding utf8)
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($row in $rows) {
    $id = "$($row.Kind)|$($row.Name)|$($row.File)"
    if ($row.Kind -in 'function', 'parameter', 'variable') { $id = "$(if ($row.Kind -eq 'function') { 'function' } else { 'variable-like' })|$($row.Name.ToLowerInvariant())|$($row.File)" }
    if (-not $seen.Add($id)) { $problems.Add("riga doppia nel dizionario: $id") }
    if (-not $row.English) { $problems.Add("senza traduzione: $($row.Kind) $($row.Name) $($row.File)") }
}
function Get-Renamed([string[]]$KindName) { $rows | Where-Object { $_.Kind -in $KindName -and $_.English -and $_.English -ne '=' } }

$functionRows = @{}; foreach ($r in $rows | Where-Object Kind -eq 'function') { $functionRows[$r.Name.ToLowerInvariant()] = $r.English }
$variableRows = @{}; $variableScoped = @{}
foreach ($r in $rows | Where-Object { $_.Kind -in 'variable', 'parameter' }) { if ($r.File) { $variableScoped["$($r.File)|$($r.Name.ToLowerInvariant())"] = $r } else { $variableRows[$r.Name.ToLowerInvariant()] = $r } }
$keyRows = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $rows | Where-Object Kind -eq 'key') { $keyRows["$($r.File)|$($r.Name)"] = $r.English }
$jsRows = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $rows | Where-Object Kind -eq 'js') { $jsRows[$r.Name] = $r.English }
$jsonKeyRows = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $rows | Where-Object Kind -eq 'json-key') { $jsonKeyRows["$($r.File)|$($r.Name)"] = $r.English }
$stringRows = [hashtable]::new([StringComparer]::Ordinal); $basisOfString = [hashtable]::new([StringComparer]::Ordinal)
foreach ($r in $rows | Where-Object Kind -eq 'string') { $stringRows["$($r.File)|$($r.Name)"] = $r.English; $basisOfString["$($r.File)|$($r.Name)"] = if ($r.Flags -match 'basis:([a-z-]+)') { $Matches[1] } else { '' } }
$embeddedRows = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $rows | Where-Object Kind -eq 'embedded-key') { $embeddedRows["$($r.File)|$($r.Name)"] = $r.English }
# La stessa parola puo' essere una chiave in un punto del file e un valore in un altro: la riga `string` decide per tutto il file, e
# string-occurrences.csv (File, Line, Name, English, Reason) decide per una singola occorrenza, riga per riga del file COME E' ORA
# (le righe non si spostano: la rinomina non toglie ne' aggiunge a capo). English `=` lascia com'e'. Line `799#2` vale solo per la seconda
# occorrenza di quel nome su quella riga (contate fra le stringhe segnalate, da sinistra), quando la stessa riga ha il nome come chiave e come testo.
$occurrenceRows = [hashtable]::new([StringComparer]::Ordinal)
$occurrencesPath = Join-Path (Split-Path -Parent $DictionaryPath) 'string-occurrences.csv'
if (Test-Path -LiteralPath $occurrencesPath) {
    foreach ($r in Import-Csv -LiteralPath $occurrencesPath -Encoding utf8) {
        $k = "$($r.File)|$($r.Line)|$($r.Name)"
        if ($occurrenceRows.ContainsKey($k)) { $problems.Add("occorrenza doppia in string-occurrences.csv: $k") }
        if (-not $r.English) { $problems.Add("occorrenza senza English in string-occurrences.csv: $k") }
        $occurrenceRows[$k] = $r.English
    }
}
$lineStarts = @{}
function Get-LineOf([string]$File, [int]$Start) {
    if (-not $lineStarts.ContainsKey($File)) {
        $text = (Read-SourceFile (Get-FullPath $File)).Text
        $list = [Collections.Generic.List[int]]::new()
        for ($i = $text.IndexOf("`n"); $i -ge 0; $i = $text.IndexOf("`n", $i + 1)) { $list.Add($i) }
        $lineStarts[$File] = $list.ToArray()
    }
    $index = [Array]::BinarySearch($lineStarts[$File], $Start)
    if ($index -lt 0) { $index = -1 - $index }
    $index + 1
}

# ---- scansione ----------------------------------------------------------------------------------------------------------------------
# gli strumenti e i loro test contengono parole italiane come dati: non si rinominano
$tracked = @(& git -C $Root ls-files | Where-Object { $_ -notlike 'tools/rename/*' -and $_ -ne 'tests/Rename.Tests.ps1' })
function Get-FullPath([string]$Relative) { Join-Path $Root $Relative }
$powerShellFiles = @($tracked | Where-Object { $_ -match '\.(ps1|psm1)$' })
$javaScriptFiles = @($tracked | Where-Object { $_ -match '\.js$' })
$jsonFiles = @($tracked | Where-Object { $_ -match '^config/.*\.json$' })
$definitions = Get-RepoDefinitions @($powerShellFiles | ForEach-Object { Get-FullPath $_ })
$occurrences = [Collections.Generic.List[object]]::new()
foreach ($f in $powerShellFiles) { foreach ($o in (Get-PowerShellOccurrences (Get-FullPath $f) $f $definitions)) { $occurrences.Add($o) } }
foreach ($f in $javaScriptFiles) { foreach ($o in (Get-JavaScriptOccurrences (Get-FullPath $f) $f)) { $occurrences.Add($o) } }
# il posto di ogni stringa segnalata fra quelle con lo stesso nome sulla stessa riga: `file|riga#n|nome`
$flagSite = @{}
foreach ($g in @($occurrences | Where-Object { $_.Kind -eq 'flag' -or ($_.Kind -eq 'key' -and $_.Detail -in 'index-key', 'hashtable-key') } | Group-Object { "$($_.File)|$(Get-LineOf $_.File $_.Start)|$($_.Name)" })) {
    $n = 0
    foreach ($o in @($g.Group | Sort-Object Start)) { $n++; $parts = $g.Name -split '\|'; $flagSite["$($o.File)|$($o.Start)"] = "$($parts[0])|$($parts[1])#$n|$($parts[2])" }
}
foreach ($f in $jsonFiles) {
    $text = (Read-SourceFile (Get-FullPath $f)).Text
    foreach ($m in [regex]::Matches($text, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"\s*:')) {
        $occurrences.Add([pscustomobject]@{ File = $f; Kind = 'json-key'; Name = $m.Groups['k'].Value; Start = $m.Groups['k'].Index; Length = $m.Groups['k'].Length; Detail = 'json-key'; Context = '' })
    }
    # un identificatore di stato come valore: lo cerca il dizionario (riga json-key con lo stesso nome nello stesso file)
    foreach ($m in [regex]::Matches($text, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"(?!\s*:)')) {
        if ($jsonKeyRows.ContainsKey("$f|$($m.Groups['k'].Value)")) {
            $occurrences.Add([pscustomobject]@{ File = $f; Kind = 'json-key'; Name = $m.Groups['k'].Value; Start = $m.Groups['k'].Index; Length = $m.Groups['k'].Length; Detail = 'json-value'; Context = '' })
        }
    }
    # il nome di una funzione del repo scritto nel JSON (config/grafo.json: le funzioni di Decisioni.psm1 e i loro stati) segue la funzione
    foreach ($m in [regex]::Matches($text, '"(?<k>[A-Za-z]+-[A-Za-z]+)"')) {
        if ($definitions.Functions.ContainsKey($m.Groups['k'].Value.ToLowerInvariant())) {
            $occurrences.Add([pscustomobject]@{ File = $f; Kind = 'function'; Name = $m.Groups['k'].Value; Start = $m.Groups['k'].Index; Length = $m.Groups['k'].Length; Detail = 'json-function-name'; Context = '' })
        }
    }
}

# ---- nuovo testo di un'occorrenza ----------------------------------------------------------------------------------------------------
# $null = non si tocca. Per i nomi di variabile e di parametro PowerShell non distingue le maiuscole: l'iniziale segue l'originale.
# La prima lettera della traduzione segue quella del nome com'e' scritto: chiavi e stringhe che nominano lo stesso campo devono avere la stessa grafia,
# perche alcune tabelle (le copie con [hashtable]::new, System.Text.Json) distinguono le maiuscole. Vale per ogni tipo tranne js (ha le sue regole).
function Get-NewText($o) {
    $text = Get-NewTextRaw $o
    if ($text -and $text -ne '=' -and $o.Kind -ne 'js' -and $o.Name -match '^[A-Za-z]' -and $text -match '^[A-Za-z]' -and $o.Detail -notin 'state-id', 'state-id-token') {
        $first = if ($o.Name -cmatch '^[A-Z]') { $text.Substring(0, 1).ToUpperInvariant() } else { $text.Substring(0, 1).ToLowerInvariant() }
        return $first + $text.Substring(1)
    }
    $text
}
function Get-NewTextRaw($o) {
    switch ($o.Kind) {
        'function' { $e = $functionRows[$o.Name.ToLowerInvariant()]; if ($e -and $e -ne '=') { return $e } }
        { $_ -in 'variable', 'parameter' } {
            $r = $variableScoped["$($o.File)|$($o.Name.ToLowerInvariant())"]; if (-not $r) { $r = $variableRows[$o.Name.ToLowerInvariant()] }
            if ($r -and $r.English -and $r.English -ne '=') {
                $e = $r.English
                if ($o.Name -cmatch '^[A-Z]') { $e = $e.Substring(0, 1).ToUpperInvariant() + $e.Substring(1) }
                elseif ($o.Name -cmatch '^[a-z]') { $e = $e.Substring(0, 1).ToLowerInvariant() + $e.Substring(1) }
                return $e
            }
        }
        'key' {
            # $tabella['Nome'] su una tabella riempita di testo (i titoli delle sezioni del file di una card): lo decide string-occurrences.csv
            if ($o.Detail -in 'index-key', 'hashtable-key' -and $occurrenceRows.Count -gt 0) {
                $ek = $flagSite["$($o.File)|$($o.Start)"]
                if (-not $occurrenceRows.ContainsKey($ek)) { $ek = "$($o.File)|$(Get-LineOf $o.File $o.Start)|$($o.Name)" }
                if ($occurrenceRows.ContainsKey($ek)) { $e = $occurrenceRows[$ek]; if ($e -and $e -ne '=') { return $e } else { return $null } }
            }
            $e = $keyRows["$($o.File)|$($o.Name)"]; if (-not $e) { $e = $keyRows["|$($o.Name)"] }; if ($e -and $e -ne '=') { return $e } }
        'js' { $e = $jsRows[$o.Name]; if ($e -and $e -ne '=') { return $e } }
        'json-key' { $e = $jsonKeyRows["$($o.File)|$($o.Name)"]; if ($e -and $e -ne '=') { return $e } }
        'flag' {
            if ($occurrenceRows.Count -gt 0) {
                $ek = $flagSite["$($o.File)|$($o.Start)"]
                if (-not $occurrenceRows.ContainsKey($ek)) { $ek = "$($o.File)|$(Get-LineOf $o.File $o.Start)|$($o.Name)" }
                if ($occurrenceRows.ContainsKey($ek)) { $e = $occurrenceRows[$ek]; if ($e -and $e -ne '=') { return $e } else { return $null } }
            }
            # una riga di stringhe 'accessor' vale per le occorrenze che sono argomento di Get-Campo o di un comando che nomina una proprieta (Where-Object, Sort-Object...) (o elencate in string-occurrences.csv): lo stesso testo altrove (New-Attesa 'sessione', Esito = 'errore') e un valore
            if ($o.Detail -ne 'embedded-json-key' -and $basisOfString["$($o.File)|$($o.Name)"] -eq 'accessor' -and $o.Detail -ne 'bareword-property' -and $o.Context -notmatch '(^|[\:])(Get-Campo|Set-Impostazione)$' -and $o.Context -notin 'Select-Object', 'Sort-Object', 'Group-Object', 'Format-Table', 'Format-List', 'Measure-Object', 'Where-Object', 'ForEach-Object', 'ConvertTo-Csv', 'Export-Csv', 'Compare-Object') { return $null }
            if ($o.Detail -eq 'embedded-json-key') { $e = $embeddedRows["$($o.File)|$($o.Name)"] } elseif ($o.Detail -in $MustResolve) { $e = $stringRows["$($o.File)|$($o.Name)"] } else { $e = $null }
            if ($e -and $e -ne '=') { return $e }
        }
    }
    $null
}
function Get-KindOfOccurrence($o) {
    switch ($o.Kind) { 'flag' { if ($o.Detail -eq 'embedded-json-key') { 'embedded-key' } else { 'string' } } 'parameter' { 'parameter' } default { $o.Kind } }
}

# Un comando di PowerShell: un cmdlet, un alias o una funzione di un modulo installato (nelle cartelle di PSModulePath). Le funzioni che la
# sessione ha caricato da un repo (i moduli di questo, importati dai test) non contano: altrimenti il controllo dipende da cosa e' caricato.
function Test-PowerShellCommand([string]$Name) {
    $roots = @($env:PSModulePath -split [IO.Path]::PathSeparator | Where-Object { $_ })
    foreach ($c in @(Get-Command -Name $Name -ErrorAction SilentlyContinue)) {
        if ($c.CommandType -in 'Cmdlet', 'Alias', 'Application') { return $true }
        if ($c.Module -and $c.Module.Path -and @($roots | Where-Object { $c.Module.Path.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { return $true }
    }
    $false
}

# ---- controlli ----------------------------------------------------------------------------------------------------------------------
$reserved = Get-ReservedNames
# Una segnalazione chiede una decisione solo se il nome che nasconde cambierebbe: se il dizionario lo lascia com'e', non c'e' niente da decidere.
function Get-FlagProposal($o) {
    $name = $o.Name
    switch ($o.Detail) {
        'string-function-name' { $e = $functionRows[$name.ToLowerInvariant()]; if ($e -and $e -ne '=') { return $e } }
        'string-dash-parameter' { $r = $variableRows[$name.TrimStart('-').ToLowerInvariant()]; if ($r -and $r.English -ne '=') { return '-' + $r.English } }
        'abbreviated-or-alias-parameter' { $r = $variableRows[$name.ToLowerInvariant()]; if ($r -and $r.English -ne '=') { return $r.English } }
        { $_ -in 'state-id', 'state-id-token' } { return '(stato)' }
        { $_ -in 'string-parameter-name', 'string-key-name', 'bareword-property', 'embedded-json-key' } {
            $k = $keyRows["|$name"]; if ($k -and $k -ne '=') { return $k }
            $r = $variableRows[$name.ToLowerInvariant()]; if ($r -and $r.English -ne '=') { return $r.English }
        }
    }
    $null
}
$unresolved = @($occurrences | Where-Object {
        $_.Kind -eq 'flag' -and $_.Detail -in $MustResolve -and $null -ne (Get-FlagProposal $_) -and
        -not ($(if ($_.Detail -eq 'embedded-json-key') { $embeddedRows } else { $stringRows }).ContainsKey("$($_.File)|$($_.Name)"))
    } | Group-Object File, Name, Detail)
foreach ($g in $unresolved | Select-Object -First 200) { $problems.Add("segnalazione senza decisione: $($g.Group[0].Detail) '$($g.Group[0].Name)' in $($g.Group[0].File) ($($g.Count) volte)") }
if ($occurrenceRows.Count -gt 0) {
    $flagSites = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($o in $occurrences | Where-Object { $_.Kind -eq 'key' -and $_.Detail -in 'index-key', 'hashtable-key' }) { [void]$flagSites.Add("$($o.File)|$(Get-LineOf $o.File $o.Start)|$($o.Name)"); [void]$flagSites.Add($flagSite["$($o.File)|$($o.Start)"]) }
    foreach ($o in $occurrences | Where-Object { $_.Kind -eq 'flag' }) { [void]$flagSites.Add("$($o.File)|$(Get-LineOf $o.File $o.Start)|$($o.Name)"); [void]$flagSites.Add($flagSite["$($o.File)|$($o.Start)"]) }
    foreach ($k in $occurrenceRows.Keys) { if (-not $flagSites.Contains($k)) { $problems.Add("occorrenza di string-occurrences.csv che non c'e: $k") } }
}
if ($unresolved.Count -gt 200) { $problems.Add("... e altre $($unresolved.Count - 200) segnalazioni senza decisione") }

function Test-Target([string]$Label, [string]$English, [string]$Pattern) {
    if ($English -notmatch $Pattern) { $problems.Add("nome inglese non valido: $Label -> '$English'") }
}

# funzioni: nomi inglesi diversi fra loro, diversi da quelli che restano, diversi da comandi esistenti
$definitionFiles = @{}
foreach ($o in $occurrences) { if ($o.Kind -eq 'function' -and $o.Detail -eq 'definition') { if (-not $definitionFiles.ContainsKey($o.Name.ToLowerInvariant())) { $definitionFiles[$o.Name.ToLowerInvariant()] = [Collections.Generic.HashSet[string]]::new() }; [void]$definitionFiles[$o.Name.ToLowerInvariant()].Add($o.File) } }
function Test-IsTestFile([string]$File) { $File -like 'tests/*' }
$functionTargets = @{}
foreach ($r in $rows | Where-Object Kind -eq 'function') {
    $target = if ($r.English -eq '=') { $r.Name } else { $r.English }; $lower = $target.ToLowerInvariant()
    if ($functionTargets.ContainsKey($lower)) {
        # due funzioni che diventano uguali si scontrano se stanno nello stesso file o se una delle due e' codice di produzione (i test vedono i moduli)
        $a = $functionTargets[$lower]; $filesA = $definitionFiles[$a.ToLowerInvariant()]; $filesB = $definitionFiles[$r.Name.ToLowerInvariant()]
        $same = @($filesA | Where-Object { $filesB -contains $_ }).Count -gt 0
        $production = @($filesA + $filesB | Where-Object { -not (Test-IsTestFile $_) }).Count -gt 0
        if ($same -or $production) { $problems.Add("doppione fra funzioni: '$a' e '$($r.Name)' diventano '$target'") }
    }
    else { $functionTargets[$lower] = $r.Name }
}
foreach ($r in Get-Renamed 'function') {
    Test-Target "funzione $($r.Name)" $r.English $FunctionPattern
    if (Test-PowerShellCommand $r.English) { $problems.Add("la funzione '$($r.Name)' -> '$($r.English)' ha il nome di un comando di PowerShell esistente") }
}

# parametri e variabili: nomi riservati (le collisioni si controllano piu' sotto, livello per livello)
foreach ($r in Get-Renamed @('parameter', 'variable')) {
    Test-Target "$($r.Kind) $($r.Name)" $r.English $IdentifierPattern
    $lower = $r.English.ToLowerInvariant()
    if ($reserved.Automatic -contains $lower) { $problems.Add("nome riservato di PowerShell: $($r.Kind) '$($r.Name)' -> '$($r.English)' (variabile automatica o di preferenza)") }
    if ($r.Kind -eq 'parameter' -and $reserved.CommonParameters -contains $lower) { $problems.Add("nome riservato di PowerShell: parametro '$($r.Name)' -> '$($r.English)' (parametro comune)") }
}
# per ogni livello (funzione, blocco di Pester, file): due nomi della stessa catena che diventano uguali, o un nome che diventa uguale a uno che resta
$namesByScope = @{}   # id livello -> nomi usati direttamente in quel livello
$chainOf = @{}        # id livello -> id del livello padre
foreach ($o in $occurrences) {
    if ($o.Kind -ne 'variable' -or -not $o.Context) { continue }
    $chain = $o.Context.Split('>')
    $id = "$($o.File)|$($chain[0])"
    if (-not $namesByScope.ContainsKey($id)) { $namesByScope[$id] = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
    [void]$namesByScope[$id].Add($o.Name)
    if ($chain.Count -gt 1) { $chainOf[$id] = "$($o.File)|$($chain[1])" }
}
function Get-Target([string]$Name, [string]$File = '') { $r = $variableScoped["$File|$($Name.ToLowerInvariant())"]; if (-not $r) { $r = $variableRows[$Name.ToLowerInvariant()] }; if ($r -and $r.English -and $r.English -ne '=') { $r.English } else { $Name } }
$reportedCollisions = [Collections.Generic.HashSet[string]]::new()
foreach ($id in $namesByScope.Keys) {
    $visible = [Collections.Generic.List[string]]::new()
    for ($cursor = $id; $cursor; $cursor = $chainOf[$cursor]) { if ($namesByScope.ContainsKey($cursor)) { foreach ($n in $namesByScope[$cursor]) { $visible.Add($n) } } }
    $after = @{}
    foreach ($name in $namesByScope[$id]) { }
    $all = @($visible | Select-Object -Unique)
    foreach ($name in $all) {
        $lower = (Get-Target $name $id.Split('|')[0]).ToLowerInvariant()
        if ($after.ContainsKey($lower) -and $after[$lower] -ne $name) {
            $pair = (@($after[$lower], $name) | Sort-Object) -join ' / '
            if ($reportedCollisions.Add("$($id.Split('|')[0])|$pair")) { $problems.Add("collisione in $($id.Split('|')[0]): '$($after[$lower])' e '$name' diventano '$(Get-Target $name $id.Split('|')[0])'") }
        }
        else { $after[$lower] = $name }
    }
}
# chiavi: due chiavi dello stesso file che diventano uguali; chiavi JavaScript uguali in tutto il repo
# chiavi: due chiavi della stessa hashtable letterale che diventano uguali
$keyNamesByTable = @{}
foreach ($o in $occurrences) {
    if ($o.Kind -eq 'key' -and $o.Detail -eq 'hashtable-key') {
        $id = "$($o.File)|$($o.Context)"
        if (-not $keyNamesByTable.ContainsKey($id)) { $keyNamesByTable[$id] = [Collections.Generic.HashSet[string]]::new() }
        [void]$keyNamesByTable[$id].Add($o.Name)
    }
}
foreach ($id in $keyNamesByTable.Keys) {
    $file = $id.Split('|')[0]; $after = @{}
    foreach ($name in $keyNamesByTable[$id]) {
        $e = $keyRows["$file|$name"]; if (-not $e) { $e = $keyRows["|$name"] }
        $target = if ($e -and $e -ne '=') { $e } else { $name }
        if ($after.ContainsKey($target) -and $after[$target] -ne $name) { $problems.Add("collisione di chiavi in una hashtable di ${file}: '$($after[$target])' e '$name' diventano '$target'") } else { $after[$target] = $name }
    }
}
# identificatori JavaScript: il doppione conta solo dentro lo stesso file (ogni file ha il suo ambito); le proprieta' (.nome) appartengono a oggetti diversi e non si confrontano
$jsEnglish = @{}; foreach ($r in $rows | Where-Object Kind -eq 'js') { $jsEnglish[$r.Name] = $r.English }
$jsNamesByFile = @{}
foreach ($o in $occurrences | Where-Object { $_.Kind -eq 'js' -and $_.Detail -ne 'property' }) {
    if (-not $jsNamesByFile.ContainsKey($o.File)) { $jsNamesByFile[$o.File] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
    [void]$jsNamesByFile[$o.File].Add($o.Name)
}
foreach ($file in $jsNamesByFile.Keys | Sort-Object) {
    $jsAfter = @{}
    foreach ($name in $jsNamesByFile[$file] | Sort-Object) {
        $e = $jsEnglish[$name]; $target = if ($e -and $e -ne '=') { $e } else { $name }
        if ($jsAfter.ContainsKey($target) -and $jsAfter[$target] -ne $name) { $problems.Add("doppione fra identificatori JavaScript in ${file}: '$($jsAfter[$target])' e '$name' diventano '$target'") } else { $jsAfter[$target] = $name }
    }
}
foreach ($r in $rows | Where-Object Kind -eq 'js') {
    if ($r.English -ne '=') { Test-Target "js $($r.Name)" $r.English '^[A-Za-z_$][A-Za-z0-9_$]*$' }
    if ($r.English -ne '=' -and $script:JavaScriptReserved -contains $r.English) { $problems.Add("nome riservato di JavaScript: js '$($r.Name)' -> '$($r.English)'") }
}
# una chiave che il codice PowerShell scrive e il JavaScript legge deve cambiare allo stesso modo
$keyRowByName = [hashtable]::new([StringComparer]::Ordinal); foreach ($r in $rows | Where-Object { $_.Kind -eq 'key' -and -not $_.File }) { $keyRowByName[$r.Name] = $r }
foreach ($r in $rows | Where-Object { $_.Kind -eq 'js' }) {
    $k = $keyRowByName[$r.Name]
    # una scelta a mano (override) vale: e' un nome locale del JavaScript, non la proprieta' di un dato
    if ($k -and $k.English -ne $r.English -and $k.English -ne '=' -and $r.English -ne '=' -and $r.Flags -notmatch '(^|;)override(;|$)') { $problems.Add("la stessa parola cambia in modo diverso: chiave PowerShell '$($r.Name)' -> '$($k.English)', identificatore JavaScript -> '$($r.English)'") }
}

if ($problems.Count) {
    $problems | Select-Object -First 400 | ForEach-Object { Write-Host "  $_" }
    Write-Host "Problemi trovati: $($problems.Count). Non e' stato scritto niente."
    exit 1
}
if ($CheckOnly) { Write-Host "Dizionario controllato: $($rows.Count) righe, nessun problema."; exit 0 }

# ---- modifiche ----------------------------------------------------------------------------------------------------------------------
$wanted = if ($Kind) { $Kind } else { @('function', 'parameter', 'variable', 'key', 'js', 'json-key', 'string', 'embedded-key') }
$edits = @{}
foreach ($o in $occurrences) {
    if ($Path -and -not ($Path | Where-Object { $o.File -like $_ })) { continue }
    if ($StringDetail -and $o.Kind -eq 'flag' -and $o.Detail -notin $StringDetail) { continue }
    if ($StringBasis -and $o.Kind -eq 'flag' -and $o.Detail -ne 'embedded-json-key' -and $basisOfString["$($o.File)|$($o.Name)"] -notin $StringBasis) { continue }
    $detailKind = Get-KindOfOccurrence $o
    # un parametro e una variabile si rinominano insieme: sono lo stesso nome
    $family = if ($detailKind -in 'parameter', 'variable') { @('parameter', 'variable') } else { @($detailKind) }
    if (-not ($wanted | Where-Object { $_ -in $family })) { continue }
    $new = Get-NewText $o
    if ($null -eq $new -or $new -ceq $o.Name) { continue }
    if (-not $edits.ContainsKey($o.File)) { $edits[$o.File] = [Collections.Generic.List[object]]::new() }
    $edits[$o.File].Add([pscustomobject]@{ Start = $o.Start; Length = $o.Length; Old = $o.Name; New = $new; Kind = $detailKind })
}

$total = 0; $filesChanged = 0
foreach ($file in $edits.Keys | Sort-Object) {
    $list = @($edits[$file] | Sort-Object Start -Unique -Descending)
    $fullPath = Get-FullPath $file
    $source = Read-SourceFile $fullPath
    $text = $source.Text
    $last = [int]::MaxValue
    foreach ($e in $list) {
        if ($e.Start + $e.Length -gt $last) { throw "Modifiche sovrapposte in $file alla posizione $($e.Start)." }
        $existing = $text.Substring($e.Start, $e.Length)
        if ($existing -cne $e.Old -and -not ($existing -ieq $e.Old)) { throw "Il testo in $file alla posizione $($e.Start) e' '$existing', non '$($e.Old)': il file e' cambiato dopo la scansione?" }
        $text = $text.Substring(0, $e.Start) + $e.New + $text.Substring($e.Start + $e.Length)
        $last = $e.Start
    }
    $total += $list.Count; $filesChanged++
    if ($Apply) { Write-SourceFile $fullPath $text $source.HasBom }
}
$verb = if ($Apply) { 'Applicate' } else { 'Da applicare (senza -Apply non si scrive)' }
Write-Host "${verb}: $total modifiche in $filesChanged file."
