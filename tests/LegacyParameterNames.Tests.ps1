# Vincolo 1 del piano dei nomi in inglese: la versione di prima, aggiornandosi, chiama la nuova con i nomi italiani dei parametri
# (Install-Attrezzi.ps1 -Regole -Hook -Pianificazione -RadicePrincipale); le attivita' pianificate gia' registrate lanciano
# Vista.ps1 -Html -Segui; i brief dei ruoli scrivono card.ps1 -Tipo -Titolo -SenzaTest. Ogni nome italiano di prima deve legarsi
# al parametro nuovo. La tabella e' il contratto: si toglie una riga solo quando si tolgono i ponti.
BeforeDiscovery {
    $script:Cases = @(
        @{ Script = 'setup/Install-Attrezzi.ps1'; Names = [ordered]@{ Regole = 'Rules'; Pianificazione = 'Schedule'; RimuoviPianificazione = 'RemoveSchedule'; RadicePrincipale = 'MainRoot' } }
        @{ Script = 'src/Smistatore.ps1'; Names = [ordered]@{ CartellaDati = 'DataFolder'; Radice = 'Root'; PercorsoPatInfo = 'PatInfoPath' } }
        @{ Script = 'src/Supervisore.ps1'; Names = [ordered]@{ CartellaDati = 'DataFolder'; Radice = 'Root'; PercorsoPatInfo = 'PatInfoPath' } }
        @{ Script = 'src/Vista.ps1'; Names = [ordered]@{ Segui = 'Follow'; Apri = 'Open'; PercorsoHtml = 'HtmlPath'; Secondi = 'Seconds'; SecondiAdo = 'AdoSeconds'; SecondiMemoria = 'MemorySeconds'; Porta = 'Port'; CartellaDati = 'DataFolder'; Radice = 'Root' } }
        @{ Script = 'src/card.ps1'; Names = [ordered]@{ Comando = 'Command'; Argomento = 'Argument'; Tipo = 'Type'; Titolo = 'Title'; SenzaTest = 'NoTest'; ProvaUmana = 'HumanTest'; Raggruppa = 'Group' } }
        @{ Script = 'src/memoria.ps1'; Names = [ordered]@{ Comando = 'Command'; Argomento = 'Argument'; Argomento2 = 'SecondArgument'; Sorgente = 'Source' } }
    )
}

Describe 'I nomi italiani dei parametri degli script chiamati da fuori restano come alias (vincolo 1)' {
    It '<Script>: ogni nome di prima porta al parametro nuovo' -ForEach $script:Cases {
        $parameters = (Get-Command (Join-Path $PSScriptRoot "../$Script")).Parameters
        foreach ($old in $Names.Keys) {
            $parameters.ContainsKey($Names[$old]) | Should -BeTrue -Because "$Script deve avere -$($Names[$old])"
            $parameters[$Names[$old]].Aliases | Should -Contain $old -Because "$Script -$old deve ancora funzionare"
        }
    }

    It 'la chiamata della versione di prima a Install-Attrezzi.ps1 lega i parametri nuovi' {
        $tokens = $null; $errors = $null
        $call = [Management.Automation.Language.Parser]::ParseInput("& '$(Join-Path $PSScriptRoot '../setup/Install-Attrezzi.ps1')' -Regole -Hook -Pianificazione -RadicePrincipale 'C:/x'", [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $command = $call.Find({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)
        $bound = [Management.Automation.Language.StaticParameterBinder]::BindCommand($command, $true)
        $bound.BindingExceptions.Count | Should -Be 0
        @($bound.BoundParameters.Keys | Sort-Object) | Should -Be @('Hook', 'MainRoot', 'Rules', 'Schedule')
        $bound.BoundParameters['MainRoot'].ConstantValue | Should -Be 'C:/x'
    }
}
