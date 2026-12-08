import sys
root = sys.argv[1]

def edit(path, pairs):
    p = root + '/' + path
    b = open(p, 'rb').read().decode('utf-8')
    nl = '\r\n' if '\r\n' in b else '\n'
    for old, new in pairs:
        old = old.replace('\n', nl); new = new.replace('\n', nl)
        assert b.count(old) == 1, (path, old[:80], b.count(old))
        b = b.replace(old, new)
    open(p, 'wb').write(b.encode('utf-8'))

# Impostazioni: i nomi delle sezioni restano quelli italiani (sono anche nomi di file di config); la chiave nel file impostazioni.json e' quella inglese
edit('src/Impostazioni.psm1', [
    ("$script:OverrideSections = @('limiti', 'supervisore')\n",
     "$script:OverrideSections = @('limiti', 'supervisore')\n# I nomi delle sezioni (anche nomi dei file di config) restano quelli italiani finche' i file non si rinominano; la chiave nel file impostazioni.json e' quella inglese.\n$script:SectionKeys = @{ limiti = 'limits'; supervisore = 'supervisore' }\n"),
    ("$v = Get-Field $o $n", "$v = Get-Field $o $script:SectionKeys[$n]"),
    ("throw \"impostazioni.json: '$n' deve essere", "throw \"impostazioni.json: '$($script:SectionKeys[$n])' deve essere"),
    ("Limits = $sections['limits']; Supervisor = $sections['supervisore']", "Limits = $sections['limiti']; Supervisor = $sections['supervisore']"),
    ("$s = Get-Field $o $Section", "$s = Get-Field $o $script:SectionKeys[$Section]"),
    ("-NotePropertyName $Section -NotePropertyValue $s", "-NotePropertyName $script:SectionKeys[$Section] -NotePropertyValue $s"),
])

# DatiIsolati: la guardia cerca nei test, con un'espressione regolare, le chiamate a Get-Config/Get-ConfigSupervisore e a
# Install-Attrezzi -Pianificazione; dopo la rinomina deve cercare i nomi nuovi, altrimenti diventa in parte vuota senza fallire.
# Nessuna regola dello scanner legge dentro un'espressione regolare.
edit('tests/DatiIsolati.Tests.ps1', [
    (r"\s*Get-Config(Supervisore)?\b'", r"\s*Get-(Supervisor)?Config\b'"),
    (r"\$script:Install\s+-Pianificazione\b'", r"\$script:Install\s+-Schedule\b'"),
])

# Grafo: la guardia ricava dalla tabella di Get-AzioniDelloStato le funzioni con un'espressione regolare sul prefisso Get-Azioni;
# in inglese "Actions" sta in mezzo o in fondo al nome (Get-StateActions, Get-ActionsInDeployTest). Nessuna regola legge una regex.
edit('tests/Grafo.Tests.ps1', [(r"(Get-Azioni\w+)", r"(Get-\w*Actions\w*)")])

# Decisioni.Tests: l'elenco atteso delle funzioni esportate e scritto in ordine alfabetico e si confronta con l'elenco ordinato;
# dopo la rinomina i nomi inglesi non sono piu in ordine: si ordina anche l'atteso (stessi nomi, stessa severita).
def sort_expected(path, marker):
    p = root + '/' + path
    b = open(p, 'rb').read().decode('utf-8')
    i = b.index(marker); j = b.index(')', i + len(marker))
    assert b.count(marker) == 1, (path, marker)
    b = b[:i] + marker.replace('| Should -Be @(', '| Should -Be (@(') + b[i + len(marker):j + 1] + ' | Sort-Object)' + b[j + 1:]
    open(p, 'wb').write(b.encode('utf-8'))
sort_expected('tests/Decisioni.Tests.ps1', "ExportedFunctions.Keys | Sort-Object) | Should -Be @(")

# Comune: la vista gia avviata si riconosce dalla riga di comando con un'espressione regolare sul parametro -Segui di Vista.ps1,
# che ora si chiama -Follow. Si accettano entrambi: una vista avviata dalla versione di prima (riga di comando con -Segui) e ancora
# la vista di quella radice. Nessuna regola legge dentro un'espressione regolare.
edit('src/Comune.psm1', [(r"'(?i)\s-Segui(\s|$)'", r"'(?i)\s-(Follow|Segui)(\s|$)'")])
