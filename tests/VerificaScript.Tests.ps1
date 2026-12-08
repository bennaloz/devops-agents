# D53: la verifica di una versione appena aggiornata lancia lo smistatore e il supervisore con -WhatIf e guarda il codice di uscita. Un giro che si
# interrompe deve quindi uscire con un codice diverso da 0, altrimenti la verifica non verifica niente. Qui gli script veri (copiati) con un modulo
# che va in errore durante l'esecuzione, non uno stub che fa exit 2.
BeforeAll {
    $script:DataBeforeIsolation = $env:ATTREZZI_DATI; $env:ATTREZZI_DATI = Join-Path $TestDrive 'dati-isolati'
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:IdentityBefore = @{}
    foreach ($n in 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL') { $script:IdentityBefore[$n] = [Environment]::GetEnvironmentVariable($n) }
    $env:GIT_AUTHOR_NAME = 'prova'; $env:GIT_AUTHOR_EMAIL = 'prova@example.com'; $env:GIT_COMMITTER_NAME = 'prova'; $env:GIT_COMMITTER_EMAIL = 'prova@example.com'

    # Una copia degli script veri; con -Rompi Get-Config lancia (un guasto durante il giro, non all'avvio dello script).
    function New-Tree([switch]$Break) {
        $r = Join-Path $TestDrive ('albero-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $r | Out-Null
        foreach ($d in 'src', 'config', 'ruoli', 'setup', 'hooks') { Copy-Item (Join-Path $script:Repo $d) (Join-Path $r $d) -Recurse }
        if ($Break) {
            $f = Join-Path $r 'src/Config.psm1'
            $t = [IO.File]::ReadAllText($f)
            $want = '$settings = Get-Settings $DataFolder'
            if (-not $t.Contains($want)) { throw 'Config.psm1 non ha piu la riga attesa: aggiorna il test' }
            [IO.File]::WriteAllText($f, $t.Replace($want, "throw 'guasto di prova'"))
        }
        $r
    }
    function New-Folder([string]$Name) { $d = Join-Path $TestDrive ($Name + '-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory $d | Out-Null; $d }
    function Invoke-Script($Tree, [string]$Name, [string[]]$Arguments, [string]$Data, [string]$Claude) {
        $extra = if ($Name -eq 'Supervisore.ps1') { @('-ClaudeDir', $Claude, '-PatInfoPath', (Join-Path $Claude 'nessun-pat-info.json')) } else { @() }
        $out = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $Tree "src/$Name") -DataFolder $Data @extra @Arguments 2>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
    }
}

AfterAll {
    $env:ATTREZZI_DATI = $script:DataBeforeIsolation
    foreach ($n in $script:IdentityBefore.Keys) { [Environment]::SetEnvironmentVariable($n, $script:IdentityBefore[$n]) }
}

Describe 'Smistatore.ps1 -WhatIf: un giro che si interrompe esce con un codice diverso da 0 (D53)' {
    It 'con un errore durante il giro esce con un codice diverso da 0 e lo scrive' {
        $r = Invoke-Script (New-Tree -Break) 'Smistatore.ps1' @('-WhatIf') (New-Folder 'dati')
        $r.Code | Should -Not -Be 0
        $r.Output | Should -Match 'guasto di prova'
    }
    It 'fuori da -WhatIf il codice resta 0 (l attivita pianificata non segna in errore un giro che ha scritto il suo log) e l errore e nel log' {
        $data = New-Folder 'dati'
        $r = Invoke-Script (New-Tree -Break) 'Smistatore.ps1' @() $data
        $r.Code | Should -Be 0
        (Get-Content (Get-ChildItem (Join-Path $data 'log') -Filter '*.log').FullName -Raw) | Should -Match 'guasto di prova'
    }
}

Describe 'Supervisore.ps1 -WhatIf: un giro che si interrompe esce con un codice diverso da 0 (D53)' {
    It 'con un errore durante il giro esce con un codice diverso da 0 e lo scrive' {
        $r = Invoke-Script (New-Tree -Break) 'Supervisore.ps1' @('-WhatIf') (New-Folder 'dati') (New-Folder 'claude')
        $r.Code | Should -Not -Be 0
        $r.Output | Should -Match 'guasto di prova'
    }
    It 'fuori da -WhatIf il codice resta 0' {
        $r = Invoke-Script (New-Tree -Break) 'Supervisore.ps1' @() (New-Folder 'dati') (New-Folder 'claude')
        $r.Code | Should -Be 0
    }
}

Describe 'Supervisore.ps1 -WhatIf della copia nuova non aggiorna e non scrive (D53)' {
    It 'con una versione nuova su origine esce con 0, dice cosa farebbe e lascia copia, refs e cartella dati com erano' {
        $base = New-Folder 'repo'
        $work = Join-Path $base 'lavoro'; $bare = Join-Path $base 'origin.git'; $copy = Join-Path $base 'copia'
        New-Item -ItemType Directory $work | Out-Null
        foreach ($d in 'src', 'config', 'ruoli', 'setup', 'hooks') { Copy-Item (Join-Path $script:Repo $d) (Join-Path $work $d) -Recurse }
        & git -C $work init -q -b main; & git -C $work config core.autocrlf false; & git -C $work add -A; & git -C $work commit -q -m 'Merged PR 1: base'
        & git -C $base clone -q --bare $work $bare; & git -C $work remote add origin $bare
        & git -C $base clone -q -c core.autocrlf=false $bare $copy
        Set-Content (Join-Path $work 'nuovo.txt') 'x'; & git -C $work add -A; & git -C $work commit -q -m 'Merged PR 2: nuova'; & git -C $work push -q origin main
        & git -C $copy fetch -q origin
        $head = (& git -C $copy rev-parse HEAD)
        $refs = (& git -C $copy for-each-ref) -join "`n"
        $data = New-Folder 'dati'
        $r = Invoke-Script $copy 'Supervisore.ps1' @('-WhatIf') $data (New-Folder 'claude')
        $r.Code | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match '\[WhatIf\] aggiornamento:'
        (& git -C $copy rev-parse HEAD) | Should -Be $head
        ((& git -C $copy for-each-ref) -join "`n") | Should -Be $refs
        @(Get-ChildItem $data -Recurse -File).Count | Should -Be 0
    }
}
