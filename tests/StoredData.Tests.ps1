BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/StoredData.psm1') -Force
    # nomi inglesi qualunque: la rinomina non deve toccare questa prova
    $script:KeyMap = @{ legacyOne = 'currentOne'; LegacyTwo = 'CurrentTwo'; legacyState = 'currentState' }
    $script:ValueMap = @{ oldMode = 'newMode' }
    $script:MapFile = Join-Path $TestDrive 'legacy-keys.json'
    @{ keys = $script:KeyMap; values = $script:ValueMap } | ConvertTo-Json | Set-Content -LiteralPath $script:MapFile -Encoding utf8
}

Describe 'ConvertTo-CurrentKeys' {
    It 'una chiave vecchia di un oggetto da lo stesso valore della nuova' {
        $o = '{"legacyOne": 5, "LegacyTwo": "x"}' | ConvertFrom-Json
        $r = ConvertTo-CurrentKeys $o -KeyMap $script:KeyMap -ValueMap $script:ValueMap
        $r.currentOne | Should -Be 5
        $r.CurrentTwo | Should -Be 'x'
        $r.PSObject.Properties.Name | Should -Not -Contain 'legacyOne'
    }
    It 'cambia le chiavi a qualunque profondita, in oggetti, liste e hashtable' {
        $o = '{"list": [ {"legacyOne": 1}, {"nested": {"legacyOne": 2}} ]}' | ConvertFrom-Json -AsHashtable
        $r = ConvertTo-CurrentKeys $o -KeyMap $script:KeyMap -ValueMap $script:ValueMap
        $r.list[0].currentOne | Should -Be 1
        $r.list[1].nested.currentOne | Should -Be 2
        $r | Should -BeOfType [hashtable]
    }
    It 'un nome di stato vecchio come valore diventa quello nuovo, un altro testo no' {
        $o = '{"mode": "oldMode", "text": "oldMode e altro", "legacyState": "oldMode"}' | ConvertFrom-Json
        $r = ConvertTo-CurrentKeys $o -KeyMap $script:KeyMap -ValueMap $script:ValueMap
        $r.mode | Should -Be 'newMode'
        $r.text | Should -Be 'oldMode e altro'
        $r.currentState | Should -Be 'newMode'
    }
    It 'se c e gia la chiave nuova la vecchia si scarta' {
        $o = '{"legacyOne": 1, "currentOne": 2}' | ConvertFrom-Json
        (ConvertTo-CurrentKeys $o -KeyMap $script:KeyMap -ValueMap $script:ValueMap).currentOne | Should -Be 2
    }
    It 'conserva liste vuote, null, numeri e date' {
        $o = '{"emptyList": [], "nothing": null, "number": 3, "stamp": "2026-12-03T10:00:00Z", "pair": [1, 2]}' | ConvertFrom-Json
        $r = ConvertTo-CurrentKeys $o -KeyMap $script:KeyMap -ValueMap $script:ValueMap
        @($r.emptyList).Count | Should -Be 0
        $r.nothing | Should -BeNullOrEmpty
        $r.number | Should -Be 3
        $r.stamp | Should -BeOfType [datetime]
        @($r.pair).Count | Should -Be 2
    }
    It 'senza mappe non cambia niente' {
        $o = '{"legacyOne": 1}' | ConvertFrom-Json
        (ConvertTo-CurrentKeys $o -KeyMap @{} -ValueMap @{}).legacyOne | Should -Be 1
    }
}

Describe 'ConvertFrom-StoredJson' {
    BeforeEach { Set-LegacyKeyMapPath $script:MapFile }
    AfterAll { Set-LegacyKeyMapPath }
    It 'legge un file con le chiavi vecchie come uno con le nuove' {
        $old = '{"legacyOne": 7, "LegacyTwo": [1,2]}' | ConvertFrom-StoredJson
        $new = '{"currentOne": 7, "CurrentTwo": [1,2]}' | ConvertFrom-StoredJson
        $old.currentOne | Should -Be $new.currentOne
        @($old.CurrentTwo).Count | Should -Be 2
    }
    It 'con -AsHashtable da un hashtable con le chiavi nuove' {
        $r = '{"legacyOne": 1, "mode": "oldMode"}' | ConvertFrom-StoredJson -AsHashtable
        $r | Should -BeOfType [hashtable]
        $r['currentOne'] | Should -Be 1
        $r['mode'] | Should -Be 'newMode'
    }
    It 'una riga di registro con le chiavi vecchie si legge come una nuova' {
        $r = '{"legacyOne": "a", "LegacyTwo": 2}' | ConvertFrom-StoredJson
        $r.currentOne | Should -Be 'a'
    }
    It 'un testo non JSON fallisce come ConvertFrom-Json' {
        { 'non json' | ConvertFrom-StoredJson -ErrorAction Stop } | Should -Throw
    }
    It 'cio che si scrive dopo la lettura ha solo le chiavi nuove' {
        $r = '{"legacyOne": 1, "LegacyTwo": 2}' | ConvertFrom-StoredJson
        $written = $r | ConvertTo-Json -Compress
        $written | Should -Not -Match 'legacy'
        $written | Should -Match 'currentOne'
    }
}

Describe 'La mappa spedita in src/legacy-keys.json' {
    # La mappa si legge come la legge il modulo (System.Text.Json): ConvertFrom-Json rifiuta due chiavi che differiscono solo per le
    # maiuscole (Canale e canale), che nella mappa ci sono. Le prove per voce sotto sono vere solo se la mappa non e vuota: lo dice la prima.
    BeforeAll { Set-LegacyKeyMapPath; $script:Shipped = Get-LegacyKeyMap }
    AfterAll { Set-LegacyKeyMapPath }
    It 'non e vuota: ha le chiavi rinominate e tutti i nomi di stato di config/stati.json' {
        $states = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot '../config/stati.json') -Raw -Encoding UTF8 | ConvertFrom-Json).PSObject.Properties).Count
        $script:Shipped['Keys'].Count | Should -BeGreaterThan 0
        $script:Shipped['Values'].Count | Should -Be $states
    }
    It 'e fatta di nomi vecchi e nuovi diversi fra loro' {
        foreach ($section in 'Keys', 'Values') {
            foreach ($k in @($script:Shipped[$section].Keys)) { $script:Shipped[$section][$k] | Should -Not -BeExactly $k }
        }
    }
    It 'ogni chiave vecchia della mappa, letta da un file salvato, da quella nuova' {
        foreach ($k in @($script:Shipped['Keys'].Keys)) {
            $r = ('{' + ($k | ConvertTo-Json) + ': 1}') | ConvertFrom-StoredJson
            $r.PSObject.Properties.Name | Should -BeExactly $script:Shipped['Keys'][$k]
        }
    }
    It 'ogni nome di stato vecchio, letto come valore, da quello nuovo' {
        foreach ($k in @($script:Shipped['Values'].Keys)) {
            $r = ([pscustomobject]@{ x = $k } | ConvertTo-Json -Compress) | ConvertFrom-StoredJson
            $r.x | Should -BeExactly $script:Shipped['Values'][$k]
        }
    }
}
