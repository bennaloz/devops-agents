Set-StrictMode -Version Latest

# Il parser di PowerShell e un tokenizer per il JavaScript dell'ufficio: danno le posizioni esatte (offset e lunghezza) di ogni nome.
# Lo usano sia Export-Identifiers.ps1 (conta e elenca) sia Invoke-Rename.ps1 (sostituisce): cosa e' un nome sta qui, in un posto solo.

# Variabili automatiche e di preferenza: non si estraggono e non possono essere il nome inglese di niente.
$script:AutomaticVariables = @(
    '_', 'args', 'input', 'this', 'true', 'false', 'null', 'error', 'event', 'eventargs', 'eventsubscriber', 'sender', 'foreach', 'switch',
    'host', 'home', 'pid', 'pwd', 'profile', 'matches', 'lastexitcode', 'myinvocation', 'psboundparameters', 'pscmdlet', 'psitem',
    'psscriptroot', 'pscommandpath', 'psversiontable', 'pshome', 'psculture', 'psuiculture', 'psedition', 'pssenderinfo', 'psdebugcontext',
    'executioncontext', 'stacktrace', 'shellid', 'nestedpromptlevel', 'consolefilename', 'islinux', 'ismacos', 'iswindows', 'iscoreclr',
    'ofs', 'psemailserver', 'psdefaultparametervalues', 'pssessionapplicationname', 'pssessionconfigurationname', 'psmodulesroot',
    'erroractionpreference', 'warningpreference', 'verbosepreference', 'debugpreference', 'informationpreference', 'progresspreference',
    'confirmpreference', 'whatifpreference', 'errorview', 'formatenumerationlimit', 'maximumhistorycount', 'psnativecommandargumentpassing',
    'psnativecommanduseerroractionpreference', 'psstylereader', 'psreadlineoptions', 'env', 'wherecount', 'psmoduleautoloadingpreference',
    'outputencoding', 'progresspreference', 'psdefaultparametervalues'
)

# Parametri comuni: un parametro non puo' prendere il loro nome (PowerShell li riserva a se' stesso).
$script:CommonParameters = @(
    'verbose', 'debug', 'erroraction', 'warningaction', 'informationaction', 'errorvariable', 'warningvariable', 'informationvariable',
    'outvariable', 'outbuffer', 'pipelinevariable', 'whatif', 'confirm', 'progressaction', 'proceedaction'
)

function Get-ReservedNames {
    [pscustomobject]@{ Automatic = $script:AutomaticVariables; CommonParameters = $script:CommonParameters }
}

function Test-AutomaticVariable([string]$Name) { $script:AutomaticVariables -contains $Name.ToLowerInvariant() }

# Comandi i cui argomenti stringa sono nomi di funzione (non testo): Pester e i comandi che nominano comandi.
$script:CommandNamingCommands = @('Mock', 'Should', 'Assert-MockCalled', 'Assert-VerifiableMock', 'Export-ModuleMember', 'Get-Command', 'InModuleScope')

# Comandi dei test e di output il cui argomento stringa e' testo per una persona: non si segnalano.
$script:TextCommands = @('Describe', 'Context', 'It', 'Write-Host', 'Write-Output', 'Write-Warning', 'Write-Error', 'Write-Verbose', 'Write-Information', 'throw', 'Should', 'Format-Tabella', 'Format-Cella')
# Fra questi, quelli il cui argomento stringa e' sempre testo o una classe CSS della pagina, mai un nome: titoli di colonna, classi delle celle.
$script:PageTextCommands = @('Format-Tabella', 'Format-Cella')

# Comandi che leggono o scrivono un campo per nome: l'argomento stringa e' il nome di una chiave (Get-Campo $o 'nome', Set-Impostazione -Nome 'nome').
$script:FieldCommands = @('Get-Campo', 'Set-Impostazione')
# Comandi i cui argomenti (anche barewords) nominano proprieta' degli oggetti: Sort-Object Nome, Select-Object -ExpandProperty nome.
$script:PropertyCommands = @('Select-Object', 'Sort-Object', 'Group-Object', 'Format-Table', 'Format-List', 'Measure-Object', 'Where-Object', 'ForEach-Object', 'ConvertTo-Csv', 'Export-Csv', 'Compare-Object')

$script:IdentifierPattern = '^[A-Za-z_][A-Za-z0-9_]*$'

function Read-SourceFile([string]$Path) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [Text.UTF8Encoding]::new($false).GetString($bytes, $(if ($hasBom) { 3 } else { 0 }), $bytes.Length - $(if ($hasBom) { 3 } else { 0 }))
    [pscustomobject]@{ Text = $text; HasBom = $hasBom }
}

function Write-SourceFile([string]$Path, [string]$Text, [bool]$HasBom) {
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($HasBom))
}


# Gli identificatori di stato sono le chiavi di config/stati.json: nel codice stanno anche come valori (stringhe), quindi la scansione li cerca per nome
$script:StateIdCache = @{}
function Get-StateIds([string]$File, [string]$RelativeName) {
    $root = $File.Substring(0, $File.Length - $RelativeName.Length).TrimEnd([char[]]@([char]92, [char]47))
    if (-not $script:StateIdCache.ContainsKey($root)) {
        $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $path = Join-Path $root 'config/stati.json'
        if (Test-Path -LiteralPath $path) { foreach ($m in [regex]::Matches((Get-Content -LiteralPath $path -Raw), '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"\s*:')) { [void]$set.Add($m.Groups['k'].Value) } }
        $script:StateIdCache[$root] = $set
    }
    , $script:StateIdCache[$root]
}

function New-Occurrence([string]$File, [string]$Kind, [string]$Name, [int]$Start, [int]$Length, [string]$Detail, [string]$Context = '') {
    [pscustomobject]@{ File = $File; Kind = $Kind; Name = $Name; Start = $Start; Length = $Length; Detail = $Detail; Context = $Context }
}

# Parte "nome" di un'estensione che puo' avere prefisso di scope o sigil: `$script:x`, `@x`, `${x}`.
function Get-VariableNameSpan($Ast) {
    $name = $Ast.VariablePath.UserPath
    $prefix = ''
    if ($name -match '^(?<scope>[A-Za-z]+):(?<rest>.+)$') { $prefix = $Matches.scope; $name = $Matches.rest }
    $text = $Ast.Extent.Text
    $index = $text.LastIndexOf($name, [StringComparison]::OrdinalIgnoreCase)
    [pscustomobject]@{ Name = $name; Scope = $prefix; Start = $Ast.Extent.StartOffset + $index; Length = $name.Length }
}

function Get-StringSpan($Ast) {
    # Posizione del contenuto di una stringa costante senza virgolette; $null se ha escape o e' un here-string.
    $text = $Ast.Extent.Text
    switch ($Ast.StringConstantType) {
        'BareWord' { return [pscustomobject]@{ Start = $Ast.Extent.StartOffset; Length = $text.Length } }
        { $_ -in 'SingleQuoted', 'DoubleQuoted' } {
            if ($text.Length -ne $Ast.Value.Length + 2) { return $null }
            return [pscustomobject]@{ Start = $Ast.Extent.StartOffset + 1; Length = $Ast.Value.Length }
        }
        default { return $null }
    }
}

function Get-EnclosingScopeKey($Ast) {
    for ($p = $Ast.Parent; $null -ne $p; $p = $p.Parent) { if ($p -is [Management.Automation.Language.FunctionDefinitionAst]) { return $p.Name } }
    '<file>'
}

# I livelli in cui i nomi di variabile restano separati: una funzione, o il blocco di Describe/Context/It/BeforeAll/... di Pester.
# La catena va dal livello piu' interno al file; due nomi si scontrano solo se stanno nella stessa catena.
$script:ScopeCommands = @('Describe', 'Context', 'It', 'BeforeAll', 'BeforeEach', 'AfterAll', 'AfterEach')
function Get-ScopeChain($Ast) {
    $ids = [Collections.Generic.List[string]]::new()
    for ($p = $Ast.Parent; $null -ne $p; $p = $p.Parent) {
        if ($p -is [Management.Automation.Language.FunctionDefinitionAst]) { $ids.Add("fn$($p.Extent.StartOffset)") }
        elseif ($p -is [Management.Automation.Language.ScriptBlockExpressionAst] -and $p.Parent -is [Management.Automation.Language.CommandAst] -and (Get-CommandName $p.Parent) -in $script:ScopeCommands) { $ids.Add("blk$($p.Extent.StartOffset)") }
    }
    $ids.Add('file')
    $ids -join '>'
}

function Get-HashtableEntry($Node) {
    # La tabella e il nome della chiave di cui la stringa e' il valore (`@{ Nome = 'x' }`); $null se la stringa non e' il valore di una voce.
    $p = $Node.Parent
    while ($p -is [Management.Automation.Language.CommandExpressionAst] -or $p -is [Management.Automation.Language.PipelineAst]) { $p = $p.Parent }
    if ($p -isnot [Management.Automation.Language.HashtableAst]) { return $null }
    foreach ($pair in $p.KeyValuePairs) {
        if ($pair.Item2.Extent.StartOffset -le $Node.Extent.StartOffset -and $pair.Item2.Extent.EndOffset -ge $Node.Extent.EndOffset -and $pair.Item1 -is [Management.Automation.Language.StringConstantExpressionAst]) {
            return [pscustomobject]@{ Table = $p; Key = $pair.Item1.Value; Keys = @($p.KeyValuePairs | ForEach-Object { if ($_.Item1 -is [Management.Automation.Language.StringConstantExpressionAst]) { $_.Item1.Value } }) }
        }
    }
    $null
}

function Test-ReasonValue($Node, $Command) {
    # Posizione sintattica del motivo: il valore della chiave Motivo di una tabella, l'argomento di -Motivo, il secondo argomento posizionale di New-Lancia
    $p = $Node.Parent
    while ($p -is [Management.Automation.Language.CommandExpressionAst] -or $p -is [Management.Automation.Language.PipelineAst] -or $p -is [Management.Automation.Language.ParenExpressionAst]) { $p = $p.Parent }
    if ($p -is [Management.Automation.Language.HashtableAst]) {
        foreach ($pair in $p.KeyValuePairs) {
            if ($pair.Item2.Extent.StartOffset -le $Node.Extent.StartOffset -and $pair.Item2.Extent.EndOffset -ge $Node.Extent.EndOffset -and
                $pair.Item1 -is [Management.Automation.Language.StringConstantExpressionAst] -and $pair.Item1.Value -in 'Motivo', 'Situazione') { return $true }
        }
        return $false
    }
    if ($null -eq $Command) { return $false }
    $at = [array]::IndexOf(@($Command.CommandElements), $Node)
    if ($at -gt 0 -and $Command.CommandElements[$at - 1] -is [Management.Automation.Language.CommandParameterAst] -and $Command.CommandElements[$at - 1].ParameterName -eq 'Motivo') { return $true }
    if ($at -eq 2 -and (Get-CommandName $Command) -eq 'New-Lancia') { return $true }
    # l'attesa su un motivo ($az[0].Motivo | Should -Be 'pronto') confronta un motivo
    if ((Get-CommandName $Command) -eq 'Should' -and $Command.Parent -is [Management.Automation.Language.PipelineAst]) {
        $elements = @($Command.Parent.PipelineElements)
        $i = [array]::IndexOf($elements, $Command)
        if ($i -gt 0 -and $elements[$i - 1].Extent.Text -match '\.(Motivo|Situazione)\s*$') { return $true }
    }
    $false
}

function Test-FieldArgument($Command, $Node) {
    # L'argomento che nomina il campo: -Nome, o il posizionale che gli corrisponde (Get-Campo $o 'nome', Set-Impostazione 'nome' $v)
    $position = if ((Get-CommandName $Command) -eq 'Set-Impostazione') { 1 } else { 2 }
    $elements = @($Command.CommandElements)
    $n = 0
    for ($i = 1; $i -lt $elements.Count; $i++) {
        if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst]) {
            if ($null -eq $elements[$i].Argument -and $i + 1 -lt $elements.Count) { $i++; if ($elements[$i] -eq $Node) { return $elements[$i - 1].ParameterName -eq 'Nome' } }
            continue
        }
        $n++
        if ($elements[$i] -eq $Node) { return $n -eq $position }
    }
    $false
}

function Test-PageText($Node) {
    # La stringa e' un argomento (anche dentro @(...)) di un comando che scrive testo della pagina
    for ($p = $Node.Parent; $null -ne $p; $p = $p.Parent) {
        if ($p -is [Management.Automation.Language.CommandAst]) { return (Get-CommandName $p) -in $script:PageTextCommands }
        if ($p -isnot [Management.Automation.Language.ArrayLiteralAst] -and $p -isnot [Management.Automation.Language.ArrayExpressionAst] -and $p -isnot [Management.Automation.Language.StatementBlockAst] -and
            $p -isnot [Management.Automation.Language.PipelineAst] -and $p -isnot [Management.Automation.Language.CommandExpressionAst] -and $p -isnot [Management.Automation.Language.ParenExpressionAst]) { return $false }
    }
    $false
}

function Test-KeyListAssertion($Node) {
    # La stringa e' un argomento (anche in @(...) | Sort-Object) di Should, e quello che Should controlla e' l'elenco dei nomi di un oggetto
    for ($p = $Node.Parent; $null -ne $p; $p = $p.Parent) {
        if ($p -is [Management.Automation.Language.CommandAst]) {
            if ((Get-CommandName $p) -ne 'Should' -or $p.Parent -isnot [Management.Automation.Language.PipelineAst]) { return $false }
            $elements = @($p.Parent.PipelineElements)
            $at = [array]::IndexOf($elements, $p)
            return $at -gt 0 -and $elements[$at - 1].Extent.Text -match '\.Keys\b|\.PSObject\.Properties\.Name\b'
        }
        if ($p -isnot [Management.Automation.Language.ArrayLiteralAst] -and $p -isnot [Management.Automation.Language.ArrayExpressionAst] -and $p -isnot [Management.Automation.Language.StatementBlockAst] -and
            $p -isnot [Management.Automation.Language.PipelineAst] -and $p -isnot [Management.Automation.Language.CommandExpressionAst] -and $p -isnot [Management.Automation.Language.ParenExpressionAst]) { return $false }
    }
    $false
}

function Get-CommandOfArgument($Ast) {
    # Il CommandAst di cui l'espressione e' argomento, salendo attraverso array e parentesi.
    $p = $Ast.Parent
    while ($p -is [Management.Automation.Language.ArrayLiteralAst] -or $p -is [Management.Automation.Language.ParenExpressionAst] -or $p -is [Management.Automation.Language.PipelineAst]) {
        if ($p -is [Management.Automation.Language.PipelineAst]) { break }
        $p = $p.Parent
    }
    if ($p -is [Management.Automation.Language.CommandAst]) { $p } else { $null }
}

function Get-CommandName($CommandAst) {
    if ($null -eq $CommandAst -or $CommandAst.CommandElements.Count -eq 0) { return $null }
    $first = $CommandAst.CommandElements[0]
    # `script:Nome` e' una chiamata a Nome: il prefisso di ambito non fa parte del nome
    if ($first -is [Management.Automation.Language.StringConstantExpressionAst]) { $first.Value -replace '^(?:script|global|local|private):', '' } else { $null }
}

<#
.SYNOPSIS
    Prima passata: funzioni definite (con i loro parametri) e nomi di chiave di tutti i file PowerShell.
#>
function Get-RepoDefinitions([string[]]$Files) {
    $functions = @{}
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $fieldArguments = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    # i parametri di uno script (src/Vista.ps1 -Apri): chi lo lancia li scrive come -Nome, anche in una stringa
    $scriptParameters = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $Files) {
        $source = Read-SourceFile $file
        $ast = [Management.Automation.Language.Parser]::ParseInput($source.Text, [ref]$null, [ref]$null)
        if ($file -like '*.ps1' -and $ast.ParamBlock) { foreach ($p in $ast.ParamBlock.Parameters) { [void]$scriptParameters.Add($p.Name.VariablePath.UserPath) } }
        foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
            $name = if ($node.Name -match '^[A-Za-z]+:(.+)$') { $Matches[1] } else { $node.Name }
            $parameters = @()
            if ($node.Parameters) { foreach ($p in $node.Parameters) { $parameters += $p.Name.VariablePath.UserPath } }
            if ($node.Body.ParamBlock) { foreach ($p in $node.Body.ParamBlock.Parameters) { $parameters += $p.Name.VariablePath.UserPath } }
            $lower = $name.ToLowerInvariant()
            if ($functions.ContainsKey($lower)) { $parameters = @($functions[$lower].Parameters) + $parameters }
            $functions[$lower] = [pscustomobject]@{ Name = $name; File = $file; Parameters = @($parameters | Select-Object -Unique) }
        }
        foreach ($pair in @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.HashtableAst] }, $true) | ForEach-Object { $_.KeyValuePairs } | ForEach-Object { $_ })) {
            if ($pair.Item1 -is [Management.Automation.Language.StringConstantExpressionAst] -and $pair.Item1.Value -match $script:IdentifierPattern) { [void]$keys.Add($pair.Item1.Value) }
        }
        foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.MemberExpressionAst] -and $n -isnot [Management.Automation.Language.InvokeMemberExpressionAst] -and -not $n.Static }, $true)) {
            if ($node.Member -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -match $script:IdentifierPattern) { [void]$keys.Add($node.Member.Value) }
        }
        foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and (Get-CommandName $n) -in $script:FieldCommands }, $true)) {
            foreach ($e in $node.CommandElements | Select-Object -Skip 1) {
                if ($e -is [Management.Automation.Language.StringConstantExpressionAst] -and $e.StringConstantType -ne 'BareWord' -and $e.Value -match $script:IdentifierPattern -and (Test-FieldArgument $node $e)) { [void]$fieldArguments.Add($e.Value) }
            }
        }
        # $tabella['nome'] e $tabella.Contains('nome'): il nome e' una chiave anche quando in quel punto e' scritto una volta sola
        foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.IndexExpressionAst] }, $true)) {
            if ($node.Index -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Index.Value -match $script:IdentifierPattern) { [void]$keys.Add($node.Index.Value) }
        }
    }
    # le chiavi dei file config/*.json sono chiavi anche quando il codice le nomina solo in una stringa (un elenco di chiavi da controllare)
    if ($Files.Count -gt 0) {
        $dir = Split-Path -Parent $Files[0]
        while ($dir -and -not (Test-Path -LiteralPath (Join-Path $dir 'config/stati.json'))) { $dir = Split-Path -Parent $dir }
        if ($dir) {
            foreach ($json in Get-ChildItem -LiteralPath (Join-Path $dir 'config') -Filter '*.json' | Where-Object Name -ne 'requisiti.json') {
                foreach ($m in [regex]::Matches((Get-Content -LiteralPath $json.FullName -Raw), '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"\s*:')) { [void]$keys.Add($m.Groups['k'].Value) }
            }
        }
    }
    # una chiave che il codice nomina solo come argomento di un comando che legge o scrive un campo (impostazioni.json: aggiornamentoAutomatico) e' una chiave come le altre
    $fieldOnly = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($k in $fieldArguments) { if (-not $keys.Contains($k)) { [void]$fieldOnly.Add($k); [void]$keys.Add($k) } }
    [pscustomobject]@{ Functions = $functions; Keys = $keys; FieldOnlyKeys = $fieldOnly; ScriptParameters = $scriptParameters }
}

<#
.SYNOPSIS
    Tutte le occorrenze rinominabili di un file PowerShell, con la posizione esatta.
.DESCRIPTION
    Kind: function, variable, parameter, key, flag. Per le stringhe che potrebbero essere nomi (ma che non si toccano da sole)
    si emette un flag; un flag si risolve con una riga `string` del dizionario.
#>
function Get-PowerShellOccurrences([string]$File, [string]$RelativeName, $Definitions) {
    $source = Read-SourceFile $File
    $ast = [Management.Automation.Language.Parser]::ParseInput($source.Text, [ref]$null, [ref]$null)
    $out = [Collections.Generic.List[object]]::new()
    $handledStrings = [Collections.Generic.HashSet[int]]::new()
    $functionTable = $Definitions.Functions
    $keyNames = $Definitions.Keys
    $parameterNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $functionTable.Values) { foreach ($p in $f.Parameters) { [void]$parameterNames.Add($p) } }
    if ($Definitions.ScriptParameters) { foreach ($p in $Definitions.ScriptParameters) { [void]$parameterNames.Add($p) } }

    # variabili splattate per scope: i nomi che dichiarano nelle hashtable sono parametri
    $splatted = @{}
    foreach ($v in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] -and $n.Splatted }, $true)) {
        $splatted["$(Get-EnclosingScopeKey $v)|$($v.VariablePath.UserPath.ToLowerInvariant())"] = $true
    }

    foreach ($node in $ast.FindAll({ $true }, $true)) {
        switch ($node.GetType().Name) {
            'FunctionDefinitionAst' {
                if ($node.Name -match '^[A-Za-z]+:') { $name = $node.Name.Substring($node.Name.IndexOf(':') + 1) } else { $name = $node.Name }
                $m = [regex]::Match($node.Extent.Text, '^(?:function|filter|workflow)\s+(?:[A-Za-z]+:)?', 'IgnoreCase')
                $out.Add((New-Occurrence $RelativeName 'function' $name ($node.Extent.StartOffset + $m.Length) $name.Length 'definition'))
            }
            'CommandAst' {
                $first = $node.CommandElements[0]
                $commandName = Get-CommandName $node
                if ($first -is [Management.Automation.Language.StringConstantExpressionAst] -and $first.StringConstantType -eq 'BareWord') {
                    $span = Get-StringSpan $first
                    $bare = $first.Value
                    if ($bare -match '^(?<module>[^\\]+)\\(?<fn>.+)$') { $bare = $Matches.fn; $span = [pscustomobject]@{ Start = $first.Extent.StartOffset + $Matches.module.Length + 1; Length = $bare.Length } }
                    elseif ($bare -match '^(?<scope>(?:script|global|local|private):)(?<fn>.+)$') { $bare = $Matches.fn; $span = [pscustomobject]@{ Start = $first.Extent.StartOffset + $Matches.scope.Length; Length = $bare.Length } }
                    $out.Add((New-Occurrence $RelativeName 'function' $bare $span.Start $bare.Length 'call'))
                    [void]$handledStrings.Add($first.Extent.StartOffset)
                }
                elseif ($node.InvocationOperator -ne 'Unknown' -and $first -isnot [Management.Automation.Language.StringConstantExpressionAst]) {
                    $out.Add((New-Occurrence $RelativeName 'flag' $first.Extent.Text $first.Extent.StartOffset $first.Extent.Text.Length 'dynamic-call-info' $node.Extent.Text.Split("`n")[0]))
                }
                elseif ($node.InvocationOperator -ne 'Unknown' -and $first.StringConstantType -ne 'BareWord') {
                    $span = Get-StringSpan $first
                    if ($span -and $functionTable.ContainsKey($first.Value.ToLowerInvariant())) {
                        $out.Add((New-Occurrence $RelativeName 'function' $first.Value $span.Start $span.Length 'quoted-call'))
                        [void]$handledStrings.Add($first.Extent.StartOffset)
                    }
                    else { $out.Add((New-Occurrence $RelativeName 'flag' $first.Value $first.Extent.StartOffset $first.Extent.Text.Length 'quoted-call-info' $node.Extent.Text.Split("`n")[0])) }
                }
                $targetFunction = if ($commandName) { $functionTable[$commandName.ToLowerInvariant()] } else { $null }
                foreach ($element in $node.CommandElements) {
                    if ($element -isnot [Management.Automation.Language.CommandParameterAst]) { continue }
                    $parameterName = $element.ParameterName
                    $out.Add((New-Occurrence $RelativeName 'parameter' $parameterName ($element.Extent.StartOffset + 1) $parameterName.Length 'named-argument' $commandName))
                    if ($targetFunction -and $null -eq ($targetFunction.Parameters | Where-Object { $_ -eq $parameterName })) {
                        $out.Add((New-Occurrence $RelativeName 'flag' $parameterName ($element.Extent.StartOffset + 1) $parameterName.Length 'abbreviated-or-alias-parameter' $commandName))
                    }
                }
                # Add-Member: il nome della proprieta (-NotePropertyName, -Name, o il primo argomento posizionale) e una chiave
                if ($commandName -eq 'Add-Member') {
                    $elements = @($node.CommandElements)
                    $nameElement = $null
                    for ($i = 1; $i -lt $elements.Count -and -not $nameElement; $i++) {
                        $e = $elements[$i]
                        if ($e -is [Management.Automation.Language.CommandParameterAst] -and $e.ParameterName -in 'NotePropertyName', 'Name') {
                            if ($e.Argument) { $nameElement = $e.Argument } elseif ($i + 1 -lt $elements.Count) { $nameElement = $elements[$i + 1] }
                            break
                        }
                    }
                    if (-not $nameElement -and -not ($elements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -in 'NotePropertyName', 'Name', 'MemberType' })) {
                        for ($i = 1; $i -lt $elements.Count; $i++) {
                            $e = $elements[$i]
                            if ($e -is [Management.Automation.Language.CommandParameterAst]) {
                                if (-not $e.Argument -and $e.ParameterName -in 'InputObject', 'NotePropertyValue', 'Value', 'TypeName', 'SecondValue') { $i++ }
                                continue
                            }
                            # il primo argomento posizionale puo' essere il tipo di membro (ScriptMethod Nome {...}): il nome e' il successivo
                            if ($e -is [Management.Automation.Language.StringConstantExpressionAst] -and $e.Value -in 'ScriptMethod', 'NoteProperty', 'ScriptProperty', 'AliasProperty', 'CodeMethod', 'CodeProperty', 'Property', 'Method', 'ParameterizedProperty', 'PropertySet', 'MemberSet') { continue }
                            $nameElement = $e; break
                        }
                    }
                    if ($nameElement -is [Management.Automation.Language.StringConstantExpressionAst] -and $nameElement.Value -match $script:IdentifierPattern) {
                        $addSpan = Get-StringSpan $nameElement
                        if ($addSpan) { $out.Add((New-Occurrence $RelativeName 'key' $nameElement.Value $addSpan.Start $addSpan.Length 'add-member-name')); [void]$handledStrings.Add($nameElement.Extent.StartOffset) }
                    }
                }
            }
            'VariableExpressionAst' {
                # $env:X, $function:X e simili sono unita' di PowerShell, non variabili nostre
                if ($node.VariablePath.IsDriveQualified) { continue }
                $span = Get-VariableNameSpan $node
                if (Test-AutomaticVariable $span.Name) { continue }
                $isDeclaration = $node.Parent -is [Management.Automation.Language.ParameterAst] -and [object]::ReferenceEquals($node.Parent.Name, $node)
                $occurrence = New-Occurrence $RelativeName 'variable' $span.Name $span.Start $span.Length $(if ($isDeclaration) { 'parameter-declaration' } else { 'use' }) (Get-ScopeChain $node)
                $out.Add($occurrence)
            }
            'HashtableAst' {
                $scopeKey = Get-EnclosingScopeKey $node
                $assigned = $null
                # `$p = @{ ... }`: l'albero ha CommandExpression (e a volte Pipeline) fra l'assegnazione e la hashtable
                $up = $node.Parent
                while ($up -is [Management.Automation.Language.CommandExpressionAst] -or $up -is [Management.Automation.Language.PipelineAst]) { $up = $up.Parent }
                if ($up -is [Management.Automation.Language.AssignmentStatementAst] -and $up.Left -is [Management.Automation.Language.VariableExpressionAst]) { $assigned = $up.Left.VariablePath.UserPath.ToLowerInvariant() }
                $isSplat = $assigned -and $splatted.ContainsKey("$scopeKey|$assigned")
                # le chiavi di -TestCases / -ForEach diventano variabili nel blocco del test
                $isTestCase = $false
                for ($up = $node.Parent; $null -ne $up -and -not $isTestCase; $up = $up.Parent) {
                    # una tabella dentro il corpo del test (un blocco di script) non e' un caso di test
                    if ($up -is [Management.Automation.Language.ScriptBlockAst]) { break }
                    if ($up -is [Management.Automation.Language.CommandAst]) {
                        foreach ($el in $up.CommandElements) { if ($el -is [Management.Automation.Language.CommandParameterAst] -and $el.ParameterName -in 'TestCases', 'ForEach') { $isTestCase = $true } }
                        break
                    }
                }
                foreach ($pair in $node.KeyValuePairs) {
                    $k = $pair.Item1
                    if ($k -isnot [Management.Automation.Language.StringConstantExpressionAst]) { continue }
                    $span = Get-StringSpan $k
                    if ($null -eq $span -or $k.Value -notmatch $script:IdentifierPattern) { continue }
                    # una chiave tra apici e' un dato (l'identificativo di un problema, un ramo), non il nome di un campo: resta com'e'
                    if ($k.StringConstantType -ne 'BareWord' -and -not $isSplat -and -not $isTestCase) { [void]$handledStrings.Add($k.Extent.StartOffset); continue }
                    $kind = if ($isSplat) { 'parameter' } elseif ($isTestCase) { 'variable' } else { 'key' }
                    $detail = if ($isSplat) { 'splat-key' } elseif ($isTestCase) { 'test-case-key' } else { 'hashtable-key' }
                    $out.Add((New-Occurrence $RelativeName $kind $k.Value $span.Start $span.Length $detail "ht$($node.Extent.StartOffset)"))
                    [void]$handledStrings.Add($k.Extent.StartOffset)
                }
            }
            'MemberExpressionAst' {
                if ($node.Static) { continue }
                $m = $node.Member
                if ($m -is [Management.Automation.Language.StringConstantExpressionAst] -and $m.Value -match $script:IdentifierPattern) {
                    $span = Get-StringSpan $m
                    if ($null -eq $span) { continue }
                    $detail = 'member-access'
                    if ($node -is [Management.Automation.Language.InvokeMemberExpressionAst]) {
                        $detail = 'method-call'
                        # $PSBoundParameters.ContainsKey('Nome'), .Remove('Nome'): l'argomento e' il nome di un parametro
                        if ($node.Expression -is [Management.Automation.Language.VariableExpressionAst] -and $node.Expression.VariablePath.UserPath -eq 'PSBoundParameters') {
                            foreach ($argument in $node.Arguments) {
                                if ($argument -is [Management.Automation.Language.StringConstantExpressionAst] -and $argument.Value -match $script:IdentifierPattern) {
                                    $argSpan = Get-StringSpan $argument
                                    if ($argSpan) { $out.Add((New-Occurrence $RelativeName 'parameter' $argument.Value $argSpan.Start $argSpan.Length 'bound-parameters-string')); [void]$handledStrings.Add($argument.Extent.StartOffset) }
                                }
                            }
                        }
                        continue
                    }
                    # $parametri.Errore = ... su una tabella poi splattata (@parametri): il nome e' quello di un parametro, come le chiavi della tabella
                    $kind = 'key'
                    if ($node.Expression -is [Management.Automation.Language.VariableExpressionAst] -and
                        $splatted.ContainsKey("$(Get-EnclosingScopeKey $node)|$($node.Expression.VariablePath.UserPath.ToLowerInvariant())")) { $kind = 'parameter'; $detail = 'splat-member' }
                    $out.Add((New-Occurrence $RelativeName $kind $m.Value $span.Start $span.Length $detail))
                    [void]$handledStrings.Add($m.Extent.StartOffset)
                }
            }
            'InvokeMemberExpressionAst' {
                # $tabella.Contains('nome'), .ContainsKey('nome'), .Remove('nome'): l'argomento nomina un campo della tabella (posizione sintattica = chiave); $PSBoundParameters e' un'altra cosa (parametri)
                if (-not $node.Static -and $node.Member -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -in 'Contains', 'ContainsKey', 'Remove' -and
                    -not ($node.Expression -is [Management.Automation.Language.VariableExpressionAst] -and $node.Expression.VariablePath.UserPath -eq 'PSBoundParameters')) {
                    foreach ($argument in $node.Arguments) {
                        if ($argument -is [Management.Automation.Language.StringConstantExpressionAst] -and $argument.Value -match $script:IdentifierPattern) {
                            $argSpan = Get-StringSpan $argument
                            if ($argSpan) { $out.Add((New-Occurrence $RelativeName 'key' $argument.Value $argSpan.Start $argSpan.Length 'method-key')); [void]$handledStrings.Add($argument.Extent.StartOffset) }
                        }
                    }
                }
            }
            'IndexExpressionAst' {
                $index = $node.Index
                if ($index -is [Management.Automation.Language.StringConstantExpressionAst] -and $index.Value -match $script:IdentifierPattern) {
                    $span = Get-StringSpan $index
                    if ($null -eq $span) { continue }
                    # $Matches['nome'] e .Groups['nome']: il nome di un gruppo dell'espressione regolare, scritto nel testo del pattern; resta
                    if (($node.Target -is [Management.Automation.Language.VariableExpressionAst] -and $node.Target.VariablePath.UserPath -eq 'Matches') -or
                        ($node.Target -is [Management.Automation.Language.MemberExpressionAst] -and $node.Target.Member.Extent.Text -eq 'Groups')) { [void]$handledStrings.Add($index.Extent.StartOffset); continue }
                    $isBound = $node.Target -is [Management.Automation.Language.VariableExpressionAst] -and $node.Target.VariablePath.UserPath -eq 'PSBoundParameters'
                    $out.Add((New-Occurrence $RelativeName $(if ($isBound) { 'parameter' } else { 'key' }) $index.Value $span.Start $span.Length $(if ($isBound) { 'bound-parameters-string' } else { 'index-key' })))
                    [void]$handledStrings.Add($index.Extent.StartOffset)
                }
            }
        }
    }

    $stateIds = Get-StateIds $File $RelativeName
    $stateIdPattern = if ($stateIds.Count -gt 0) { '(?<![A-Za-z0-9_])(?:' + (($stateIds | Sort-Object { -$_.Length }) -join '|') + ')(?![A-Za-z0-9_])' } else { '(?!)' }
    # le stringhe che sono nomi di funzione, di parametro o di chiave: nei comandi che nominano comandi sono riferimenti, altrove si segnalano
    foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
        if ($handledStrings.Contains($node.Extent.StartOffset)) { continue }
        $value = $node.Value
        if ($node.StringConstantType -notin 'BareWord', 'SingleQuoted', 'DoubleQuoted') { continue }
        $span = Get-StringSpan $node
        if ($null -eq $span) { continue }
        # una riga di codice scritta in una stringa ('$x = Get-Nome $y', cercata nel sorgente da un test): i suoi nomi seguono il dizionario
        if ($node.StringConstantType -eq 'SingleQuoted' -and $value -match '\$[A-Za-z]') {
            $tokens = $null; $errors = $null
            [void][Management.Automation.Language.Parser]::ParseInput($value, [ref]$tokens, [ref]$errors)
            $calls = @($tokens | Where-Object { ($_.TokenFlags -band [Management.Automation.Language.TokenFlags]::CommandName) -and $_.Text.Contains('-') -and $functionTable.ContainsKey($_.Text.ToLowerInvariant()) })
            if ($errors.Count -eq 0 -and $calls.Count -gt 0) {
                foreach ($t in $tokens) {
                    if ($t -in $calls) { $out.Add((New-Occurrence $RelativeName 'function' $t.Text ($span.Start + $t.Extent.StartOffset) $t.Text.Length 'code-in-string' '')) }
                    elseif ($t -is [Management.Automation.Language.VariableToken] -and -not (Test-AutomaticVariable $t.Name) -and $t.Name -match $script:IdentifierPattern) {
                        $kind = if ($parameterNames.Contains($t.Name)) { 'parameter' } else { 'variable' }
                        $out.Add((New-Occurrence $RelativeName $kind $t.Name ($span.Start + $t.Extent.StartOffset + 1) $t.Name.Length 'code-in-string' ''))
                    }
                }
                continue
            }
            # un $Nome di parametro in un altro testo tra apici: puo' essere codice cercato nel sorgente ('if ($Regole) {') o un indirizzo
            # di Azure DevOps (workitems/$Bug): si propone e decide string-occurrences.csv
            foreach ($m in [regex]::Matches($value, '\$(?<k>[A-Za-z_][A-Za-z0-9_]*)')) {
                if ($parameterNames.Contains($m.Groups['k'].Value)) { $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($span.Start + $m.Groups['k'].Index) $m.Groups['k'].Length 'dollar-name' '')) }
            }
        }
        $command = Get-CommandOfArgument $node
        $commandName = Get-CommandName $command
        # un elenco di nomi di chiave ('Perche', 'PercheNonAgenti'): se tutti sono chiavi, nessuno e' uno stato e almeno uno e' composto,
        # anche le parole sole sono nomi, non valori
        if ($node.StringConstantType -ne 'BareWord' -and $node.Parent -is [Management.Automation.Language.ArrayLiteralAst] -and $keyNames.Contains($value)) {
            $items = @($node.Parent.Elements)
            $names = @($items | Where-Object { $_ -is [Management.Automation.Language.StringConstantExpressionAst] -and $_.StringConstantType -ne 'BareWord' -and $keyNames.Contains($_.Value) -and -not $stateIds.Contains($_.Value) })
            if ($items.Count -ge 2 -and $names.Count -eq $items.Count -and @($names | Where-Object { $_.Value -cmatch '^[a-z][a-z0-9]*[A-Z]|^[A-Z][a-z0-9]+[A-Z]' }).Count -gt 0) {
                $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'embedded-json-key' '')); continue
            }
        }
        # un'attesa sull'elenco dei nomi di un oggetto ($o.Keys, $o.PSObject.Properties.Name | Should -Contain 'nome'): le stringhe sono nomi di chiave
        if ($node.StringConstantType -ne 'BareWord' -and $keyNames.Contains($value) -and (Test-KeyListAssertion $node)) {
            $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'embedded-json-key' '')); continue
        }
        if ($commandName -in $script:FieldCommands -and $Definitions.FieldOnlyKeys -and $Definitions.FieldOnlyKeys.Contains($value) -and $node.StringConstantType -ne 'BareWord' -and (Test-FieldArgument $command $node)) {
            $out.Add((New-Occurrence $RelativeName 'key' $value $span.Start $span.Length 'field-argument' $commandName)); continue
        }
        # Remove-Variable Nome, Get-Variable 'Nome': l'argomento posizionale (o di -Name) e' il nome di una variabile; il valore di -Scope, -ErrorAction ecc. no
        if ($commandName -in 'Remove-Variable', 'Get-Variable', 'Set-Variable', 'New-Variable', 'Clear-Variable' -and $value -match $script:IdentifierPattern) {
            $holder = if ($node.Parent -is [Management.Automation.Language.ArrayLiteralAst]) { $node.Parent } else { $node }
            $at = [array]::IndexOf(@($command.CommandElements), $holder)
            $before = if ($at -gt 0) { $command.CommandElements[$at - 1] } else { $null }
            if ($at -gt 0 -and ($before -isnot [Management.Automation.Language.CommandParameterAst] -or $before.ParameterName -eq 'Name')) {
                $out.Add((New-Occurrence $RelativeName 'variable' $value $span.Start $span.Length 'variable-name-argument' $commandName)); continue
            }
        }
        # La voce di una tabella che descrive un campo (ha Proprieta): Chiave e Proprieta nominano il campo e prendono il nome nuovo;
        # Etichetta, in qualunque tabella, e' il testo che una persona legge e resta com'e'.
        $entry = Get-HashtableEntry $node
        if ($entry -and $entry.Key -in 'Etichetta', 'Label') { continue }
        if ($entry -and $entry.Key -in 'Chiave', 'Proprieta' -and $entry.Keys -contains 'Proprieta' -and $keyNames.Contains($value)) {
            $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'embedded-json-key' '')); continue
        }
        # Un messaggio che cita una chiave tra apici ('nome') cita il nome nuovo; e le aspettative dei test (Should -Throw '*nome*', -BeLike, -Match) lo seguono.
        # Fra asterischi o in testa conta solo un nome che e' un identificatore (con una maiuscola dentro, o -Nome di un parametro): una parola italiana sola e' testo.
        if ($node.StringConstantType -in 'SingleQuoted', 'DoubleQuoted' -and $value.IndexOf('`') -lt 0 -and $value.Length -ge 4) {
            $raw = $node.Extent.Text.Substring(1, $node.Extent.Text.Length - 2)
            $assertion = $commandName -eq 'Should' -and $node.Parent -is [Management.Automation.Language.CommandAst] -and
                @($command.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -in 'Throw', 'BeLike', 'BeLikeExactly', 'Match', 'MatchExactly' }).Count -gt 0
            $cited = $false
            $cites = [Collections.Generic.List[object]]::new()
            foreach ($m in [regex]::Matches($raw, '(?<=['']{1,2})(?<k>[A-Za-z][A-Za-z0-9_]*)(?=['']{1,2})')) { $cites.Add($m) }
            # un nome composto (camelCase) che e' una chiave, citato in un testo, e' il nome della chiave: il messaggio cita il nome nuovo
            foreach ($m in [regex]::Matches($raw, '(?<![A-Za-z0-9_$.\-?&])(?<k>[a-z][a-z0-9]*[A-Z][A-Za-z0-9_]*)(?![A-Za-z0-9_(])')) {
                if ($m.Groups['k'].Length -lt $raw.Length -and -not ($cites | Where-Object { $_.Groups['k'].Index -eq $m.Groups['k'].Index })) { $cites.Add($m) }
            }
            if ($assertion) {
                foreach ($m in [regex]::Matches($raw, '(?:(?<=^)|(?<=[*]))(?<d>-?)(?<k>[A-Za-z][A-Za-z0-9_]*)(?=[*]|=|$)')) {
                    if ($m.Groups['d'].Value -eq '-' -or $m.Groups['k'].Value -cmatch '^[a-z0-9]+[A-Z]|^[A-Z][a-z0-9]+[A-Z]') { $cites.Add($m) }
                    # una parola sola che e' una chiave puo' essere il nome del campo citato dal messaggio o testo: si propone e decide string-occurrences.csv
                    elseif ($keyNames.Contains($m.Groups['k'].Value)) { $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($span.Start + $m.Groups['k'].Index) $m.Groups['k'].Length 'assertion-word' 'Should')) }
                }
            }
            foreach ($m in $cites) {
                if ($keyNames.Contains($m.Groups['k'].Value)) {
                    $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($span.Start + $m.Groups['k'].Index) $m.Groups['k'].Length 'embedded-json-key' '')); $cited = $true
                }
            }
            if ($cited) { continue }
        }
        if (Test-PageText $node) { continue }
        # il motivo di un lancio o di un'azione e' un valore del vocabolario dei motivi (finisce nel messaggio che una persona legge), anche se coincide con un identificatore di stato
        if ($stateIds.Count -gt 0 -and $stateIds.Contains($value) -and (Test-ReasonValue $node $command)) { continue }
        # un identificatore di stato: la stringa intera e' il valore (stato), una parola dentro un testo senza spazi e' un pezzo di codice (un'espressione regolare, un elenco)
        if ($stateIds.Count -gt 0 -and $node.StringConstantType -in 'SingleQuoted', 'DoubleQuoted') {
            if ($stateIds.Contains($value)) { $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'state-id' $commandName)); continue }
            if ($value -notmatch '[\s"]' -and $value.Length -gt 3) {
                # attaccato a un trattino e' un pezzo di un identificativo composto (sid-nuova, chiusura-32-bozza): resta com'e'
                foreach ($m in [regex]::Matches($value, $stateIdPattern)) {
                    if (($m.Index -gt 0 -and $value[$m.Index - 1] -eq '-') -or ($m.Index + $m.Length -lt $value.Length -and $value[$m.Index + $m.Length] -eq '-')) { continue }
                    $out.Add((New-Occurrence $RelativeName 'flag' $m.Value ($span.Start + $m.Index) $m.Length 'state-id-token' $commandName))
                }
                if ($value -match $stateIdPattern) { continue }
            }
        }
        # [Alias('Nome')]: l'alias e' il nome di un parametro, e chi chiama lo usa con -Nome
        if ($node.Parent -is [Management.Automation.Language.AttributeAst] -and $node.Parent.TypeName.Name -eq 'Alias' -and $value -match $script:IdentifierPattern) {
            $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'abbreviated-or-alias-parameter' 'Alias')); continue
        }
        $asParameter = $value -match '^-(?<p>[A-Za-z_][A-Za-z0-9_]*)$' -and $parameterNames.Contains($Matches.p)
        if ($functionTable.ContainsKey($value.ToLowerInvariant())) {
            if ($commandName -in $script:CommandNamingCommands -and $node.Parent -isnot [Management.Automation.Language.CommandParameterAst]) {
                # in `Should -Invoke Nome` e `Mock Nome` il nome e' un riferimento; in `Should -Be 'Nome'` e' un valore
                if ($commandName -eq 'Should' -and -not ($command.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -in 'Invoke', 'CommandName' })) {
                    $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'string-function-name' $commandName))
                }
                else { $out.Add((New-Occurrence $RelativeName 'function' $value $span.Start $span.Length 'reference' $commandName)) }
            }
            else { $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'string-function-name' $commandName)) }
        }
        elseif ($asParameter) {
            $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length 'string-dash-parameter' $commandName))
        }
        elseif (($node.StringConstantType -ne 'BareWord' -or $commandName -in $script:PropertyCommands) -and $value -match $script:IdentifierPattern -and $commandName -notin $script:TextCommands) {
            $detail = if ($node.StringConstantType -eq 'BareWord') { 'bareword-property' } elseif ($parameterNames.Contains($value)) { 'string-parameter-name' } elseif ($keyNames.Contains($value)) { 'string-key-name' } else { $null }
            if ($node.StringConstantType -eq 'BareWord' -and -not ($parameterNames.Contains($value) -or $keyNames.Contains($value))) { $detail = $null }
            if ($detail) { $out.Add((New-Occurrence $RelativeName 'flag' $value $span.Start $span.Length $detail $commandName)) }
        }
    }
    # lo stesso per un messaggio con espressioni dentro ("'nome' deve essere $x"): le parti di testo fuori da $(...) e dalle variabili
    foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.ExpandableStringExpressionAst] -and $n.StringConstantType -eq 'DoubleQuoted' }, $true)) {
        $start = $node.Extent.StartOffset + 1
        $raw = $node.Extent.Text.Substring(1, $node.Extent.Text.Length - 2)
        $inside = @($node.NestedExpressions | ForEach-Object { [pscustomobject]@{ From = $_.Extent.StartOffset - $start; To = $_.Extent.EndOffset - $start } })
        $seen = [Collections.Generic.HashSet[int]]::new()
        foreach ($pattern in '(?<=['']{1,2})(?<k>[A-Za-z][A-Za-z0-9_]*)(?=['']{1,2})', '(?<![A-Za-z0-9_$.\-?&])(?<k>[a-z][a-z0-9]*[A-Z][A-Za-z0-9_]*)(?![A-Za-z0-9_(])') {
            foreach ($m in [regex]::Matches($raw, $pattern)) {
                $k = $m.Groups['k']
                if (-not $keyNames.Contains($k.Value) -or -not $seen.Add($k.Index)) { continue }
                if ($inside | Where-Object { $k.Index -lt $_.To -and $k.Index + $k.Length -gt $_.From }) { continue }
                $out.Add((New-Occurrence $RelativeName 'flag' $k.Value ($start + $k.Index) $k.Length 'embedded-json-key' ''))
            }
        }
    }
    # uno script scritto in una stringa espandibile (pwsh -Command "Import-Module '$m'; Enter-Giro -Nome '$($n)'"): le funzioni del repo
    # che chiama e i loro -Parametri seguono il dizionario; cio' che sta dentro $(...) o e' una variabile e' codice di questo file, gia' contato
    foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.ExpandableStringExpressionAst] -and $n.StringConstantType -eq 'DoubleQuoted' }, $true)) {
        $start = $node.Extent.StartOffset + 1
        # `$ e' il $ dello script scritto: si legge come $ (uno spazio al posto dell'accento grave tiene le posizioni)
        $raw = $node.Extent.Text.Substring(1, $node.Extent.Text.Length - 2).Replace('`$', ' $')
        if ($raw.IndexOf('`') -ge 0) { continue }
        # uno script, non un testo con una variabile ("riga $_"): ha almeno un ; una { o una |
        if ($raw -notmatch '[;{|]') { continue }
        $tokens = $null; $errors = $null
        [void][Management.Automation.Language.Parser]::ParseInput($raw, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { continue }
        $inside = @($node.NestedExpressions | ForEach-Object { [pscustomobject]@{ From = $_.Extent.StartOffset - $start; To = $_.Extent.EndOffset - $start } })
        $calling = $false
        foreach ($t in $tokens) {
            if ($inside | Where-Object { $t.Extent.StartOffset -lt $_.To -and $t.Extent.EndOffset -gt $_.From }) { continue }
            if (($t.TokenFlags -band [Management.Automation.Language.TokenFlags]::CommandName) -and $t.Text.Contains('-') -and $functionTable.ContainsKey($t.Text.ToLowerInvariant())) {
                $calling = $true
                $out.Add((New-Occurrence $RelativeName 'function' $t.Text ($start + $t.Extent.StartOffset) $t.Text.Length 'code-in-string' ''))
            }
            elseif ($t -is [Management.Automation.Language.StringToken] -and $t.Kind -eq 'StringLiteral' -and $t.Value -match '^[A-Za-z]+-[A-Za-z]+$' -and $functionTable.ContainsKey($t.Value.ToLowerInvariant())) {
                $out.Add((New-Occurrence $RelativeName 'function' $t.Value ($start + $t.Extent.StartOffset + 1) $t.Value.Length 'code-in-string' ''))
            }
            elseif ($calling -and $t -is [Management.Automation.Language.ParameterToken] -and $parameterNames.Contains($t.ParameterName)) {
                $out.Add((New-Occurrence $RelativeName 'parameter' $t.ParameterName ($start + $t.Extent.StartOffset + 1) $t.ParameterName.Length 'code-in-string' ''))
            }
        }
    }
    # `$Nome in una stringa e' una variabile del codice che la stringa scrive (uno script finto nei test): se e' il nome di un parametro lo segue
    $escaped = [Collections.Generic.HashSet[int]]::new()
    foreach ($node in $ast.FindAll({ param($n) ($n -is [Management.Automation.Language.ExpandableStringExpressionAst] -or $n -is [Management.Automation.Language.StringConstantExpressionAst]) -and $n.StringConstantType -in 'DoubleQuoted', 'DoubleQuotedHereString' }, $true)) {
        # solo in uno script che dichiara i suoi parametri: altrove `$nome e' un testo col dollaro (si prova che il dollaro passa com'e')
        if ($node.Extent.Text -notmatch '\bparam\(') { continue }
        foreach ($m in [regex]::Matches($node.Extent.Text, '(?<!`)`\$(?<k>[A-Za-z_][A-Za-z0-9_]*)')) {
            $at = $node.Extent.StartOffset + $m.Groups['k'].Index
            if ($parameterNames.Contains($m.Groups['k'].Value) -and $escaped.Add($at)) { $out.Add((New-Occurrence $RelativeName 'parameter' $m.Groups['k'].Value $at $m.Groups['k'].Length 'escaped-variable' '')) }
        }
    }
    # chiavi di JSON scritte dentro stringhe (fixture dei test, here-string): `"nome":`
    foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] -or $n -is [Management.Automation.Language.ExpandableStringExpressionAst] }, $true)) {
        $raw = $node.Extent.Text
        if ($raw.IndexOf('"') -lt 0) { continue }
        foreach ($m in [regex]::Matches($raw, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"\s*:')) {
            if ($keyNames.Contains($m.Groups['k'].Value) -or $stateIds.Contains($m.Groups['k'].Value)) {
                $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($node.Extent.StartOffset + $m.Groups['k'].Index) $m.Groups['k'].Length 'embedded-json-key' ''))
            }
        }
        # un segnaposto __pronto__ (i test lo sostituiscono con il nome della board letto da config/stati.json): e' l'identificatore
        if ($stateIds.Count -gt 0) {
            foreach ($m in [regex]::Matches($raw, '__(?<k>[A-Za-z][A-Za-z0-9]*)__')) {
                if ($stateIds.Contains($m.Groups['k'].Value)) { $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($node.Extent.StartOffset + $m.Groups['k'].Index) $m.Groups['k'].Length 'state-id-token' '')) }
            }
        }
        # un identificatore di stato come valore di un JSON scritto in una stringa: "pronto"
        if ($stateIds.Count -gt 0) {
            foreach ($m in [regex]::Matches($raw, '"(?<k>[A-Za-z_][A-Za-z0-9_]*)"(?!\s*:)')) {
                if ($stateIds.Contains($m.Groups['k'].Value)) { $out.Add((New-Occurrence $RelativeName 'flag' $m.Groups['k'].Value ($node.Extent.StartOffset + $m.Groups['k'].Index) $m.Groups['k'].Length 'embedded-json-key' '')) }
            }
        }
    }
    $out
}

<#
.SYNOPSIS
    Occorrenze degli identificatori del JavaScript: ogni token identificatore fuori da stringhe, commenti e regex.
#>
function Get-JavaScriptOccurrences([string]$File, [string]$RelativeName) {
    $source = Read-SourceFile $File
    $text = $source.Text
    $out = [Collections.Generic.List[object]]::new()
    $i = 0
    $n = $text.Length
    $lastSignificant = ''
    while ($i -lt $n) {
        $c = $text[$i]
        if ($c -eq '/' -and $i + 1 -lt $n -and $text[$i + 1] -eq '/') { while ($i -lt $n -and $text[$i] -ne "`n") { $i++ }; continue }
        if ($c -eq '/' -and $i + 1 -lt $n -and $text[$i + 1] -eq '*') { $end = $text.IndexOf('*/', $i + 2); $i = if ($end -lt 0) { $n } else { $end + 2 }; continue }
        if ($c -eq "'" -or $c -eq '"') {
            $quote = $c; $i++
            while ($i -lt $n -and $text[$i] -ne $quote) { if ($text[$i] -eq '\') { $i++ }; $i++ }
            $i++; $lastSignificant = 'str'; continue
        }
        if ($c -eq '`') {
            # template literal: il testo e' stringa, le ${...} sono codice (non annidate piu' di un livello in questo codice)
            $i++
            while ($i -lt $n -and $text[$i] -ne '`') {
                if ($text[$i] -eq '\') { $i += 2; continue }
                if ($text[$i] -eq '$' -and $i + 1 -lt $n -and $text[$i + 1] -eq '{') {
                    $close = $text.IndexOf('}', $i)
                    foreach ($m in [regex]::Matches($text.Substring($i + 2, $close - $i - 2), '[A-Za-z_$][A-Za-z0-9_$]*')) {
                        $out.Add((New-Occurrence $RelativeName 'js' $m.Value ($i + 2 + $m.Index) $m.Length 'template-expression'))
                    }
                    $i = $close + 1; continue
                }
                $i++
            }
            $i++; $lastSignificant = 'str'; continue
        }
        if ($c -eq '/') {
            # divisione o regex? regex se il token precedente non e' un valore
            if ($lastSignificant -in '', 'op', 'open', 'kw') {
                $i++
                $inClass = $false
                while ($i -lt $n -and ($text[$i] -ne '/' -or $inClass)) {
                    if ($text[$i] -eq '\') { $i++ } elseif ($text[$i] -eq '[') { $inClass = $true } elseif ($text[$i] -eq ']') { $inClass = $false }
                    $i++
                }
                $i++
                while ($i -lt $n -and $text[$i] -match '[a-z]') { $i++ }
                $lastSignificant = 'value'; continue
            }
            $i++; $lastSignificant = 'op'; continue
        }
        if ($c -match '[A-Za-z_$]') {
            $start = $i
            while ($i -lt $n -and $text[$i] -match '[A-Za-z0-9_$]') { $i++ }
            $word = $text.Substring($start, $i - $start)
            $keywords = 'return', 'typeof', 'in', 'of', 'new', 'delete', 'void', 'throw', 'case', 'else', 'do', 'instanceof'
            if ($word -in $keywords) { $lastSignificant = 'kw' } else { $lastSignificant = 'value' }
            $previous = ''
            $k = $start - 1
            while ($k -ge 0 -and $text[$k] -match '\s') { $k-- }
            if ($k -ge 0) { $previous = $text[$k] }
            $detail = if ($previous -eq '.') { 'property' } else { 'identifier' }
            $out.Add((New-Occurrence $RelativeName 'js' $word $start $word.Length $detail))
            continue
        }
        if ($c -match '[0-9]') { while ($i -lt $n -and $text[$i] -match '[0-9A-Za-z_.]') { $i++ }; $lastSignificant = 'value'; continue }
        if ($c -match '\s') { $i++; continue }
        $lastSignificant = if ($c -in ')', ']', '}') { 'value' } elseif ($c -in '(', '[', '{', ',', ';', ':', '?', '!', '=', '&', '|', '+', '-', '*', '%', '<', '>', '~', '^') { 'op' } else { 'op' }
        $i++
    }
    $out
}

Export-ModuleMember -Function Get-ReservedNames, Read-SourceFile, Write-SourceFile, Get-RepoDefinitions, Get-PowerShellOccurrences, Get-JavaScriptOccurrences, Test-AutomaticVariable
