BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/Impostazioni.psm1') -Force -Global
    function New-Data { $d = Join-Path $TestDrive ('dati-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null; $d }
    function Set-SettingsFile($Data, [string]$Json) { [IO.File]::WriteAllText((Join-Path $Data 'impostazioni.json'), $Json, [Text.UTF8Encoding]::new($false)) }
}

Describe 'Get-Impostazioni (D53)' {
    It 'senza il file: canale non impostato, automatico acceso, nessun override' {
        $i = Get-Settings (New-Data)
        $i.Channel | Should -BeNullOrEmpty
        $i.Automatic | Should -BeTrue
        @($i.Limits.PSObject.Properties).Count | Should -Be 0
        @($i.Supervisor.PSObject.Properties).Count | Should -Be 0
    }
    It 'legge canale, automatico e gli override delle due sezioni' {
        $d = New-Data
        Set-SettingsFile $d '{ "channel": "develop", "automaticUpdate": false, "limits": { "weeklyQuotaThreshold": 0.85 }, "supervisore": { "diagnosesPerDay": 1 } }'
        $i = Get-Settings $d
        $i.Channel | Should -Be 'develop'
        $i.Automatic | Should -BeFalse
        $i.Limits.weeklyQuotaThreshold | Should -Be 0.85
        $i.Supervisor.diagnosesPerDay | Should -Be 1
    }
    It 'rispetta ATTREZZI_DATI quando la cartella non e indicata' {
        $d = New-Data; Set-SettingsFile $d '{ "channel": "develop" }'
        $prima = $env:ATTREZZI_DATI
        try { $env:ATTREZZI_DATI = $d; (Get-Settings).Channel | Should -Be 'develop' }
        finally { $env:ATTREZZI_DATI = $prima }
    }
    It 'un canale che non e main o develop e un errore chiaro' {
        $d = New-Data; Set-SettingsFile $d '{ "channel": "release" }'
        { Get-Settings $d } | Should -Throw "*'channel' deve essere main o develop*"
    }
    It 'automaticUpdate non booleano e un errore chiaro' {
        $d = New-Data; Set-SettingsFile $d '{ "automaticUpdate": "si" }'
        { Get-Settings $d } | Should -Throw "*'automaticUpdate' deve essere vero o falso*"
    }
    It 'una sezione che non e un oggetto, o un file che non e JSON, sono errori chiari' {
        $d = New-Data; Set-SettingsFile $d '{ "limits": 3 }'
        { Get-Settings $d } | Should -Throw "*'limits' deve essere un oggetto*"
        Set-SettingsFile $d '{ non json'
        { Get-Settings $d } | Should -Throw '*non e un JSON valido*'
        Set-SettingsFile $d '[1,2]'
        { Get-Settings $d } | Should -Throw '*non e un oggetto JSON*'
    }
}

Describe 'Set-Impostazione e Add-OverrideNuovi (D53)' {
    It 'Set-Impostazione cambia una chiave e lascia il resto' {
        $d = New-Data; Set-SettingsFile $d '{ "channel": "develop", "limits": { "weeklyQuotaThreshold": 0.85 } }'
        Set-Setting -Name 'automaticUpdate' -Value $false -DataFolder $d
        $i = Get-Settings $d
        $i.Automatic | Should -BeFalse
        $i.Channel | Should -Be 'develop'
        $i.Limits.weeklyQuotaThreshold | Should -Be 0.85
    }
    It 'Set-Impostazione crea il file se non c e' {
        $d = New-Data
        Set-Setting -Name 'channel' -Value 'main' -DataFolder $d
        (Get-Settings $d).Channel | Should -Be 'main'
    }
    It 'Add-OverrideNuovi aggiunge le chiavi nuove e non sovrascrive un override gia presente' {
        $d = New-Data; Set-SettingsFile $d '{ "limits": { "weeklyQuotaThreshold": 0.9 } }'
        $added = Add-NewOverrides -Section 'limiti' -Values @{ weeklyQuotaThreshold = 0.85; quotaMarginMinutes = 7 } -DataFolder $d
        @($added) | Should -Be @('quotaMarginMinutes')
        $i = Get-Settings $d
        $i.Limits.weeklyQuotaThreshold | Should -Be 0.9
        $i.Limits.quotaMarginMinutes | Should -Be 7
    }
    It 'Add-OverrideNuovi crea la sezione se manca' {
        $d = New-Data
        [void](Add-NewOverrides -Section 'supervisore' -Values @{ diagnosesPerDay = 2 } -DataFolder $d)
        (Get-Settings $d).Supervisor.diagnosesPerDay | Should -Be 2
    }
}

Describe 'Merge-OverrideConfig, Read-ConfigConOverride e Get-ChiaviDiverse (D53)' {
    It 'le chiavi di primo livello si sostituiscono, anche con un oggetto intero' {
        $base = '{ "to": 1, "b": { "x": 1, "y": 2 } }' | ConvertFrom-Json
        $ov = '{ "b": { "x": 9 } }' | ConvertFrom-Json
        $r = Merge-OverrideConfig $base $ov 'limiti'
        $r.to | Should -Be 1
        $r.b.x | Should -Be 9
        $r.b.PSObject.Properties.Name | Should -Not -Contain 'y'
    }
    It 'una chiave che il file non ha e un errore: un refuso non passa per una chiave valida' {
        $base = '{ "to": 1 }' | ConvertFrom-Json
        { Merge-OverrideConfig $base ('{ "aa": 2 }' | ConvertFrom-Json) 'limiti' } | Should -Throw "*'limiti.aa' non esiste in config/limiti.json*"
    }
    It 'Read-ConfigConOverride legge il file della radice e applica gli override della cartella dati' {
        $root = Join-Path $TestDrive ('r-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory "$root/config" | Out-Null
        Set-Content "$root/config/limiti.json" '{ "intervalMinutes": 2, "activeSessions": 3 }'
        $d = New-Data; Set-SettingsFile $d '{ "limits": { "intervalMinutes": 9 } }'
        $c = Read-ConfigConOverride -Root $root -Name 'limiti' -DataFolder $d
        $c.intervalMinutes | Should -Be 9
        $c.activeSessions | Should -Be 3
        { Read-ConfigConOverride -Root $root -Name 'supervisore' -DataFolder $d } | Should -Throw '*mancante*'
    }
    It 'Get-ChiaviDiverse da solo le chiavi cambiate rispetto al riferimento, confrontando il JSON e non il testo' {
        $ref = '{ "to": 0.70, "b": 1, "c": { "x": 1 }, "d": true }' | ConvertFrom-Json
        $activity = '{ "to": 0.85, "b": 1.0, "c": { "x": 1 }, "d": true, "new": 5 }' | ConvertFrom-Json
        $d = Get-DifferentKeys -Current $activity -Reference $ref
        @($d.Keys) | Should -Be @('to', 'new')
        $d['to'] | Should -Be 0.85
    }
}

Describe 'Impostazioni: lettura, modifica e scrittura sono un passo solo (D53)' {
    It 'due processi che scrivono chiavi diverse insieme non si cancellano a vicenda' {
        $d = New-Data
        $module = Join-Path $PSScriptRoot '../src/Impostazioni.psm1'
        1..2 | ForEach-Object -Parallel {
            Import-Module $using:module -Force
            foreach ($i in 1..15) { Set-Setting -Name "chiave$($_)_$i" -Value $i -DataFolder $using:d }
        } -ThrottleLimit 2
        $o = Read-RawSettings $d
        @($o.PSObject.Properties).Count | Should -Be 30
    }
    It 'un override aggiunto mentre un altro processo scrive una chiave non si perde' {
        $d = New-Data
        $module = Join-Path $PSScriptRoot '../src/Impostazioni.psm1'
        1..2 | ForEach-Object -Parallel {
            Import-Module $using:module -Force
            foreach ($i in 1..10) {
                if ($_ -eq 1) { Set-Setting -Name "a$i" -Value $i -DataFolder $using:d }
                else { [void](Add-NewOverrides -Section 'limiti' -Values @{ "k$i" = $i } -DataFolder $using:d) }
            }
        } -ThrottleLimit 2
        $o = Read-RawSettings $d
        @($o.PSObject.Properties | Where-Object { $_.Name -like 'a*' }).Count | Should -Be 10
        @($o.limits.PSObject.Properties).Count | Should -Be 10
    }
}
