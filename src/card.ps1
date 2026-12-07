#requires -Version 7
# Riga di comando per gli agenti. L'id della card e il ruolo non sono argomenti: li imposta lo smistatore
# nelle variabili d'ambiente ATTREZZI_CARD e ATTREZZI_RUOLO, cosi una sessione non puo scrivere su un'altra card.
#   card.ps1 leggi | sposta <chiave dello stato>   (leggi mostra anche i tag e, per una card di una funzionalita D52, la Feature e le sorelle)
#   <testo su stdin> | card.ps1 commenta        (il testo di commenta e criteri arriva SOLO da stdin: come argomento
#   <testo su stdin> | card.ps1 criteri         l'interprete dei comandi lo altererebbe: $, backtick, trattino iniziale)
#   <task su stdin> | card.ps1 crea-task      (solo responsabile: righe '=== <titolo>' e sotto il testo del task, in ordine)
#   <titolo su stdin> | card.ps1 titolo-pr     (dev e responsabile: rinomina la PR della card e ne rilancia la validazione)
#   card.ps1 descrizione-pr -File <markdown>   (dev e responsabile: scrive la descrizione della PR della card dal file, UTF-8, al massimo
#                                              4000 caratteri firma compresa; il link alla card in testa resta)
#   <testo su stdin> | card.ps1 deploy         (solo responsabile: i parametri deploy* del deploy in Test sulla prima riga,
#                                              il perche sotto; finiscono in un commento sulla card, vale l'ultimo)
#   <testo su stdin> | card.ps1 correzione    (solo responsabile, solo sulla card di chiusura di una funzionalita D52: la prima riga e la
#                                              natura, tecnico o prodotto, poi '=== <titolo>' e sotto la descrizione, come crea-task.
#                                              Scrive un commento con la marca; la Bug figlia della Feature la crea lo smistatore)
#   card.ps1 chiudi-task [<id>]                (solo dev: chiude il task di ATTREZZI_TASK, rifiuta un id diverso)
#   <motivo su stdin> | card.ps1 senza-test   (solo responsabile: niente prova in Test, tag no-test-deploy e motivo sulla card)
#   <motivo su stdin> | card.ps1 prova-umana  (solo responsabile: la prova in Human test la fa una persona, tag human-test e motivo sulla card)
#   card.ps1 crea -Tipo <User Story|Bug|Feature> -Titolo <testo> -Area <area> -File <markdown> [-Dopo <id>[,<id>...]]   (solo fuori da un ruolo)
#       -Dopo: gli id delle card che devono essere unite prima di questa (link Predecessor). La card resta ferma, in New
#       o in Ready to develop, finche tutte le precedenti non sono unite.
#       -SenzaTest: niente da provare nell'ambiente di Test; dopo la revisione la card va dritta in Ready to merge.
#       -ProvaUmana: in Human test la prova il richiedente invece del collaudatore.
#       D52 (spenta finche funzionalitaAttive in config/limiti.json e false: i due comandi sotto si rifiutano):
#       -Tipo Feature [-Bug]: crea la Feature della funzionalita e la sua card di chiusura (User Story figlia, tag
#           collaudo-funzionalita e agents, Draft, titolo "Collaudo funzionalita: <titolo>", criteri dal file). -Bug segna la
#           funzionalita come correzione (tag bug sulla Feature). Non vale con -Feature, -Dopo, -SenzaTest, -ProvaUmana.
#       -Tipo Feature -Raggruppa (D60): crea solo la Feature, senza card di chiusura: raggruppa card per priorita e pausa, e le
#           sue card vanno in develop una per una.
#       -Feature <id>: crea la card come figlia della Feature (obbligatorio per User Story e Bug, D60). Si rifiuta se la Feature
#           e Resolved, Closed o Removed, e, per una funzionalita D52 (con card di chiusura), se l'area e diversa.
# Ponte (vincolo 1): i nomi italiani dei parametri restano come alias, perche' li usano la versione di prima che si aggiorna,
# le attivita' pianificate gia' registrate e i brief dei ruoli. Si tolgono con una PR a parte, quando nessun PC e' piu' sulla versione italiana.
param(
    [Alias('Comando')][Parameter(Position = 0)][string]$Command,
    [Alias('Argomento')][Parameter(Position = 1)][string]$Argument,
    [Alias('Tipo')][string]$Type, [Alias('Titolo')][string]$Title, [string]$Area, [string]$File,
    # con -File la lista "11,12" arriva come una stringa sola: si spezza qui
    [string[]]$Dopo,
    [Alias('SenzaTest')][switch]$NoTest,
    [Alias('ProvaUmana')][switch]$HumanTest,
    [switch]$Bug,
    [Alias('Raggruppa')][switch]$Group,
    [int]$Feature
)
$ErrorActionPreference = 'Stop'

# 'crea' e il solo comando che non usa ATTREZZI_CARD e ATTREZZI_RUOLO: lo lancia una sessione di design, mai un ruolo.
if ($Command -eq 'crea') {
    try {
        Import-Module (Join-Path $PSScriptRoot 'Card.psm1')
        foreach ($p in 'Type', 'Title', 'Area', 'File') {
            if (-not $PSBoundParameters.ContainsKey($p)) { throw "manca -$p" }
        }
        $options = @{}
        if ($PSBoundParameters.ContainsKey('Dopo')) { $options.Dopo = [int[]]@($Dopo | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ }) }
        if ($NoTest) { $options.NoTest = $true }
        if ($HumanTest) { $options.HumanTest = $true }
        if ($Bug) { $options.Bug = $true }
        if ($Group) { $options.Group = $true }
        if ($PSBoundParameters.ContainsKey('Feature')) { $options.Feature = $Feature }
        $c = New-Card -Type $Type -Title $Title -Area $Area -File $File @options
        if ($Type -eq 'Feature') { "Feature $($c.Id) creata: $(Get-AdoUrlCard -Id $c.Id). Card di chiusura $($c.Closing.Id): $(Get-AdoUrlCard -Id $c.Closing.Id)" }
        else { "Card $($c.Id) creata: $(Get-AdoUrlCard -Id $c.Id)" }
        exit 0
    }
    catch {
        [Console]::Error.WriteLine("card: $($_.Exception.Message)")
        exit 1
    }
}

$textId = $env:ATTREZZI_CARD
$role = $env:ATTREZZI_RUOLO
if ([string]::IsNullOrWhiteSpace($textId) -or [string]::IsNullOrWhiteSpace($role)) {
    [Console]::Error.WriteLine('card: mancano le variabili d''ambiente ATTREZZI_CARD e/o ATTREZZI_RUOLO (le imposta lo smistatore)')
    exit 1
}
$id = 0
if (-not [int]::TryParse($textId, [ref]$id)) {
    [Console]::Error.WriteLine("card: ATTREZZI_CARD non e un numero: '$textId'")
    exit 1
}

if ($Command -in 'commenta', 'criteri', 'crea-task', 'senza-test', 'prova-umana', 'titolo-pr', 'deploy', 'correzione') {
    if ($Argument) {
        [Console]::Error.WriteLine("card: il testo di '$Command' non va passato come argomento: usa stdin (il testo, poi | card.ps1 $Command)")
        exit 1
    }
}

try {
    Import-Module (Join-Path $PSScriptRoot 'Card.psm1')
    switch ($Command) {
        'leggi' {
            $taskSession = 0
            [void][int]::TryParse($env:ATTREZZI_TASK, [ref]$taskSession)
            Read-Card -Id $id -TaskSession $taskSession
        }
        'commenta' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            if ([string]::IsNullOrWhiteSpace($text)) { throw 'manca il testo del commento (va dato su stdin)' }
            [void](Add-CardComment -Id $id -Role $role -Text $text)
            'Commento aggiunto.'
        }
        'criteri' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            if ([string]::IsNullOrWhiteSpace($text)) { throw 'manca il testo dei criteri (va dato su stdin)' }
            [void](Set-CardCriteria -Id $id -Role $role -Text $text)
            'Criteri aggiornati.'
        }
        'sposta' {
            if (-not $Argument) { throw 'manca la chiave dello stato' }
            [void](Move-Card -Id $id -Role $role -State $Argument)
            "Card spostata in '$Argument'."
        }
        'crea-task' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            if ([string]::IsNullOrWhiteSpace($text)) { throw 'manca il testo dei task (va dato su stdin)' }
            $created = @(New-CardTask -Id $id -Role $role -Text $text)
            "Creati $($created.Count) task, nell'ordine: $((@($created | ForEach-Object { "#$($_.Id)" })) -join ', ')."
        }
        'chiudi-task' { Close-CardTask -Id $id -Role $role -TaskSession $env:ATTREZZI_TASK -TaskRequested $Argument }
        'senza-test' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            [void](Set-CardNoTest -Id $id -Role $role -Reason $text)
            'Niente prova in Test: tag aggiunto e motivo scritto sulla card.'
        }
        'prova-umana' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            [void](Set-CardHumanTest -Id $id -Role $role -Reason $text)
            'Prova di una persona richiesta: tag human-test aggiunto e motivo scritto sulla card.'
        }
        'titolo-pr' {
            $text = ([Console]::In.ReadToEnd()).Trim()
            Set-CardPrTitle -Id $id -Role $role -Title $text
        }
        'descrizione-pr' {
            if (-not $PSBoundParameters.ContainsKey('File')) { throw 'manca -File con la descrizione in markdown' }
            Set-CardPrDescription -Id $id -Role $role -File $File
        }
        'deploy' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            Set-CardDeploy -Id $id -Role $role -Text $text
        }
        'correzione' {
            $text = ([Console]::In.ReadToEnd()).TrimEnd("`r", "`n")
            Add-CardCorrection -Id $id -Role $role -Text $text
        }
        default { throw "comando sconosciuto: '$Command' (leggi | commenta | criteri | sposta | crea-task | chiudi-task | senza-test | prova-umana | titolo-pr | descrizione-pr | deploy | correzione)" }
    }
}
catch {
    [Console]::Error.WriteLine("card: $($_.Exception.Message)")
    exit 1
}
