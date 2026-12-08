# Gli strumenti di rinomina (tools/rename): lo scanner che da' le posizioni esatte, l'applicazione del dizionario e l'estrazione.
# Ogni test lavora su un repo finto in una cartella temporanea: i file veri non si toccano mai.
BeforeAll {
    $script:Tools = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/rename'
    Import-Module (Join-Path $script:Tools 'IdentifierScan.psm1') -Force

    # Un repo git finto con i file dati ({ 'src/Mod.psm1' = 'testo' }); i file devono essere tracciati perche' gli script leggono `git ls-files`.
    function New-FakeRepo([hashtable]$Files) {
        $root = Join-Path $TestDrive ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $root | Out-Null
        foreach ($name in $Files.Keys) {
            $path = Join-Path $root $name
            New-Item -ItemType Directory (Split-Path $path -Parent) -Force | Out-Null
            [IO.File]::WriteAllText($path, $Files[$name], [Text.UTF8Encoding]::new($false))
        }
        & git -C $root init -q 2>&1 | Out-Null
        & git -C $root add -A 2>&1 | Out-Null
        $root
    }
    function Write-Dictionary([string]$Path, [object[]]$Rows) {
        $Rows | ForEach-Object { [pscustomobject][ordered]@{ Kind = $_.Kind; Name = $_.Name; English = $_.English; File = $(if ($_.File) { $_.File } else { '' }); Count = 1; Files = 1; Flags = '' } } |
            Export-Csv -LiteralPath $Path -Encoding utf8
    }
    function Invoke-Tool([string]$Script, [hashtable]$Arguments) {
        $output = & (Join-Path $script:Tools $Script) @Arguments 6>&1 *>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output }
    }
    function Get-Text([string]$Root, [string]$Name) { [IO.File]::ReadAllText((Join-Path $Root $Name)) }

    $script:Module = @'
function Get-Stato {
    param([string]$Percorso, [int]$Tentativi = 3)
    $esito = @{ ultimoControllo = 1 }
    Write-Output $Percorso $Tentativi
    $esito.ultimoControllo
}
function Read-Tutto { param([string]$Percorso) Get-Stato -Percorso $Percorso -Tentativi 2 }
Export-ModuleMember -Function Get-Stato, Read-Tutto
'@
}

Describe 'IdentifierScan: le posizioni esatte' {
    BeforeAll {
        $script:Repo = New-FakeRepo @{ 'src/Mod.psm1' = $script:Module }
        $file = Join-Path $script:Repo 'src/Mod.psm1'
        $definitions = Get-RepoDefinitions @($file)
        $script:Occurrences = @(Get-PowerShellOccurrences $file 'src/Mod.psm1' $definitions)
        $script:Text = Get-Text $script:Repo 'src/Mod.psm1'
        function Get-Spans($Kind, $Name) { @($script:Occurrences | Where-Object { $_.Kind -eq $Kind -and $_.Name -eq $Name }) }
    }

    It 'ogni posizione cade esattamente sul nome' {
        foreach ($o in $script:Occurrences | Where-Object { $_.Kind -ne 'flag' }) {
            $script:Text.Substring($o.Start, $o.Length) | Should -BeExactly $o.Name
        }
    }
    It 'trova la definizione, la chiamata e il riferimento in Export-ModuleMember di una funzione' {
        $spans = Get-Spans 'function' 'Get-Stato'
        ($spans | Where-Object Detail -eq 'definition').Count | Should -Be 1
        ($spans | Where-Object Detail -eq 'call').Count | Should -Be 1
        ($spans | Where-Object Detail -eq 'reference').Count | Should -Be 1
    }
    It 'trova il parametro dichiarato, i suoi usi e gli argomenti nominati' {
        (Get-Spans 'variable' 'Percorso').Count | Should -Be 4   # due dichiarazioni, un uso in Write-Output, un uso in Read-Tutto
        (Get-Spans 'parameter' 'Percorso').Count | Should -Be 1  # -Percorso nella chiamata
        (Get-Spans 'parameter' 'Tentativi').Count | Should -Be 1
    }
    It 'distingue le chiavi di hashtable e di accesso a membro' {
        (Get-Spans 'key' 'ultimoControllo').Count | Should -Be 2
    }
    It 'una stringa uguale a un nome si segnala senza toccarla' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-Stato { 1 }`n`$n = 'Get-Stato'`nGet-Stato" }
        $file = Join-Path $repo 'src/A.psm1'
        $occ = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)))
        @($occ | Where-Object { $_.Kind -eq 'flag' -and $_.Detail -eq 'string-function-name' }).Count | Should -Be 1
    }
    It 'le chiavi di -TestCases sono variabili, non chiavi' {
        $repo = New-FakeRepo @{ 'tests/A.Tests.ps1' = "It 'x' -TestCases @(@{ nome = 'a' }) { param(`$nome) `$nome }" }
        $file = Join-Path $repo 'tests/A.Tests.ps1'
        $occ = @(Get-PowerShellOccurrences $file 'tests/A.Tests.ps1' (Get-RepoDefinitions @($file)))
        @($occ | Where-Object { $_.Kind -eq 'variable' -and $_.Name -eq 'nome' -and $_.Detail -eq 'test-case-key' }).Count | Should -Be 1
    }
    It 'le chiavi di una hashtable splattata sono parametri' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-X { param(`$Percorso) }`n`$p = @{ Percorso = 1 }`nGet-X @p" }
        $file = Join-Path $repo 'src/A.psm1'
        $occ = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)))
        @($occ | Where-Object { $_.Kind -eq 'parameter' -and $_.Detail -eq 'splat-key' }).Count | Should -Be 1
    }
    It 'un membro assegnato su una tabella poi splattata e un parametro; su una tabella non splattata e una chiave' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-X { param(`$Errore) }`nfunction Send-Y { `$p = @{}; `$p.Errore = 1; Get-X @p; `$q = @{}; `$q.Errore = 2 }" }
        $file = Join-Path $repo 'src/A.psm1'
        $all = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Name -eq 'Errore' -and $_.Detail -in 'splat-member', 'member-access' })
        @($all | ForEach-Object { "$($_.Kind):$($_.Detail)" }) | Should -Be @('parameter:splat-member', 'key:member-access')
    }
    It 'una chiamata con prefisso di ambito (script:Nome) rinomina solo il nome' {
        $repo = New-FakeRepo @{ 'tests/A.Tests.ps1' = "function script:Get-Stato { 1 }`n`$x = script:Get-Stato" }
        $file = Join-Path $repo 'tests/A.Tests.ps1'
        $occ = @(Get-PowerShellOccurrences $file 'tests/A.Tests.ps1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Kind -eq 'function' -and $_.Detail -eq 'call' })
        $occ.Count | Should -Be 1
        (Get-Text $repo 'tests/A.Tests.ps1').Substring($occ[0].Start, $occ[0].Length) | Should -BeExactly 'Get-Stato'
    }
    It 'una hashtable assegnata a una variabile e poi splattata ha le chiavi come parametri' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-X { param(`$Percorso) }`n`$p = @{ Percorso = 1 }`nGet-X @p" }
        $file = Join-Path $repo 'src/A.psm1'
        @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Detail -eq 'splat-key' }).Count | Should -Be 1
    }
    It 'l argomento di Contains, ContainsKey e Remove su una tabella e una chiave; su $PSBoundParameters no' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = '$t = @{ Nome = 1 }; if ($t.Contains(''Nome'')) { $t.Remove(''Nome'') }; $PSBoundParameters.ContainsKey(''Altro'')' }
        $file = Join-Path $repo 'src/A.ps1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.ps1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Detail -eq 'method-key' })
        $found.Count | Should -Be 2
        @($found | Where-Object Kind -ne 'key').Count | Should -Be 0
    }
    It 'il nome passato a Remove-Variable e una variabile, il valore di -Scope no' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = 'Remove-Variable Uno, Due -Scope Global -ErrorAction SilentlyContinue' }
        $file = Join-Path $repo 'src/A.ps1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.ps1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Detail -eq 'variable-name-argument' })
        @($found.Name | Sort-Object) | Should -Be @('Due', 'Uno')
    }
    It 'una tabella nel corpo di un test non e un caso di test: la chiave e una chiave, non una variabile' {
        $repo = New-FakeRepo @{ 'tests/A.Tests.ps1' = 'It ''x'' -ForEach @(@{ K = 1 }) { $i = @{ Errore = 2 } }' }
        $file = Join-Path $repo 'tests/A.Tests.ps1'
        $all = @(Get-PowerShellOccurrences $file 'tests/A.Tests.ps1' (Get-RepoDefinitions @($file)))
        ($all | Where-Object { $_.Name -eq 'K' }).Kind | Should -Be 'variable'
        ($all | Where-Object { $_.Name -eq 'Errore' }).Kind | Should -Be 'key'
    }
    It 'nella tabella che descrive un campo Chiave e Proprieta sono nomi, Etichetta e testo; Chiave altrove resta da decidere' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$c = @{ Chiave = ''situazione''; Etichetta = ''Situazione''; Proprieta = ''Situazione'' }; $x.situazione; $x.Situazione; $d = @{ Chiave = ''situazione'' }' }
        $file = Join-Path $repo 'src/A.psm1'
        $flags = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Kind -eq 'flag')
        $names = @($flags | Where-Object Detail -eq 'embedded-json-key')
        $names.Count | Should -Be 2
        $text = Get-Text $repo 'src/A.psm1'
        @($names | ForEach-Object { $text.Substring($_.Start - 10, 8) }) | Should -Be @('Chiave =', 'prieta =')
        @($flags | Where-Object Start -eq ($text.IndexOf('Etichetta = ''') + 13)).Count | Should -Be 0
        @($flags | Where-Object { $_.Start -gt $text.LastIndexOf('$d') -and $_.Detail -eq 'embedded-json-key' }).Count | Should -Be 0
    }
    It 'un messaggio con espressioni che cita una chiave tra apici cita il nome; dentro $(...) no' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$o.canale; $o.pausaSistema; throw "x: ''canale'' deve essere $($o.canale), pausaSistema o ''altro''"' }
        $file = Join-Path $repo 'src/A.psm1'
        $text = Get-Text $repo 'src/A.psm1'
        $cited = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'embedded-json-key')
        @($cited.Name) | Should -Be @('canale', 'pausaSistema')
        $cited[0].Start | Should -Be ($text.IndexOf("'canale'") + 1)
    }
    It 'l argomento di Get-Campo o di Set-Impostazione -Nome nominato solo li e una chiave' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Get-Campo($o, $n) { }; function Set-Impostazione($Nome, $Valore) { }; Get-Campo $o ''pausaSistema''; Set-Impostazione -Nome ''pausaSistema'' -Valore ''vero''' }
        $file = Join-Path $repo 'src/A.psm1'
        $keys = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Kind -eq 'key')
        @($keys.Name) | Should -Be @('pausaSistema', 'pausaSistema')
    }
    It 'un nome dopo ? o & in un testo e un parametro di un indirizzo, non una chiave citata' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$o.ignoraRiserva; $u = ''/soglia?ignoraRiserva=1&ignoraRiserva=0''; $m = ''manca ignoraRiserva''' }
        $file = Join-Path $repo 'src/A.psm1'
        $cited = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'embedded-json-key')
        $cited.Count | Should -Be 1
        $cited[0].Start | Should -Be ((Get-Text $repo 'src/A.psm1').LastIndexOf('ignoraRiserva'))
    }
    It 'un -Nome in una stringa che e un parametro di uno script e il riferimento al parametro' {
        $repo = New-FakeRepo @{ 'src/S.ps1' = 'param([switch]$Apri) $Apri'; 'tests/S.Tests.ps1' = '$a | Should -Contain ''-Apri''' }
        $files = @((Join-Path $repo 'src/S.ps1'), (Join-Path $repo 'tests/S.Tests.ps1'))
        $found = @(Get-PowerShellOccurrences $files[1] 'tests/S.Tests.ps1' (Get-RepoDefinitions $files) | Where-Object Detail -eq 'string-dash-parameter')
        @($found.Name) | Should -Be @('-Apri')
    }
    It 'una variabile col $ protetto in uno script scritto in una stringa (con param) e un parametro se ne ha il nome; $expand e un testo senza param no' {
        $repo = New-FakeRepo @{ 'src/S.ps1' = 'param([switch]$Regole) $Regole'; 'tests/S.Tests.ps1' = '$f = "param([switch]`$Regole) `"R=`$Regole`" `$expand"; $t = "il `$Regole passa com e"' }
        $files = @((Join-Path $repo 'src/S.ps1'), (Join-Path $repo 'tests/S.Tests.ps1'))
        $found = @(Get-PowerShellOccurrences $files[1] 'tests/S.Tests.ps1' (Get-RepoDefinitions $files) | Where-Object Detail -eq 'escaped-variable')
        @($found.Name) | Should -Be @('Regole', 'Regole')
        @($found.Kind | Select-Object -Unique) | Should -Be @('parameter')
    }
    It 'una chiave tra apici in una tabella e un dato, non un nome; senza apici e una chiave' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$p = @{ ''vista'' = 1; vista = 2 }' }
        $file = Join-Path $repo 'src/A.psm1'
        $all = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Name -eq 'vista')
        $all.Count | Should -Be 1
        $all[0].Kind | Should -Be 'key'
        $all[0].Start | Should -Be ((Get-Text $repo 'src/A.psm1').IndexOf('vista = 2'))
    }
    It 'i titoli di colonna e le classi delle celle della pagina sono testo' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$x.Ruolo; $x.nome; Format-Tabella @(''Ruolo'', ''Id'') $r; Format-Cella $v ''nome''; Get-Campo $x ''Ruolo''' }
        $file = Join-Path $repo 'src/A.psm1'
        $flags = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Kind -eq 'flag')
        @($flags | ForEach-Object Context) | Should -Be @('Get-Campo')
    }
    It 'una riga di codice in una stringa che chiama una funzione del repo: funzione e variabili seguono il dizionario; un testo con $ no' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Get-Stato($Percorso) { }; $v = ''$imp = Get-Stato $Percorso''; $w = ''costa $5 e $imp''' }
        $file = Join-Path $repo 'src/A.psm1'
        $text = Get-Text $repo 'src/A.psm1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'code-in-string')
        @($found | ForEach-Object { "$($_.Kind):$($_.Name)" }) | Should -Be @('variable:imp', 'function:Get-Stato', 'parameter:Percorso')
        foreach ($o in $found) { $text.Substring($o.Start, $o.Length) | Should -BeExactly $o.Name }
    }
    It 'le stringhe di un attesa sui nomi di un oggetto (.Keys, .PSObject.Properties.Name) sono nomi di chiave; altrove no' {
        $repo = New-FakeRepo @{ 'tests/A.Tests.ps1' = '$c = @{ ramo = 1; ultimoRuolo = 2 }; ($c.Keys | Sort-Object) | Should -Be (@(''ramo'', ''ultimoRuolo'') | Sort-Object); $o.PSObject.Properties.Name | Should -Contain ''ramo''; $x | Should -Be ''ramo''' }
        $file = Join-Path $repo 'tests/A.Tests.ps1'
        $found = @(Get-PowerShellOccurrences $file 'tests/A.Tests.ps1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Detail -eq 'embedded-json-key' })
        @($found.Name) | Should -Be @('ramo', 'ultimoRuolo', 'ramo')
    }
    It 'uno script in una stringa espandibile: la funzione del repo e il suo -Parametro seguono il dizionario, $(...) no' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Enter-Giro($Nome) { }; function Riga { }; $p = "Import-Module ''$m''; if (Enter-Giro -Nome ''$($x.Nome)'') { 1 }"; $t = "Riga $_"; $u = "Riga $x scritta; PR $y"' }
        $file = Join-Path $repo 'src/A.psm1'
        $text = Get-Text $repo 'src/A.psm1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'code-in-string')
        @($found | ForEach-Object { "$($_.Kind):$($_.Name)" }) | Should -Be @('function:Enter-Giro', 'parameter:Nome')
        foreach ($o in $found) { $text.Substring($o.Start, $o.Length) | Should -BeExactly $o.Name }
    }
    It 'uno script in una stringa con il $ protetto: i nomi di funzione del repo tra apici lo seguono' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Add-RevNostra { }; $c = "$i; foreach (`$f in ''Add-RevNostra'', ''Get-Altro'') { Get-Command `$f }"' }
        $file = Join-Path $repo 'src/A.psm1'
        $text = Get-Text $repo 'src/A.psm1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'code-in-string')
        @($found.Name) | Should -Be @('Add-RevNostra')
        $text.Substring($found[0].Start, $found[0].Length) | Should -BeExactly 'Add-RevNostra'
    }
    It 'un segnaposto __stato__ in una stringa, anche in un here-string, e l identificatore di stato' {
        $repo = New-FakeRepo @{ 'tests/A.Tests.ps1' = "`$j = @'`n{ `"s`": `"__nuova__`", `"t`": `"__altro__`" }`n'@" }
        $file = Join-Path $repo 'tests/A.Tests.ps1'
        New-Item -ItemType Directory (Join-Path $repo 'config') -Force | Out-Null
        Set-Content (Join-Path $repo 'config/stati.json') '{ "nuova": {} }'
        $found = @(Get-PowerShellOccurrences $file 'tests/A.Tests.ps1' (Get-RepoDefinitions @($file)) | Where-Object Name -eq 'nuova')
        $found.Count | Should -Be 1
        (Get-Text $repo 'tests/A.Tests.ps1').Substring($found[0].Start - 2, 9) | Should -BeExactly '__nuova__'
    }
    It 'un elenco di soli nomi di chiave con un nome composto: anche la parola sola e un nome; senza composto no' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$a = @{ Perche = 1; PercheNonAgenti = 2; Altro = 3 }; foreach ($k in ''Perche'', ''PercheNonAgenti'') { }; $b = ''Perche'', ''Altro''' }
        $file = Join-Path $repo 'src/A.psm1'
        $found = @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'embedded-json-key')
        @($found.Name) | Should -Be @('Perche', 'PercheNonAgenti')
    }
    It 'uno stato dentro un testo senza spazi e un pezzo di codice; attaccato a un trattino e un identificativo composto e resta' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$r = ''^(nuova|pronto)$''; $s = ''sid-nuova''; $c = ''chiusura-32-nuova''' }
        $file = Join-Path $repo 'src/A.psm1'
        New-Item -ItemType Directory (Join-Path $repo 'config') -Force | Out-Null
        Set-Content (Join-Path $repo 'config/stati.json') '{ "nuova": {}, "pronto": {} }'
        @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object Detail -eq 'state-id-token' | ForEach-Object Name) | Should -Be @('nuova', 'pronto')
    }
    It 'l indice di $Matches e di .Groups e il nome di un gruppo della regex, non una chiave' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$t = @{ resto = 1 }; $t[''resto'']; if ($x -match ''(?<resto>.*)'') { $Matches[''resto''] }; $m.Groups[''resto'']' }
        $file = Join-Path $repo 'src/A.psm1'
        @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Name -eq 'resto' -and $_.Detail -eq 'index-key' }).Count | Should -Be 1
    }
    It 'il motivo di un lancio che coincide con un identificatore di stato resta un valore' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = '$x = @{ Motivo = ''nuova'' }; $y = @{ Stato = ''nuova'' }; $a.Motivo | Should -Be ''nuova''' }
        $file = Join-Path $repo 'src/A.psm1'
        New-Item -ItemType Directory (Join-Path $repo 'config') -Force | Out-Null
        Set-Content (Join-Path $repo 'config/stati.json') '{ "nuova": {} }'
        @(Get-PowerShellOccurrences $file 'src/A.psm1' (Get-RepoDefinitions @($file)) | Where-Object { $_.Detail -eq 'state-id' }).Count | Should -Be 1
    }
    It 'le variabili automatiche e le unita di PowerShell non si estraggono' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = '$null = $env:PATH; $_ ; $true; $PSScriptRoot' }
        $file = Join-Path $repo 'src/A.ps1'
        @(Get-PowerShellOccurrences $file 'src/A.ps1' (Get-RepoDefinitions @($file)) | Where-Object Kind -eq 'variable').Count | Should -Be 0
    }
}

Describe 'IdentifierScan: JavaScript' {
    It 'prende gli identificatori e salta stringhe, commenti ed espressioni regolari' {
        $repo = New-FakeRepo @{ 'src/a.js' = "// commento ciao`nvar gatto = 'ciao gatto'; var r = /gatto/g; /* gatto */ x.gatto = gatto;" }
        $occ = @(Get-JavaScriptOccurrences (Join-Path $repo 'src/a.js') 'src/a.js' | Where-Object Name -eq 'gatto')
        $occ.Count | Should -Be 3     # dichiarazione, proprieta' e uso
        ($occ | Where-Object Detail -eq 'property').Count | Should -Be 1
    }
}

Describe 'Invoke-Rename: applicazione' {
    BeforeEach {
        $script:Repo = New-FakeRepo @{ 'src/Mod.psm1' = $script:Module; 'src/doc.md' = 'Get-Stato resta nei documenti' }
        $script:Dict = Join-Path $script:Repo 'dictionary.csv'
        $script:Rows = @(
            @{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }
            @{ Kind = 'function'; Name = 'Read-Tutto'; English = '=' }
            @{ Kind = 'parameter'; Name = 'Percorso'; English = 'Path' }
            @{ Kind = 'parameter'; Name = 'Tentativi'; English = 'Attempts' }
            @{ Kind = 'variable'; Name = 'esito'; English = 'outcome' }
            @{ Kind = 'key'; Name = 'ultimoControllo'; English = 'lastCheck' }
        )
        Write-Dictionary $script:Dict $script:Rows
    }

    It 'senza -Apply non scrive niente' {
        $before = Get-Text $script:Repo 'src/Mod.psm1'
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict }
        $r.Code | Should -Not -Be 1
        Get-Text $script:Repo 'src/Mod.psm1' | Should -BeExactly $before
    }
    It 'rinomina definizione, chiamate, riferimenti, parametri, variabili e chiavi' {
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        $text = Get-Text $script:Repo 'src/Mod.psm1'
        $text | Should -Match 'function Get-State \{'
        $text | Should -Match 'param\(\[string\]\$Path, \[int\]\$Attempts = 3\)'
        $text | Should -Match '\$outcome = @\{ lastCheck = 1 \}'
        $text | Should -Match 'Get-State -Path \$Path -Attempts 2'
        $text | Should -Match 'Export-ModuleMember -Function Get-State, Read-Tutto'
        $text | Should -Match '\$outcome\.lastCheck'
        $text | Should -Not -Match 'Percorso|Tentativi|esito|ultimoControllo'
    }
    It 'il codice rinominato e ancora PowerShell valido e fa la stessa cosa' {
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        $errors = $null
        [Management.Automation.Language.Parser]::ParseInput((Get-Text $script:Repo 'src/Mod.psm1'), [ref]$null, [ref]$errors) | Out-Null
        $errors.Count | Should -Be 0
    }
    It 'i documenti non si toccano' {
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        Get-Text $script:Repo 'src/doc.md' | Should -BeExactly 'Get-Stato resta nei documenti'
    }
    It 'mantiene l iniziale maiuscola o minuscola dell occorrenza per variabili e parametri' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = 'param([string]$Stato) $stato; $STATO' }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'parameter'; Name = 'Stato'; English = 'state' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        Get-Text $repo 'src/A.ps1' | Should -BeExactly 'param([string]$State) $state; $State'
    }
    It 'conserva il BOM e i fine riga del file' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = '' }
        $path = Join-Path $repo 'src/A.ps1'
        [IO.File]::WriteAllText($path, "`$stato = 1`r`n`$stato`r`n", [Text.UTF8Encoding]::new($true))
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'variable'; Name = 'stato'; English = 'state' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[0..2] | Should -Be @(0xEF, 0xBB, 0xBF)
        [Text.Encoding]::UTF8.GetString($bytes) | Should -Match "state = 1`r`n.state`r`n"
    }
    It '-Kind limita l applicazione ai tipi dati' {
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true; Kind = @('function') } | Out-Null
        $text = Get-Text $script:Repo 'src/Mod.psm1'
        $text | Should -Match 'function Get-State \{'
        $text | Should -Match '\$Percorso'
    }
    It '-Path limita l applicazione ai file dati' {
        $repo = New-FakeRepo @{ 'src/A.ps1' = '$stato = 1'; 'src/B.ps1' = '$stato = 2' }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'variable'; Name = 'stato'; English = 'state' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true; Path = @('src/A.ps1') } | Out-Null
        Get-Text $repo 'src/A.ps1' | Should -BeExactly '$state = 1'
        Get-Text $repo 'src/B.ps1' | Should -BeExactly '$stato = 2'
    }
    It 'rinomina gli identificatori JavaScript fuori da stringhe e commenti' {
        $repo = New-FakeRepo @{ 'src/a.js' = "var gatto = 'gatto'; // gatto`nx.gatto = gatto;" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'js'; Name = 'gatto'; English = 'cat' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        Get-Text $repo 'src/a.js' | Should -BeExactly "var cat = 'gatto'; // gatto`nx.cat = cat;"
    }
    It 'una riga string rinomina la stringa solo nel file elencato' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-Stato { 1 }`n`$n = 'Get-Stato'"; 'src/B.psm1' = "`$n = 'Get-Stato'" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = 'Get-State'; File = 'src/A.psm1' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = '='; File = 'src/B.psm1' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        Get-Text $repo 'src/A.psm1' | Should -Match "'Get-State'"
        Get-Text $repo 'src/B.psm1' | Should -Match "'Get-Stato'"
    }
}

Describe 'Invoke-Rename: decisioni per singola occorrenza (string-occurrences.csv)' {
    BeforeEach {
        $script:Repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-Stato { 1 }`n`$a = 'Get-Stato'`n`$b = 'Get-Stato'" }
        $script:Dict = Join-Path $script:Repo 'dictionary.csv'
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = 'Get-State'; File = 'src/A.psm1' })
    }
    It 'una riga dice = per una occorrenza sola: le altre della stessa riga string cambiano' {
        "File,Line,Name,English,Reason`nsrc/A.psm1,3,Get-Stato,=,e un valore`n" | Set-Content -LiteralPath (Join-Path $script:Repo 'string-occurrences.csv') -Encoding utf8
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        $righe = (Get-Text $script:Repo 'src/A.psm1') -split "`r?`n"
        $righe[1] | Should -Match "'Get-State'"
        $righe[2] | Should -Match "'Get-Stato'"
    }
    It 'una riga con un nome diverso rinomina solo quella occorrenza' {
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = '='; File = 'src/A.psm1' })
        "File,Line,Name,English,Reason`nsrc/A.psm1,2,Get-Stato,Get-State,e una chiave`n" | Set-Content -LiteralPath (Join-Path $script:Repo 'string-occurrences.csv') -Encoding utf8
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        $righe = (Get-Text $script:Repo 'src/A.psm1') -split "`r?`n"
        $righe[1] | Should -Match "'Get-State'"
        $righe[2] | Should -Match "'Get-Stato'"
    }
    It 'riga#n decide per la n-esima occorrenza della riga: la stessa parola come chiave e come testo' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "function Get-Stato { 1 }`n`$a = @('Get-Stato', 'Get-Stato')" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = 'Get-State'; File = 'src/A.psm1' })
        "File,Line,Name,English,Reason`nsrc/A.psm1,2#2,Get-Stato,=,la seconda e un testo`n" | Set-Content -LiteralPath (Join-Path $repo 'string-occurrences.csv') -Encoding utf8
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        ((Get-Text $repo 'src/A.psm1') -split "`r?`n")[1] | Should -BeExactly "`$a = @('Get-State', 'Get-Stato')"
    }
    It 'una riga vale anche per un indice tra apici: la tabella indicizzata da un testo resta, la chiave omonima dello stesso file cambia' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "`$x.Nome`n`$t['Nome']" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'key'; Name = 'Nome'; English = 'Name' })
        "File,Line,Name,English,Reason`nsrc/A.psm1,2,Nome,=,titolo di una sezione`n" | Set-Content -LiteralPath (Join-Path $repo 'string-occurrences.csv') -Encoding utf8
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        (Get-Text $repo 'src/A.psm1') -split "`r?`n" | Should -Be @('$x.Name', "`$t['Nome']")
    }
    It 'il nome di una funzione del repo in un JSON di config segue la funzione' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Get-Stato { 1 }'; 'config/grafo.json' = '{ "origini": { "Get-Stato": ["x"] }, "altro": "Get-Nulla" }' }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        Get-Text $repo 'config/grafo.json' | Should -BeExactly '{ "origini": { "Get-State": ["x"] }, "altro": "Get-Nulla" }'
    }
    It 'riga#n vale anche per una chiave di tabella: la prima e un valore (esito), la seconda un campo' {
        $repo = New-FakeRepo @{ 'src/A.psm1' = "`$c = @{ errore = @{ errore = 1 } }" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'key'; Name = 'errore'; English = 'error' })
        "File,Line,Name,English,Reason`nsrc/A.psm1,1#1,errore,=,esito`n" | Set-Content -LiteralPath (Join-Path $repo 'string-occurrences.csv') -Encoding utf8
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; Apply = $true } | Out-Null
        Get-Text $repo 'src/A.psm1' | Should -BeExactly '$c = @{ errore = @{ error = 1 } }'
    }
    It 'una riga che non corrisponde a nessuna occorrenza e un problema' {
        "File,Line,Name,English,Reason`nsrc/A.psm1,9,Get-Stato,=,riga che non c e`n" | Set-Content -LiteralPath (Join-Path $script:Repo 'string-occurrences.csv') -Encoding utf8
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; CheckOnly = $true }
        $r.Code | Should -Not -Be 0
        $r.Output | Should -Match 'che non c.e'
    }
}

Describe 'Invoke-Rename: controllo del dizionario' {
    BeforeEach {
        $script:Repo = New-FakeRepo @{ 'src/Mod.psm1' = "function Get-Stato { param(`$Percorso, `$Path) `$Percorso; `$Path; `$n = 'Get-Stato' }" }
        $script:Dict = Join-Path $script:Repo 'dictionary.csv'
    }
    It 'una riga senza traduzione e un problema' {
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = '' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; CheckOnly = $true }
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'senza traduzione'
    }
    It 'due nomi che diventano uguali nello stesso livello sono un problema' {
        Write-Dictionary $script:Dict @(@{ Kind = 'parameter'; Name = 'Percorso'; English = 'Path' }, @{ Kind = 'parameter'; Name = 'Path'; English = '=' }, @{ Kind = 'function'; Name = 'Get-Stato'; English = '=' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; CheckOnly = $true }
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'collisione'
    }
    It 'due funzioni che diventano uguali sono un problema' {
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = "function Get-Uno { 1 }`nfunction Get-Due { 2 }" }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Uno'; English = 'Get-One' }, @{ Kind = 'function'; Name = 'Get-Due'; English = 'Get-One' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; CheckOnly = $true }
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'doppione fra funzioni'
    }
    It 'un nome riservato di PowerShell e un problema' {
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = 'function Get-X { param($Elenco, $Stato) $Elenco; $Stato }' }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-X'; English = '=' }, @{ Kind = 'parameter'; Name = 'Elenco'; English = 'args' }, @{ Kind = 'parameter'; Name = 'Stato'; English = 'Verbose' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; CheckOnly = $true }
        $r.Code | Should -Be 1
        ($r.Output -split "`n" | Where-Object { $_ -match 'riservato' }).Count | Should -Be 2
    }
    It 'una funzione caricata nella sessione da un altro repo non e un comando di PowerShell: il controllo non dipende da cosa e caricato' {
        function global:Get-State { 'caricata da un repo' }
        try {
            $dict = Join-Path $script:Repo 'dizionario-sessione.csv'
            Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' })
            $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $dict; CheckOnly = $true }
            $r.Output | Should -Not -Match 'comando di PowerShell'
        }
        finally { Remove-Item function:global:Get-State -ErrorAction SilentlyContinue }
    }
    It 'una funzione che prende il nome di un comando di PowerShell e un problema' {
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = 'function Get-Tabella { 1 }' }
        $dict = Join-Path $repo 'dictionary.csv'
        Write-Dictionary $dict @(@{ Kind = 'function'; Name = 'Get-Tabella'; English = 'Get-ChildItem' })
        (Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $repo; DictionaryPath = $dict; CheckOnly = $true }).Code | Should -Be 1
    }
    It 'una stringa uguale a un nome che cambia chiede una decisione nel dizionario' {
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'parameter'; Name = 'Percorso'; English = 'Location' }, @{ Kind = 'parameter'; Name = 'Path'; English = '=' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; CheckOnly = $true }
        $r.Code | Should -Be 1
        $r.Output | Should -Match "segnalazione senza decisione: string-function-name 'Get-Stato'"
    }
    It 'con la decisione scritta e un dizionario valido' {
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = 'Get-State' }, @{ Kind = 'string'; Name = 'Get-Stato'; English = '='; File = 'src/Mod.psm1' }, @{ Kind = 'parameter'; Name = 'Percorso'; English = 'Location' }, @{ Kind = 'parameter'; Name = 'Path'; English = '=' })
        $r = Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; CheckOnly = $true }
        $r.Code | Should -Be 0
    }
    It 'con un problema nel dizionario non scrive niente neanche con -Apply' {
        $before = Get-Text $script:Repo 'src/Mod.psm1'
        Write-Dictionary $script:Dict @(@{ Kind = 'function'; Name = 'Get-Stato'; English = '' })
        Invoke-Tool 'Invoke-Rename.ps1' @{ Root = $script:Repo; DictionaryPath = $script:Dict; Apply = $true } | Out-Null
        Get-Text $script:Repo 'src/Mod.psm1' | Should -BeExactly $before
    }
}

Describe 'Export-Identifiers' {
    BeforeAll {
        $script:Lexicon = @'
Word,English,Scope
stato,state,
percorso,path,
tentativi,attempts,
ultimo,last,
controllo,check,
porta,port,
porta,door,js
'@
    }
    BeforeEach {
        $script:Repo = New-FakeRepo @{ 'src/Mod.psm1' = $script:Module; 'src/a.js' = 'var porta = 1;' }
        $script:Dict = Join-Path $script:Repo 'dictionary.csv'
        $script:Lex = Join-Path $script:Repo 'lexicon.csv'
        $script:Words = Join-Path $script:Repo 'english-words.txt'
        $script:Over = Join-Path $script:Repo 'overrides.csv'
        [IO.File]::WriteAllText($script:Lex, $script:Lexicon)
        [IO.File]::WriteAllText($script:Words, "string`nint`nget`nread`nwrite`noutput`nstate`npath`n")
        [IO.File]::WriteAllText($script:Over, "Name,English,Kinds,Reason`n")
        $script:Arguments = @{ Root = $script:Repo; DictionaryPath = $script:Dict; LexiconPath = $script:Lex; EnglishWordsPath = $script:Words; OverridesPath = $script:Over }
    }

    It 'propone la traduzione dal lessico e ordina le parole all inglese' {
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        $rows = Import-Csv -LiteralPath $script:Dict
        ($rows | Where-Object { $_.Kind -eq 'function' -and $_.Name -eq 'Get-Stato' }).English | Should -BeExactly 'Get-State'
        ($rows | Where-Object { $_.Kind -eq 'parameter' -and $_.Name -eq 'Percorso' }).English | Should -BeExactly 'Path'
        ($rows | Where-Object { $_.Kind -eq 'key' -and $_.Name -eq 'ultimoControllo' }).English | Should -BeExactly 'lastCheck'
    }
    It 'un nome gia inglese resta com e' {
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = 'function Get-State { param($Path) $Path }' }
        $arguments = $script:Arguments.Clone(); $arguments.Root = $repo; $arguments.DictionaryPath = Join-Path $repo 'd.csv'
        Invoke-Tool 'Export-Identifiers.ps1' $arguments | Out-Null
        (Import-Csv -LiteralPath (Join-Path $repo 'd.csv') | Where-Object { $_.Kind -eq 'function' -and $_.Name -eq 'Get-State' }).English | Should -BeExactly '='
    }
    It 'le regole d ordine e delle preposizioni: unita in fondo, plurale, per/senza/al/da, attesa = hold, etichetta A' {
        $lexicon = "Word,English,Scope`nminuti,minutes,`nintervallo,interval,`nultima,last,`nruolo,role,`nrisposta,answer,`ncausa,cause,`ngiorni,days,`nfa,ago,`nattesa,hold,`ngiro,cycle,`nlancio,launch,`nassegnata,assigned,`ncreata,created,`nrepo,repo,`nerrori,errors,`n"
        [IO.File]::WriteAllText($script:Lex, $lexicon)
        [IO.File]::WriteAllText($script:Words, "area`ntest`nget`nstate`ncard`nrepo`n")
        $names = 'minutiIntervallo', 'ultimaPerRuolo', 'erroriPerRepo', 'senzaCausa', 'senzaRisposta', 'giorniFa', 'inAttesa', 'inAttesaPer', 'giroAlLancio', 'AreaA', 'assegnataA', 'creataDa'
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = "function Get-Test { `$x = @{ $((($names | ForEach-Object { "$_ = 1" }) -join '; ')) }; `$x }" }
        $arguments = $script:Arguments.Clone(); $arguments.Root = $repo; $arguments.DictionaryPath = Join-Path $repo 'd.csv'
        Invoke-Tool 'Export-Identifiers.ps1' $arguments | Out-Null
        $english = @{}; foreach ($row in Import-Csv -LiteralPath (Join-Path $repo 'd.csv') | Where-Object { $_.Kind -eq 'key' }) { $english[$row.Name] = $row.English }
        $english['minutiIntervallo'] | Should -BeExactly 'intervalMinutes'      # l'unita' sta in fondo
        $english['ultimaPerRuolo'] | Should -BeExactly 'lastByRole'             # per distributivo = By
        $english['erroriPerRepo'] | Should -BeExactly 'errorsByRepo'            # il plurale si tiene
        $english['senzaCausa'] | Should -BeExactly 'withoutCause'               # senza = Without
        $english['senzaRisposta'] | Should -BeExactly 'withoutAnswer'
        $english['giorniFa'] | Should -BeExactly 'daysAgo'
        $english['inAttesa'] | Should -BeExactly 'onHold'                       # attesa = hold, inAttesa = OnHold
        $english['inAttesaPer'] | Should -BeExactly 'onHoldFor'
        $english['giroAlLancio'] | Should -BeExactly 'cycleAtLaunch'            # al davanti a un momento = At
        $english['AreaA'] | Should -BeExactly '='                               # la A e' un'etichetta, non la preposizione
        $english['assegnataA'] | Should -BeExactly 'assignedTo'                 # dopo un participio e' la preposizione
        $english['creataDa'] | Should -BeExactly 'createdBy'                    # da dopo un participio = By
    }
    It 'gli identificatori di stato di config/stati.json si traducono dalla tabella, come chiavi, come stringhe e come valori dei JSON' {
        $repo = New-FakeRepo @{
            'src/Mod.psm1' = "function Get-Test { `$s = @{ pronto = 1 }; if (`$x -eq 'pronto') { `$s.pronto }; `$r = '^(pronto|bozza)`$'; 'la card e pronta' }"
            'config/stati.json' = '{ "pronto": "Ready", "bozza": "Draft" }'
            'config/grafo.json' = '{ "da": "bozza", "a": "pronto" }'
        }
        [IO.File]::WriteAllText((Join-Path $repo 'state-ids.csv'), "Name,English`npronto,readyToDevelop`nbozza,draft`n")
        $arguments = $script:Arguments.Clone(); $arguments.Root = $repo; $arguments.DictionaryPath = Join-Path $repo 'd.csv'; $arguments.StateIdsPath = Join-Path $repo 'state-ids.csv'
        Invoke-Tool 'Export-Identifiers.ps1' $arguments | Out-Null
        $rows = Import-Csv -LiteralPath (Join-Path $repo 'd.csv')
        ($rows | Where-Object { $_.Kind -eq 'key' -and $_.Name -eq 'pronto' }).English | Should -BeExactly 'readyToDevelop'
        ($rows | Where-Object { $_.Kind -eq 'json-key' -and $_.Name -eq 'bozza' -and $_.File -eq 'config/grafo.json' }).English | Should -BeExactly 'draft'
        $string = $rows | Where-Object { $_.Kind -eq 'string' -and $_.Name -eq 'pronto' -and $_.File -eq 'src/Mod.psm1' }
        $string.English | Should -BeExactly 'readyToDevelop'
        $string.Count | Should -Be 2           # il valore intero e la parola dentro l'espressione regolare; il testo con spazi non si tocca
        $string.Flags | Should -Match 'basis:state-id'
    }
    It 'un override con Files vale solo in quei file (Gesto: azione manuale o rimedio)' {
        [IO.File]::WriteAllText($script:Over, "Name,English,Kinds,Reason,Files`nGesto,Remedy,""variable,parameter"",rimedio,src/B.psm1`n")
        [IO.File]::WriteAllText($script:Lex, "Word,English,Scope`ngesto,manualAction,`n")
        $repo = New-FakeRepo @{ 'src/A.psm1' = 'function Get-State($Gesto) { $Gesto }'; 'src/B.psm1' = 'function Read-State($Gesto) { $Gesto }' }
        $arguments = $script:Arguments.Clone(); $arguments.Root = $repo; $arguments.DictionaryPath = Join-Path $repo 'd.csv'
        Invoke-Tool 'Export-Identifiers.ps1' $arguments | Out-Null
        $rows = Import-Csv -LiteralPath (Join-Path $repo 'd.csv') | Where-Object { $_.Kind -in 'parameter', 'variable' -and $_.Name -eq 'Gesto' }
        ($rows | Where-Object { -not $_.File } | Select-Object -First 1).English | Should -BeExactly 'ManualAction'
        ($rows | Where-Object { $_.File -eq 'src/B.psm1' }).English | Should -BeExactly 'Remedy'
        $apply = @{ Root = $repo; DictionaryPath = Join-Path $repo 'd.csv'; Apply = $true }
        Invoke-Tool 'Invoke-Rename.ps1' $apply | Out-Null
        (Get-Content -LiteralPath (Join-Path $repo 'src/A.psm1') -Raw) | Should -Match 'ManualAction'
        (Get-Content -LiteralPath (Join-Path $repo 'src/B.psm1') -Raw) | Should -Match 'Remedy'
    }
    It 'in un nome di funzione il verbo e il nome partono con la maiuscola, anche dopo un trattino' {
        [IO.File]::WriteAllText($script:Lex, "Word,English,Scope`nattesa,hold,`nultima,last,`n")
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = 'function Get-UltimaAttesa { 1 }' }
        $arguments = $script:Arguments.Clone(); $arguments.Root = $repo; $arguments.DictionaryPath = Join-Path $repo 'd.csv'
        Invoke-Tool 'Export-Identifiers.ps1' $arguments | Out-Null
        (Import-Csv -LiteralPath (Join-Path $repo 'd.csv') | Where-Object { $_.Kind -eq 'function' }).English | Should -BeExactly 'Get-LastHold'
    }
    It 'una parola che il lessico non conosce lascia la riga senza traduzione e la segnala' {
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        $row = Import-Csv -LiteralPath $script:Dict | Where-Object { $_.Kind -eq 'function' -and $_.Name -eq 'Read-Tutto' }
        $row.English | Should -BeNullOrEmpty
        $row.Flags | Should -Match 'unknown:tutto'
    }
    It 'il lessico per i JavaScript ha la precedenza sul lessico generale' {
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        (Import-Csv -LiteralPath $script:Dict | Where-Object { $_.Kind -eq 'js' -and $_.Name -eq 'porta' }).English | Should -BeExactly 'door'
    }
    It 'rigenerando conserva le traduzioni gia scritte a mano' {
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        $rows = Import-Csv -LiteralPath $script:Dict
        ($rows | Where-Object { $_.Kind -eq 'function' -and $_.Name -eq 'Read-Tutto' }).English = 'Read-Everything'
        $rows | Export-Csv -LiteralPath $script:Dict -Encoding utf8
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        (Import-Csv -LiteralPath $script:Dict | Where-Object { $_.Kind -eq 'function' -and $_.Name -eq 'Read-Tutto' }).English | Should -BeExactly 'Read-Everything'
    }
    It 'una scelta in overrides.csv vale al posto della proposta' {
        [IO.File]::WriteAllText($script:Over, "Name,English,Kinds,Reason`nPercorso,Location,parameter,prova`n")
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        (Import-Csv -LiteralPath $script:Dict | Where-Object { $_.Kind -eq 'parameter' -and $_.Name -eq 'Percorso' }).English | Should -BeExactly 'Location'
    }
    It 'una chiave lasciata com e resta com e anche citata in un messaggio, non prende il nome del parametro omonimo' {
        Set-Content -LiteralPath (Join-Path $script:Repo 'src/B.psm1') -Value "function Get-X(`$stato) { `$stato }`n`$t = @{ stato = 1 }`nthrow `"manca 'stato'`""
        git -C $script:Repo add -A
        [IO.File]::WriteAllText($script:Over, "Name,English,Kinds,Reason`nstato,=,key,prova`n")
        Invoke-Tool 'Export-Identifiers.ps1' $script:Arguments | Out-Null
        $rows = Import-Csv -LiteralPath $script:Dict
        ($rows | Where-Object { $_.Kind -eq 'parameter' -and $_.Name -eq 'stato' }).English | Should -BeExactly 'state'
        ($rows | Where-Object { $_.Kind -eq 'embedded-key' -and $_.Name -eq 'stato' -and $_.File -eq 'src/B.psm1' }).English | Should -BeExactly '='
    }
    It '-Check elenca i nomi con parole italiane del lessico ed esce con 1' {
        $r = Invoke-Tool 'Export-Identifiers.ps1' ($script:Arguments + @{ Check = $true })
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'Get-Stato'
    }
    It '-Check passa su un repo dove restano solo nomi inglesi' {
        $repo = New-FakeRepo @{ 'src/Mod.psm1' = 'function Get-State { param($Path) $Path }' }
        $r = Invoke-Tool 'Export-Identifiers.ps1' @{ Root = $repo; DictionaryPath = (Join-Path $repo 'd.csv'); LexiconPath = $script:Lex; EnglishWordsPath = $script:Words; OverridesPath = $script:Over; Check = $true }
        $r.Code | Should -Be 0
    }
}

Describe 'Il dizionario in tools/rename' {
    BeforeAll {
        $script:Rows = @(Import-Csv -LiteralPath (Join-Path $script:Tools 'dictionary.csv') -Encoding utf8)
    }
    It 'ogni riga ha una traduzione o il segno di lasciarla com e' {
        @($script:Rows | Where-Object { -not $_.English }).Count | Should -Be 0
    }
    It 'non ha due righe per lo stesso tipo, nome e file' {
        $keys = $script:Rows | ForEach-Object { "$($_.Kind)|$($_.Name)|$($_.File)" }
        ($keys | Group-Object -CaseSensitive | Where-Object Count -gt 1).Count | Should -Be 0
    }
    It 'i tre nomi che l aggiornamento chiama per nome sono segnati come ponti' {
        foreach ($name in 'src/Smistatore.ps1', 'src/Supervisore.ps1', 'setup/Install-Attrezzi.ps1') {
            ($script:Rows | Where-Object { $_.Kind -eq 'file' -and $_.Name -eq $name }).Flags | Should -Match 'bridge'
        }
    }
    It 'config/requisiti.json resta con il suo nome' {
        ($script:Rows | Where-Object { $_.Kind -eq 'file' -and $_.Name -eq 'config/requisiti.json' }).English | Should -BeExactly '='
    }
    It 'nessun nome inglese finisce per 2 se l italiano non finiva per una cifra' {
        $bad = @($script:Rows | Where-Object { $_.Kind -in 'function', 'parameter', 'variable', 'key', 'js', 'json-key' -and $_.English -ne '=' -and $_.English -match '[^0-9]2$' -and $_.Name -notmatch '2$' } | ForEach-Object { "$($_.Kind):$($_.Name)>$($_.English)" })
        $bad | Should -BeNullOrEmpty
    }
    It 'ogni funzione ha un verbo approvato da PowerShell e nessuna lettera minuscola dopo il trattino' {
        $approved = @(Get-Verb | ForEach-Object Verb)
        $bad = @($script:Rows | Where-Object { $_.Kind -eq 'function' } | ForEach-Object {
            $name = if ($_.English -eq '=') { $_.Name } else { $_.English }
            if ($name -match '-' -and (($name -split '-')[0] -notin $approved -or $name -cmatch '-[a-z]')) { $name }
        })
        $bad | Should -BeNullOrEmpty
    }
    It 'una chiave che e anche il nome di un parametro si traduce come il parametro, salvo le eccezioni scritte' {
        $parameters = @{}; foreach ($row in $script:Rows | Where-Object { $_.Kind -eq 'parameter' }) { $parameters[$row.Name.ToLowerInvariant()] = $row.English.ToLowerInvariant() }
        $known = 'attiva', 'attive', 'errore', 'inizio'   # attiva/attive: concetti diversi; errore: $Error
        $bad = @($script:Rows | Where-Object { $_.Kind -eq 'key' -and $_.English -ne '=' -and $parameters.ContainsKey($_.Name.ToLowerInvariant()) -and $_.Name.ToLowerInvariant() -notin $known -and $parameters[$_.Name.ToLowerInvariant()] -ne '=' -and $parameters[$_.Name.ToLowerInvariant()] -ne $_.English.ToLowerInvariant() } | ForEach-Object { "$($_.Name)>$($_.English) (parametro: $($parameters[$_.Name.ToLowerInvariant()]))" })
        $bad | Should -BeNullOrEmpty
    }
    It 'uno stesso nome italiano ha una traduzione sola in tutti i tipi, salvo gli omonimi scritti' {
        # omonimi: concetti diversi con lo stesso nome (decisi leggendo il codice); gesto ha due sensi per file; a/da sono preposizioni solo nelle chiavi
        $known = 'imposta', 'storia', 'voce', 'a', 'da', 'attiva', 'attive', 'errore', 'gesto', 'aperto', 'nuovo', 'rel', 'trovata'
        $byName = @{}
        foreach ($row in $script:Rows | Where-Object { $_.Kind -in 'function', 'variable', 'parameter', 'key', 'json-key', 'embedded-key' -and $_.English -ne '=' -and $_.Flags -notmatch 'state-id' }) {
            $k = $row.Name.ToLowerInvariant()
            if (-not $byName.ContainsKey($k)) { $byName[$k] = [System.Collections.Generic.HashSet[string]]::new() }
            [void]$byName[$k].Add($row.English.ToLowerInvariant())
        }
        $bad = @($byName.Keys | Where-Object { $_ -notin $known -and $byName[$_].Count -gt 1 } | ForEach-Object { "$_ > $($byName[$_] -join ' / ')" })
        $bad | Should -BeNullOrEmpty
    }
    It 'in prova e sempre InTrial, in corso sempre InProgress e un limite per repo conta piu card' {
        $english = @{}; foreach ($row in $script:Rows | Where-Object { $_.Kind -in 'function', 'variable', 'parameter', 'key' }) { $english[$row.Name] = $row.English }
        $english['Get-RifInProva'] | Should -Be 'Get-TrialRef'
        $english['LezioniInProva'] | Should -Be 'LessonsInTrial'
        $english['Get-LezioniInProvaVista'] | Should -Match 'LessonsInTrial'
        $english['New-SessioneInCorso'] | Should -Be 'New-SessionInProgress'
        $english['cardInSviluppoPerRepo'] | Should -Be 'cardsInDevelopmentPerRepo'
    }
    It 'la mappa vecchio -> nuovo di src/legacy-keys.json si genera dal dizionario: chiavi e nomi di stato, mai i ruoli' {
        $null = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'lk/src') -Force
        $root = Join-Path $TestDrive 'lk'
        & pwsh -NoProfile -File (Join-Path $script:Tools 'Export-LegacyKeys.ps1') -Root $root | Out-Null
        $LASTEXITCODE | Should -Be 0
        Import-Module (Join-Path $PSScriptRoot '../src/StoredData.psm1') -Force
        Set-LegacyKeyMapPath (Join-Path $root 'src/legacy-keys.json')
        $map = Get-LegacyKeyMap
        $expected = @($script:Rows | Where-Object { $_.Kind -in 'key', 'json-key' -and $_.English -ne '=' -and $_.English -ne $_.Name } | ForEach-Object Name | Sort-Object -Unique -CaseSensitive)
        $map.Keys.Count | Should -Be $expected.Count
        foreach ($state in Import-Csv -LiteralPath (Join-Path $script:Tools 'state-ids.csv') -Encoding utf8) { $map.Values[$state.Name] | Should -Be $state.English }
        foreach ($role in 'collaudatore', 'mentore', 'responsabile') { $map.Keys.ContainsKey($role) | Should -BeFalse }
        & pwsh -NoProfile -File (Join-Path $script:Tools 'Export-LegacyKeys.ps1') -Root $root -Check | Out-Null
        $LASTEXITCODE | Should -Be 0
        Set-LegacyKeyMapPath
    }
    It 'i ruoli e i comandi sono quelli della decisione C' {
        ($script:Rows | Where-Object { $_.Kind -eq 'role' -and $_.Name -eq 'responsabile' }).English | Should -BeExactly 'lead'
        ($script:Rows | Where-Object { $_.Kind -eq 'command' -and $_.Name -eq 'prova-umana' }).English | Should -BeExactly 'human-test'
    }
}
