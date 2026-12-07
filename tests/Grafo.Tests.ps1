BeforeAll {
    $root = Join-Path $PSScriptRoot '..'
    $script:Graph = Get-Content (Join-Path $root 'config/grafo.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $states = Get-Content (Join-Path $root 'config/stati.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:Roles = Get-Content (Join-Path $root 'config/ruoli.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    # gli stati di una card: le chiavi di stati.json che non sono di task, tag o Feature
    $script:CardStates = @($states.PSObject.Properties.Name | Where-Object { $_ -notmatch '^(task|tag|feature)' })
    function script:Edge($Da, $A) { "$Da -> $A" }
    $script:Edges = @($script:Graph.edges)

    # I passaggi che src/Decisioni.psm1 fa davvero: per ogni New-Azione SpostaCard o RiportaIndietro, gli stati da cui gira
    # la funzione che la contiene per le destinazioni che scrive. Gli stati di una funzione: quelli della tabella di
    # Get-AzioniDelloStato, passati poi da chi chiama a chi e chiamato; config/grafo.json (codice.origini) dice quelli che
    # non si ricavano cosi, e codice.calcolate le destinazioni scritte in una variabile.
    $file = Join-Path $root 'src/Decisioni.psm1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    $functions = @{}
    foreach ($f in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $functions[$f.Name] = $f }
    $dispatch = 'Get-StateActions'
    $origins = @{}
    foreach ($m in [regex]::Matches($functions[$dispatch].Extent.Text, "'(\w+)'\s*\{\s*(Get-\w*Actions\w*)\s+\`$a\s*\}")) {
        $origins[$m.Groups[2].Value] = [System.Collections.Generic.HashSet[string]]::new([string[]]@($m.Groups[1].Value))
    }
    $script:WithoutOrigin = @()
    foreach ($p in $script:Graph.code.origins.PSObject.Properties) { $origins[$p.Name] = [System.Collections.Generic.HashSet[string]]::new([string[]]@($p.Value)) }
    $calls = @{}
    foreach ($n in $functions.Keys) {
        $calls[$n] = @($functions[$n].Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -and $functions.ContainsKey($_) } | Sort-Object -Unique)
    }
    do {
        $changed = $false
        foreach ($n in $functions.Keys) {
            if ($n -eq $dispatch -or -not $origins.ContainsKey($n)) { continue }
            foreach ($c in $calls[$n]) {
                if (-not $origins.ContainsKey($c)) { $origins[$c] = [System.Collections.Generic.HashSet[string]]::new() }
                foreach ($s in $origins[$n]) { if ($origins[$c].Add($s)) { $changed = $true } }
            }
        }
    } while ($changed)

    $script:CodeEdges = [System.Collections.Generic.HashSet[string]]::new()
    $script:Problems = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $functions.Keys) {
        $sites = @($functions[$n].Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object {
            $_.GetCommandName() -eq 'New-Action' -and $_.CommandElements.Count -ge 2 -and $_.CommandElements[1].Extent.Text -match "^'(SpostaCard|RiportaIndietro)'$" })
        foreach ($s in $sites) {
            $dest = @([regex]::Matches($s.Extent.Text, "'(\w+)'") | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $script:CardStates } | Sort-Object -Unique)
            if ($dest.Count -eq 0) {
                $calc = $script:Graph.code.computed.PSObject.Properties[$n]
                if (-not $calc) { $script:Problems.Add("$n (riga $($s.Extent.StartLineNumber)): destinazione in una variabile, manca in codice.calcolate"); continue }
                $dest = @($calc.Value)
            }
            if (-not $origins.ContainsKey($n) -or $origins[$n].Count -eq 0) { $script:Problems.Add("$n (riga $($s.Extent.StartLineNumber)): non si sa da quali stati gira, manca in codice.origini"); continue }
            foreach ($da in $origins[$n]) { foreach ($a in $dest) { [void]$script:CodeEdges.Add((script:Edge $da $a)) } }
        }
    }
}

Describe 'Il grafo degli stati (config/grafo.json)' {
    It 'nomina solo stati di stati.json e li nomina tutti' {
        $used = @($script:Edges | ForEach-Object { $_.from; $_.to }) + @($script:Graph.initial) + @($script:Graph.final) | Sort-Object -Unique
        @($used | Where-Object { $_ -notin $script:CardStates }) | Should -BeNullOrEmpty
        @($script:CardStates | Where-Object { $_ -notin $used }) | Should -BeNullOrEmpty
    }

    It 'ogni stato si raggiunge da uno stato iniziale' {
        $seen = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Graph.initial))
        $queue = [System.Collections.Generic.Queue[string]]::new([string[]]@($script:Graph.initial))
        while ($queue.Count) {
            $s = $queue.Dequeue()
            $neighbors = @($script:Edges | Where-Object from -eq $s | ForEach-Object to) + @($script:Graph.fromEachState | ForEach-Object to)
            foreach ($v in $neighbors) { if ($seen.Add($v)) { $queue.Enqueue($v) } }
        }
        @($script:CardStates | Where-Object { -not $seen.Contains($_) }) | Should -BeNullOrEmpty
    }

    It "da ogni stato si arriva a chiusa senza passare dalla rimozione: nessun giro senza uscita" {
        $arrive = [System.Collections.Generic.HashSet[string]]::new([string[]]@('closed'))
        do {
            $prima = $arrive.Count
            foreach ($e in $script:Edges) { if ($arrive.Contains($e.to)) { [void]$arrive.Add($e.from) } }
        } while ($arrive.Count -gt $prima)
        @($script:CardStates | Where-Object { $_ -notin $script:Graph.final -and -not $arrive.Contains($_) }) | Should -BeNullOrEmpty
    }

    It 'ogni passaggio ha un chi: lo smistatore, un ruolo di ruoli.json o una persona' {
        $who = @('smistatore', 'persona') + @($script:Roles.PSObject.Properties.Name)
        @($script:Edges + @($script:Graph.fromEachState) | Where-Object { $_.chi -notin $who }) | Should -BeNullOrEmpty
    }

    It 'le transizioni dei ruoli sono quelle di ruoli.json, ne piu ne meno' {
        foreach ($r in $script:Roles.PSObject.Properties) {
            $config = @(@($r.Value.transitions) | Where-Object { $_ } | ForEach-Object { script:Edge $_[0] $_[1] } | Sort-Object)
            $graph = @($script:Edges | Where-Object chi -eq $r.Name | ForEach-Object { script:Edge $_.from $_.to } | Sort-Object)
            $graph | Should -Be $config -Because "ruolo $($r.Name)"
        }
    }
}

Describe 'Il codice dello smistatore e il grafo' {
    It 'ogni cambio di stato di Decisioni.psm1 si sa da dove parte e dove arriva' {
        @($script:Problems) | Should -BeNullOrEmpty
    }

    It 'Decisioni.psm1 fa solo passaggi che il grafo da allo smistatore' {
        $graph = @($script:Edges | Where-Object chi -eq 'smistatore' | ForEach-Object { script:Edge $_.from $_.to })
        @($script:CodeEdges | Where-Object { $_ -notin $graph } | Sort-Object) | Should -BeNullOrEmpty
    }

    It 'ogni passaggio dello smistatore nel grafo ha il codice che lo fa' {
        @($script:Edges | Where-Object chi -eq 'smistatore' | ForEach-Object { script:Edge $_.from $_.to } |
            Where-Object { -not $script:CodeEdges.Contains($_) } | Sort-Object) | Should -BeNullOrEmpty
    }
}
