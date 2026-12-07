BeforeAll {
    $radice = Join-Path $PSScriptRoot '..'
    $script:Grafo = Get-Content (Join-Path $radice 'config/grafo.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $stati = Get-Content (Join-Path $radice 'config/stati.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $script:Ruoli = Get-Content (Join-Path $radice 'config/ruoli.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    # gli stati di una card: le chiavi di stati.json che non sono di task, tag o Feature
    $script:StatiCard = @($stati.PSObject.Properties.Name | Where-Object { $_ -notmatch '^(task|tag|feature)' })
    function script:Arco($Da, $A) { "$Da -> $A" }
    $script:Archi = @($script:Grafo.archi)

    # I passaggi che src/Decisioni.psm1 fa davvero: per ogni New-Azione SpostaCard o RiportaIndietro, gli stati da cui gira
    # la funzione che la contiene per le destinazioni che scrive. Gli stati di una funzione: quelli della tabella di
    # Get-AzioniDelloStato, passati poi da chi chiama a chi e chiamato; config/grafo.json (codice.origini) dice quelli che
    # non si ricavano cosi, e codice.calcolate le destinazioni scritte in una variabile.
    $file = Join-Path $radice 'src/Decisioni.psm1'
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    $funzioni = @{}
    foreach ($f in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $funzioni[$f.Name] = $f }
    $smista = 'Get-AzioniDelloStato'
    $origini = @{}
    foreach ($m in [regex]::Matches($funzioni[$smista].Extent.Text, "'(\w+)'\s*\{\s*(Get-Azioni\w+)\s+\`$a\s*\}")) {
        $origini[$m.Groups[2].Value] = [System.Collections.Generic.HashSet[string]]::new([string[]]@($m.Groups[1].Value))
    }
    $script:SenzaOrigine = @()
    foreach ($p in $script:Grafo.codice.origini.PSObject.Properties) { $origini[$p.Name] = [System.Collections.Generic.HashSet[string]]::new([string[]]@($p.Value)) }
    $chiamate = @{}
    foreach ($n in $funzioni.Keys) {
        $chiamate[$n] = @($funzioni[$n].Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -and $funzioni.ContainsKey($_) } | Sort-Object -Unique)
    }
    do {
        $cambiato = $false
        foreach ($n in $funzioni.Keys) {
            if ($n -eq $smista -or -not $origini.ContainsKey($n)) { continue }
            foreach ($c in $chiamate[$n]) {
                if (-not $origini.ContainsKey($c)) { $origini[$c] = [System.Collections.Generic.HashSet[string]]::new() }
                foreach ($s in $origini[$n]) { if ($origini[$c].Add($s)) { $cambiato = $true } }
            }
        }
    } while ($cambiato)

    $script:ArchiCodice = [System.Collections.Generic.HashSet[string]]::new()
    $script:Problemi = [System.Collections.Generic.List[string]]::new()
    foreach ($n in $funzioni.Keys) {
        $siti = @($funzioni[$n].Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object {
            $_.GetCommandName() -eq 'New-Azione' -and $_.CommandElements.Count -ge 2 -and $_.CommandElements[1].Extent.Text -match "^'(SpostaCard|RiportaIndietro)'$" })
        foreach ($s in $siti) {
            $dest = @([regex]::Matches($s.Extent.Text, "'(\w+)'") | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -in $script:StatiCard } | Sort-Object -Unique)
            if ($dest.Count -eq 0) {
                $calc = $script:Grafo.codice.calcolate.PSObject.Properties[$n]
                if (-not $calc) { $script:Problemi.Add("$n (riga $($s.Extent.StartLineNumber)): destinazione in una variabile, manca in codice.calcolate"); continue }
                $dest = @($calc.Value)
            }
            if (-not $origini.ContainsKey($n) -or $origini[$n].Count -eq 0) { $script:Problemi.Add("$n (riga $($s.Extent.StartLineNumber)): non si sa da quali stati gira, manca in codice.origini"); continue }
            foreach ($da in $origini[$n]) { foreach ($a in $dest) { [void]$script:ArchiCodice.Add((script:Arco $da $a)) } }
        }
    }
}

Describe 'Il grafo degli stati (config/grafo.json)' {
    It 'nomina solo stati di stati.json e li nomina tutti' {
        $usati = @($script:Archi | ForEach-Object { $_.da; $_.a }) + @($script:Grafo.iniziali) + @($script:Grafo.finali) | Sort-Object -Unique
        @($usati | Where-Object { $_ -notin $script:StatiCard }) | Should -BeNullOrEmpty
        @($script:StatiCard | Where-Object { $_ -notin $usati }) | Should -BeNullOrEmpty
    }

    It 'ogni stato si raggiunge da uno stato iniziale' {
        $visti = [System.Collections.Generic.HashSet[string]]::new([string[]]@($script:Grafo.iniziali))
        $coda = [System.Collections.Generic.Queue[string]]::new([string[]]@($script:Grafo.iniziali))
        while ($coda.Count) {
            $s = $coda.Dequeue()
            $vicini = @($script:Archi | Where-Object da -eq $s | ForEach-Object a) + @($script:Grafo.daOgniStato | ForEach-Object a)
            foreach ($v in $vicini) { if ($visti.Add($v)) { $coda.Enqueue($v) } }
        }
        @($script:StatiCard | Where-Object { -not $visti.Contains($_) }) | Should -BeNullOrEmpty
    }

    It "da ogni stato si arriva a chiusa senza passare dalla rimozione: nessun giro senza uscita" {
        $arrivano = [System.Collections.Generic.HashSet[string]]::new([string[]]@('chiusa'))
        do {
            $prima = $arrivano.Count
            foreach ($e in $script:Archi) { if ($arrivano.Contains($e.a)) { [void]$arrivano.Add($e.da) } }
        } while ($arrivano.Count -gt $prima)
        @($script:StatiCard | Where-Object { $_ -notin $script:Grafo.finali -and -not $arrivano.Contains($_) }) | Should -BeNullOrEmpty
    }

    It 'ogni passaggio ha un chi: lo smistatore, un ruolo di ruoli.json o una persona' {
        $chi = @('smistatore', 'persona') + @($script:Ruoli.PSObject.Properties.Name)
        @($script:Archi + @($script:Grafo.daOgniStato) | Where-Object { $_.chi -notin $chi }) | Should -BeNullOrEmpty
    }

    It 'le transizioni dei ruoli sono quelle di ruoli.json, ne piu ne meno' {
        foreach ($r in $script:Ruoli.PSObject.Properties) {
            $config = @(@($r.Value.transizioni) | Where-Object { $_ } | ForEach-Object { script:Arco $_[0] $_[1] } | Sort-Object)
            $grafo = @($script:Archi | Where-Object chi -eq $r.Name | ForEach-Object { script:Arco $_.da $_.a } | Sort-Object)
            $grafo | Should -Be $config -Because "ruolo $($r.Name)"
        }
    }
}

Describe 'Il codice dello smistatore e il grafo' {
    It 'ogni cambio di stato di Decisioni.psm1 si sa da dove parte e dove arriva' {
        @($script:Problemi) | Should -BeNullOrEmpty
    }

    It 'Decisioni.psm1 fa solo passaggi che il grafo da allo smistatore' {
        $grafo = @($script:Archi | Where-Object chi -eq 'smistatore' | ForEach-Object { script:Arco $_.da $_.a })
        @($script:ArchiCodice | Where-Object { $_ -notin $grafo } | Sort-Object) | Should -BeNullOrEmpty
    }

    It 'ogni passaggio dello smistatore nel grafo ha il codice che lo fa' {
        @($script:Archi | Where-Object chi -eq 'smistatore' | ForEach-Object { script:Arco $_.da $_.a } |
            Where-Object { -not $script:ArchiCodice.Contains($_) } | Sort-Object) | Should -BeNullOrEmpty
    }
}
