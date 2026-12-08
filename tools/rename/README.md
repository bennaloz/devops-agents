# Strumenti di rinomina

Portano i nomi del repo in inglese senza cambiare il comportamento. Il metodo e le decisioni stanno in
`docs/superpowers/plans/2026-12-03-nomi-in-inglese.md`; qui c'e' solo come si usano.

| File | Cosa fa |
|---|---|
| `IdentifierScan.psm1` | Legge i file PowerShell con il parser di PowerShell e i 9 file JavaScript con un tokenizer: da' per ogni nome la posizione esatta (inizio, lunghezza), il tipo e il livello di visibilita. |
| `Export-Identifiers.ps1` | Scrive `dictionary.csv`: una riga per funzione, parametro, variabile, chiave, identificatore JavaScript, stringa segnalata, ruolo, comando e file. Propone l'inglese dal lessico; conserva cio' che una persona ha gia' scritto. |
| `Invoke-Rename.ps1` | Controlla il dizionario (`-CheckOnly`) e lo applica sulle posizioni esatte (`-Apply`). Senza `-Apply` stampa solo il riepilogo. Non scrive mai se il controllo trova un problema. |
| `dictionary.csv` | Il dizionario. Colonne: `Kind`, `Name`, `English`, `File`, `Count`, `Files`, `Flags`. `English` e' `=` quando il nome resta com'e'. |
| `lexicon.csv`, `english-words.txt` | Parole italiane con la loro traduzione (colonna `Scope`: `js` vale solo per il JavaScript) e parole gia' inglesi. Servono solo a proporre. |
| `overrides.csv` | Scelte a mano che valgono al posto della proposta: nomi riservati di PowerShell, doppioni, omonimi. Colonne: `Name`, `English`, `Kinds`, `Reason`, `Files`; con `Files` (solo variabili e parametri) la scelta vale solo in quei file, cosi' una stessa parola ha due nomi per due sensi (`Gesto` = `Remedy` in `src/Supervisore.ps1`). |
| `state-ids.csv` | I 32 identificatori di stato di `config/stati.json` con il nome inglese della board, in camelCase. Valgono per chiavi, chiavi JSON e stringhe che coincidono con l'identificatore (maiuscole e minuscole contano). |

## Come si lavora

```powershell
# rigenera il dizionario (conserva le traduzioni gia' scritte) e controlla
pwsh -NoProfile -File tools/rename/Export-Identifiers.ps1
pwsh -NoProfile -File tools/rename/Invoke-Rename.ps1 -CheckOnly

# elenca i nomi che contengono ancora parole italiane del lessico
pwsh -NoProfile -File tools/rename/Export-Identifiers.ps1 -Check

# riepilogo di cio' che si applicherebbe, poi applicazione
pwsh -NoProfile -File tools/rename/Invoke-Rename.ps1 -Kind function,parameter -Path 'src/Comune.psm1'
pwsh -NoProfile -File tools/rename/Invoke-Rename.ps1 -Kind function,parameter -Path 'src/Comune.psm1' -Apply
```

Gli script leggono `git ls-files`: un file nuovo va aggiunto all'indice (`git add`) per essere visto. Gli strumenti e i
loro test (`tools/rename/*`, `tests/Rename.Tests.ps1`) non si rinominano: contengono parole italiane come dati.

## Tipi di riga e cosa decidono

- `function`, `parameter`, `variable`: nomi dichiarati nel codice. Parametri e variabili stanno nello stesso spazio di nomi
  (senza distinguere le maiuscole); due nomi che diventano uguali nello stesso livello (funzione, blocco di Pester, file)
  sono un problema.
- `key`: chiavi di hashtable e accessi a membro (`$x.nome`, `$x['nome']`). Sono anche i dati salvati: si rinominano con il
  passo 5 (lettura doppia e migrazione).
- `js`: identificatori dei file JavaScript di `src/ufficio`; i testi a schermo non si toccano. Il JavaScript distingue le
  maiuscole: una costante (`CIELO`) e una funzione (`cielo`) che finiscono sullo stesso nome si sovrascrivono senza errore
  di sintassi, quindi le costanti restano maiuscole (`SKY_COLORS`). I metodi del browser (`toLocaleTimeString`,
  `matchMedia`, `isFinite`) non si traducono: il generatore li spezza in parole e li tradurrebbe. Entrambe le regole stanno
  in `overrides.csv`. Dopo un rename del JavaScript la prova vera e' la pagina: stesse immagini, testi e schede prima e dopo.
- `json-key`: chiavi dei file `config/*.json`.
- `string`: una stringa che coincide con un nome. Si rinomina solo se il dizionario la elenca, file per file. `Flags` dice
  su che base (`basis:name` = nome di funzione o di parametro; `accessor`, `structural`, `property` = chiave di dati;
  `structural-single` = una parola sola che potrebbe essere un valore: lasciata com'e', da decidere).
- `embedded-key`: chiave dentro un JSON scritto come stringa.
- `role`, `command`, `file`: ruoli, comandi di `card.ps1` e nomi di file (decisioni C e passo 6 del piano). Non si applicano
  con `Invoke-Rename`: le righe sono la tabella da seguire a mano.

## Regole di traduzione (rilettura del 3/12)

Le regole sono nel generatore (`Export-Identifiers.ps1`) e nel lessico; una scelta a mano va in `overrides.csv` con il
motivo. Ordine inglese (specificatore e aggettivo davanti, unita' e `Url`/`Id` in fondo, `Max`/`Min` dietro la testa),
plurale tenuto, `per` = `By` se raggruppa e `For` se indica il destinatario, `al` = `At` davanti a un momento, `da` = `By`
dopo un participio, `senza` = `Without` (`SenzaTest` = `NoTest`), `attesa` = `hold`, `CosaFare` = `WhatToDo`, una `A` in coda
e' un'etichetta, nessuna minuscola dopo il trattino, nessun nome nuovo che finisce per `2`, verbi delle funzioni da `Get-Verb`.
Una chiave che e' anche il nome di un parametro si traduce come il parametro (il test del dizionario lo controlla).

## Filtri dell'applicazione

`-Kind`, `-Path` (pattern `-like` sul percorso relativo), `-StringDetail` (tipo di segnalazione) e `-StringBasis` (base della
riga `string`).
