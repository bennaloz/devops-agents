# Nomi in inglese in DevOps.Agents: piano

Chiesto dal titolare il 3/12/2026. Stato: tutte le decisioni prese il 3/12, la PR 1180 è stata unita. Niente è
ancora stato rinominato.

## Cosa si vuole e perché

Il codice di questo repo è scritto con nomi italiani (`Invoke-AggiornamentoSuite`, `$ultimoControllo`,
`sogliaQuotaSettimanale`). Gli altri repo Acme no: Acme.AI ha 637 file C# e 184 TypeScript con nomi
inglesi e commenti italiani. La regola del titolare è quella: il codice in inglese, in italiano solo ciò che una
persona legge. Questo repo va portato lì, e da allora la regola vale anche qui.

Il lavoro non cambia nessun comportamento. Ogni passo finisce con la suite verde, e una differenza di
comportamento è un difetto del passo.

## Cosa cambia e cosa no

Cambiano i nomi di: funzioni, parametri, variabili, file e moduli di `src`, `setup`, `ci`, `tests`, gli
identificatori del JavaScript di `src/ufficio`, le chiavi dei file di configurazione e di stato (decisione B), i
nomi dei ruoli e i comandi di `card.ps1` (decisione C).

Restano in italiano: commenti, documenti, brief dei ruoli, descrizioni dei test (`Describe`, `It`), e tutto ciò che
una persona legge a schermo o in un messaggio (vista, ufficio, Telegram, log, testi degli hook, commenti sulle card).

Non si tocca la board: stati, tag (`collaudo-funzionalita` compreso) e campi di Azure DevOps restano come sono.

Dimensioni al 3/12, su `origin/develop` `36281e2`: 80 file PowerShell (16.100 righe in `src`, 22.500 nei test),
934 funzioni, 527 parametri distinti, 1.742 variabili distinte, 9 file JavaScript (2.160 righe).

## Vincoli che non si possono rompere

1. **Il ponte dell'aggiornamento.** L'aggiornamento automatico (D53) è fatto dalla versione vecchia, che dopo aver
   avanzato la copia chiama per nome la versione nuova:
   - `setup/Install-Attrezzi.ps1 -Regole -Hook -Pianificazione -RadicePrincipale <percorso>`;
   - `src/Smistatore.ps1 -WhatIf` e `src/Supervisore.ps1 -WhatIf`, e ne legge il codice di uscita;
   - `config/requisiti.json` di `origin/<canale>`, con le sue chiavi.

   Se uno di questi nomi sparisce, l'aggiornamento fallisce, torna indietro e non riprova quel commit: chi è sulla
   versione vecchia resta lì. Quindi nella prima versione convertita quei tre script esistono ancora con il nome e
   i parametri di oggi, come ponti di poche righe verso gli script nuovi, e `requisiti.json` non cambia chiavi. I
   ponti si tolgono in una versione successiva, quando tutti i PC hanno passato la prima.
2. **I dati già salvati.** Nella cartella dati ci sono file scritti con chiavi italiane: `stato.json`,
   `impostazioni.json`, `quota.json`, `soglia-quota.json`, `supervisore.json`, `aggiornamento.json`,
   `telegram-topic.json`, `registro-sessioni.jsonl`, `registro-apprendimento.jsonl`. Se le chiavi cambiano, la
   versione nuova deve leggere anche quelle vecchie, altrimenti perde lo stato delle card e la storia.
3. **I percorsi che stanno fuori dal repo.** `settings.json` dell'utente punta agli hook per percorso
   (`hooks/deny-*.ps1`); le attività pianificate puntano a `src/Smistatore.ps1`, `src/Supervisore.ps1`,
   `src/Vista.ps1`. Li riscrive `Install-Attrezzi`, che l'aggiornamento rilancia: un file rinominato va quindi
   rinominato insieme alla riga di `Install-Attrezzi` che lo installa.
4. **Ciò che gli agenti scrivono a mano.** I brief dei ruoli citano i comandi di `card.ps1` e i nomi dei ruoli.
   I brief restano in italiano, ma ogni comando e ogni ruolo che citano va aggiornato insieme al codice: un brief
   che nomina un comando che non esiste più ferma l'agente. Lo stesso vale per le skill che `Install-Attrezzi`
   installa.
5. **I ruoli sono anche dati.** Il nome del ruolo sta in `config/ruoli.json`, nei nomi dei file di `ruoli/`, nei
   registri (`registro-sessioni.jsonl`, `registro-apprendimento.jsonl`), in `stato.json` e nella memoria dei ruoli
   (`memoria/in-prova`). Vale la regola dei dati salvati: la versione nuova legge anche il nome vecchio.

## Decisioni del titolare (3/12)

- **A. Il glossario**: approvato com'è qui sotto.
- **B. Le chiavi dei file di configurazione e di stato**: si rinominano. La versione nuova accetta la chiave
  vecchia e scrive la nuova; uno script di migrazione, che `Install-Attrezzi` lancia una volta, converte i file
  dopo una copia della cartella dati.
- **C. Nomi dei ruoli e comandi di `card.ps1`**: in inglese, con la tabella qui sotto.
- **D. La PR 1180**: unita in `develop` il 3/12, prima della rinomina.
- **E. Chi ha già installato da `main`**: forse una persona. Il suo passaggio lo segue il suo Claude, con le
  istruzioni che questo lavoro lascia nel README. Il ponte del vincolo 1 si tiene lo stesso: sono poche righe, e
  permette al PC del titolare e a quello del collega di aggiornarsi da soli.

### Ruoli e comandi (decisione C)

| Ruolo oggi | Diventa | Comando oggi | Diventa |
|---|---|---|---|
| responsabile | lead | leggi | read |
| dev | dev | commenta | comment |
| reviewer | reviewer | sposta | move |
| collaudatore | tester | crea-task, chiudi-task | create-task, close-task |
| mentore | mentor | titolo-pr, descrizione-pr | pr-title, pr-description |
| supervisore | supervisor | criteri | criteria |
| | | correzione | correction |
| | | deploy | deploy |
| | | prova-umana, senza-test | human-test, no-test |

`lead` e non `owner`: il padrone della card (D18) è l'assegnatario, un'altra cosa.

### Glossario (decisione A)

| Italiano | Inglese | Italiano | Inglese |
|---|---|---|---|
| smistatore | dispatcher | supervisore | supervisor |
| vista | dashboard | ufficio | office |
| giro | cycle | sessione | session |
| ruolo | role | recinto | scope |
| collaudo | acceptance | funzionalità | feature group (`featureGroup`; `Feature` resta il work item) |
| soglia | threshold | riserva | reserve |
| attesa (on-hold) | hold | rilancio | retry |
| build rossa | failed build | istantanea | snapshot |
| registro | log | lezione, memoria | lesson, memory |
| impostazioni | settings | limiti | limits |
| mappa | map | stato | state |
| cartella dati | data folder | radice | root |
| aggiornamento | update | canale | channel |
| attrezzi | tools | posto | slot |
| avviso | notice | azione (dello smistatore) | action |

| gesto (di una persona) | `manualAction` | gesto (del supervisore) | `remedy` |
| operazione pianificata | `scheduledTask` | `job` | non si usa |

`card`, `quota`, `pat`, `telegram` restano uguali.

**Gesto: due sensi, due nomi** (il titolare, 3/12). `manualAction` e' cio' che una persona deve fare per sbloccare una card (il campo
`Gesto` del «Cosa fare», `Get-ExpectedManualAction`, il gesto per una predecessora); `remedy` e' cio' che il supervisore fa da solo
(`Get-SupervisorRemedies`, `Invoke-Remedy`, i `gesti` di `supervisore.json` → `remedies`). Il senso si decide leggendo il codice: dove lo
stesso nome ha i due sensi in file diversi, `overrides.csv` ha una riga con la colonna `Files` (nel solo `src/Supervisore.ps1`, il
parametro `Gesto` di `Invoke-Remedy` diventa `Remedy`). **Identificatori di stato**: si rinominano, col nome inglese che la board ha
gia' in `config/stati.json` (tabella in `tools/rename/state-ids.csv`; resta il prefisso `feature`/`task`/`tag` dove due coincidono); entrano
nella lettura doppia e nella migrazione come le altre chiavi. **Funzionalita**: `FeatureGroup` (`featureGroup`) in chiavi, parametri,
variabili e funzioni; `Feature` resta il work item.

## Metodo: un dizionario e uno script, non una riscrittura a mano

Riscrivere a mano 38.000 righe costa molto e sbaglia in modo sparso. Si fa così:

1. Uno script (`tools/rename/Export-Identifiers.ps1`) legge ogni file con il parser di PowerShell e scrive l'elenco
   degli identificatori: tipo (funzione, parametro, variabile, chiave), nome, file, numero di usi.
2. Il modello riempie la colonna inglese di quell'elenco seguendo il glossario. È l'unico punto in cui serve
   giudizio, ed è un file solo da rivedere.
3. Un secondo script (`tools/rename/Invoke-Rename.ps1`) applica il dizionario sulle posizioni esatte che dà il
   parser: definizioni, chiamate, parametri nominati, splatting, `Mock` e `-ParameterFilter` nei test. Non usa
   sostituzioni di testo.
4. Le stringhe non si toccano per default. Una stringa che è una chiave di dati (`Get-Campo $stato 'ultimoControllo'`)
   si rinomina solo se il dizionario la elenca in modo esplicito, file per file.

I due script hanno i loro test e restano nel repo: servono anche a controllare che non rientrino nomi italiani.

## Passi

Un ramo solo, `refactor/english-identifiers`, una PR sola verso `develop`. Un commit per passo o per modulo. Dopo
ogni commit girano i test del modulo toccato; alla fine di ogni passo `ci/Invoke-PrValidation.ps1` per intero.

0. **Prima di cominciare.** Fatto il 3/12: PR 1251 e 1180 unite, nessuna PR aperta sul repo, smistatore e
   supervisore fermi. Il ramo di questo piano parte da un `develop` più vecchio: prima di tutto va allineato a
   `origin/develop`.
1. **Gli strumenti.** I due script e i loro test.
2. **Il dizionario.** Estrazione, traduzione, controllo dei doppioni (due nomi italiani sullo stesso inglese) e dei
   nomi riservati di PowerShell. Il titolare rivede il glossario, non le 3.000 righe.
3. **Il punto unico di lettura doppia** (vincolo 2), prima di toccare un nome: chi legge i dati salvati e le configurazioni
   (`stato.json`, `supervisore.json`, `config/*.json`, i file della cartella dati) riceve le chiavi nuove anche da file
   scritti con le vecchie. La mappa vecchio → nuovo si genera dalle righe `key` e `json-key` del dizionario, non si scrive
   a mano. La scrittura usa solo le chiavi nuove; la migrazione dei file (decisione B) si prova su una copia della
   cartella dati del titolare.
4. **Funzioni, parametri, variabili, chiavi e stringhe insieme, su tutto il repo** (chiavi e parametri sono un
   vocabolario solo: la prova su copia lo ha mostrato). Si applica con `Invoke-Rename -Apply`, si porta a verde la suite
   intera su un solo commit; niente commit per modulo, perche' un modulo rinominato da solo rompe gli altri. Le
   righe `string` di una parola sola (`review:parola-singola`) si decidono una per una prima di applicare.
5. **Poi, come prima:** JavaScript dell'ufficio (9 file; le proprieta' lette dal JSON del server seguono le chiavi del
   passo 4); ruoli e comandi di `card.ps1` (decisioni C), con i brief e le skill che li citano; nomi dei file, con i
   ponti per i tre script d'ingresso (vincolo 1) e le righe di `Install-Attrezzi` per hook e attivita' pianificate
   (vincolo 3); documenti. README e `docs/decisioni.md` citano nomi di funzioni e di file: si aggiornano le citazioni,
   non il testo. Decisione nuova in `docs/decisioni.md` (la prossima libera dopo D61) con la regola e il ponte; la
   regola entra anche nelle regole di sviluppo; nel README le istruzioni per chi passa dalla versione italiana a quella
   inglese quando l'aggiornamento automatico non basta (decisione E).

## Verifica e rilascio

- Suite intera verde, analisi statica senza violazioni, test degli hook: come oggi, con gli stessi totali. Il punto
  di partenza è `develop` `d241eba` del 3/12, dopo le PR 1251 e 1180: 2.692 test passati, 128 casi degli hook,
  nessuna violazione dell'analisi statica. Un totale che cala è un test perso.
- `Smistatore.ps1 -WhatIf` e `Supervisore.ps1 -WhatIf`, dai nomi vecchi e da quelli nuovi, su una copia della
  cartella dati vera: stesse azioni stampate prima e dopo la rinomina.
- La vista e l'ufficio si aprono e mostrano gli stessi dati.
- **La prova del ponte**: si unisce in `develop` e si lascia che il PC del titolare si aggiorni da solo, dalla
  versione italiana a quella inglese. Solo dopo si porta su `main`.
- I ponti si tolgono con una PR a parte, quando nessun PC è più sulla versione italiana.

## Costo

Con il dizionario e lo script il modello legge e scrive soprattutto l'elenco dei nomi, non il codice: stima
0,4–0,8 milioni di token, correzioni comprese. A mano sarebbero 1,5–3 milioni. Il tempo lo fa la suite: circa
20 minuti a giro intero, quindi i test mirati per modulo e la suite intera solo a fine passo.

Va dato a una CLI esterna, con questo piano e il glossario approvato come unico contesto.

## Rischi

- **Nomi usati come stringhe.** PowerShell chiama funzioni e legge proprietà anche da stringhe (`& $nome`,
  `Get-Command`, splatting da hashtable). Lo script li segnala nell'elenco invece di indovinare; si risolvono a mano.
- **Il ponte.** Se è sbagliato lo si scopre solo aggiornando un PC vero: per questo la prova si fa su `develop`
  prima di `main`.
- **I dati.** La migrazione gira una volta e non si può provare due volte sullo stesso file: sempre dopo una copia.
- **Lavoro in corso.** Ogni ramo aperto durante la rinomina andrà in conflitto su tutto: si fa a sistema fermo e
  senza altre PR aperte su questo repo.

## Avanzamento

Totali di partenza (`develop` `d241eba`, ramo allineato col merge `0a6d620`; poi di nuovo col merge di `a7cf989`, PR 1262, che aggiunge solo tre voci a `config/mappa.json` con chiavi gia' note: nessun nome nuovo nel dizionario, cambiano solo i conteggi): 2.691 test passati e 1 rosso che e' un
instabile (`Smistatore.Tests.ps1` da solo passa, 280/280), quindi 2.692; 128 casi degli hook; 0 violazioni dell'analisi.

| Passo | Commit | Stato |
|---|---|---|
| 0. Ramo allineato a `origin/develop` | `0a6d620` | fatto |
| 1. Gli strumenti: `tools/rename/` (`IdentifierScan.psm1`, `Export-Identifiers.ps1`, `Invoke-Rename.ps1`) e `tests/Rename.Tests.ps1` | `37bd3d1` | fatto: 42 test nuovi |
| 2. Il dizionario: `tools/rename/dictionary.csv` (6.295 righe), con `lexicon.csv`, `english-words.txt`, `overrides.csv` | `5a4d5e4`, riletto nel commit di revisione | fatto, riletto (3/12) |

Dopo il passo 2 la validazione intera (`ci/Invoke-PrValidation.ps1`): 2.734 test passati, 0 rossi, 0 saltati; 128 casi
degli hook come attesi; nessuna violazione dell'analisi. Sono i 2.692 di partenza piu' i 42 degli strumenti: nessun test tolto.

**Come si riparte.** Il dizionario si rigenera con `pwsh -NoProfile -File tools/rename/Export-Identifiers.ps1` (conserva
le traduzioni gia' scritte e `overrides.csv` vince sulla proposta) e si controlla con
`pwsh -NoProfile -File tools/rename/Invoke-Rename.ps1 -CheckOnly`: deve dire "nessun problema". Il modo d'uso e le
colonne sono in `tools/rename/README.md`. Ruoli, comandi e file stanno nel dizionario come righe `role`, `command` e `file`
(la tabella da seguire a mano nei passi 5 e 6); `Invoke-Rename` non le applica.

**Cosa e' stato deciso nel dizionario, da rivedere prima del passo 3.**

- *Glossario applicato*: `azione` e' `action`, `operazione` pianificata e' `scheduledTask` (le funzioni `Get-ScheduledTaskLocation` e
  `Get-ScheduledTaskNames`: `Get-ScheduledTask` esiste gia' in Windows), `gesto` ha due sensi (vedi il glossario); `ora` e' `time`, `scheda` e' `tab`, `porta` e' `port` in PowerShell e `door` nel JavaScript.
  Gli omonimi (due nomi italiani sullo stesso inglese) hanno un nome scelto a mano guardando il codice: sono le righe di
  `overrides.csv` con motivo "omonimo". Nessun nome inglese finisce per `2` se l'italiano non finiva per una cifra, salvo
  la chiave `Feature` (`Feature2`), in attesa della decisione su `Funzionalita`.
- *Rilettura del 3/12*: ordine inglese (aggettivo e specificatore davanti, unita' in fondo: `intervalMinutes`, `durationDays`),
  plurale tenuto, preposizioni a senso (`ByRole` distributivo, `For` per il destinatario, `At` davanti a un momento,
  `Without`; `SenzaTest` = `NoTest`), `attesa` = `hold` (`OnHold`, `onHoldFor`), `CosaFare` = `WhatToDo` ovunque, una `A` in coda
  a un nome e' un'etichetta (`AreaA`, `RepoA`) salvo dopo un participio (`AssignedTo`), nessuna minuscola dopo il trattino, verbi
  delle funzioni tutti dall'elenco di `Get-Verb`. Le regole sono nel generatore, i test in `tests/Rename.Tests.ps1`.
- *Variabili d'ambiente* (`ATTREZZI_*`, `COLLAUDO_*`) e nomi in maiuscolo: restano come sono (`=`).
- *Identificatori di stato* di `config/stati.json` (32): si rinominano con la tabella `tools/rename/state-ids.csv` (segno `state-id`).
  Sono chiavi del file e valori in tutto il codice, in `grafo.json`, in `ruoli.json` e nei `stato.json` salvati: righe `key`,
  `json-key` (chiavi e valori dei JSON) e `string` con base `state-id` (la stringa intera, o una parola dentro un testo senza spazi:
  espressioni regolari, elenchi); i testi con spazi (messaggi) non si toccano. I valori salvati entrano nella lettura doppia.
- *Nomi riservati*: scelti a mano per `Format-Tabella`, `Imposta`, `Scrivi-Uscita`, `Storia`, e per `errore`, `casa`,
  `questa` (variabili automatiche `$error`, `$HOME`, `$this`); in JavaScript `con` e `classe` non diventano `with` e `class`.
- *Stringhe*: 1.188 righe `string`. Si rinominano solo quelle con base `name` (nomi di funzione e di parametro) e quelle con
  base di chiave composta (`accessor`, `structural`, `property`). Le 153 righe di una parola sola che coincide con una chiave o
  un parametro del file (`structural-single`, `value`) partono da `=` con il segno `review:parola-singola`: possono essere
  valori (un ruolo, un nome di file, un tipo) e vanno decise a mano.

**Prova di applicazione su una copia temporanea** (non nel repo; dettagli nella nota delle sessioni, cartella delle note
condivise): l'applicazione non da' errori di parse (PowerShell e JavaScript), ma la suite sulla copia rinominata fallisce
in 1.100-1.500 test, per poche cause. Le principali: (1) le chiamate con prefisso di ambito `script:Nome` non erano viste:
corretto e coperto da test; (2) 406 nomi di chiave su 1.105 coincidono con un nome di parametro e passano da
`-Parametri @{ ... }` o da splatting indiretto, quindi **chiavi e parametri vanno rinominati insieme**: i passi 3 e 5
cosi' separati non reggono; (3) i dati salvati e le configurazioni letti con le chiavi nuove richiedono il punto unico di
lettura doppia (vincolo 2) prima che le chiavi cambino. Nessuna delle tre e' un difetto dello script di applicazione; sono
decisioni sull'ordine dei passi che spettano al titolare.

**Non verificato**: l'applicazione vera sui file del repo (solo su copie temporanee), la migrazione dei dati, i ponti
dell'aggiornamento, `Smistatore.ps1 -WhatIf` e `Supervisore.ps1 -WhatIf` dai nomi vecchi e nuovi.

### Passi 3-4: lettura doppia e applicazione (stato al 3/12, sera)

| Passo | Commit | Stato |
|---|---|---|
| Incoerenze del dizionario (in prova, in corso, limiti per repo) | `d71a8cf` | fatto |
| Lettura doppia: `src/StoredData.psm1`, `src/legacy-keys.json` (generato da `tools/rename/Export-LegacyKeys.ps1`), 14 test; collegata a Stato, Impostazioni, Riepilogo, Pat, Smistatore, Supervisore, Collaudo, Collaudo-Crea | `51058a3`, `82d4eb3` | fatto, validazione verde (2.761 passati) |
| Attrezzi corretti dopo le prove su copia (sotto) e `memoria.ps1` letto con la lettura doppia | `223237b` | fatto; rename NON ancora applicato al repo |
| Applicazione di funzioni, parametri, variabili, chiavi, stringhe in un commit solo | vedi «Passo applicazione» | fatto, validazione verde |

**Come si prova.** Copia in una cartella temporanea (`git ls-files`, `git init`, `git add -A`), `Export-LegacyKeys.ps1 -Root .`,
`Invoke-Rename.ps1 -Kind function,parameter,variable,key,json-key,string,embedded-key -Apply`, poi le correzioni a mano
(oggi: `src/Impostazioni.psm1`, le sezioni `limiti`/`supervisore` hanno nomi di file italiani e la chiave inglese; `src/Memoria.psm1`,
l'etichetta `Label` della lezione resta `Situazione`). Le correzioni a mano si riapplicano uguali sul repo dopo `-Apply`.
La suite gira per file di test (Pester, `-Output None -PassThru`); `Rename.Tests.ps1` non gira sulla copia.

**Cause trovate e gia' risolte negli attrezzi.**
1. Elenchi di nomi di modulo (`foreach ($m in 'Stato', ...)`) trattati come chiavi: `string-occurrences.csv` (Smistatore.ps1:20).
2. Campi di Azure DevOps (`rev`, `rel`, anche dentro i JSON dei test) e l'operatore `-ne` letto come parametro `ne`: `overrides.csv`.
3. `Add-Member -NotePropertyName X` e `Add-Member X valore`: il nome e' una chiave (`IdentifierScan.psm1`, anche con `ScriptMethod Nome`).
4. Tabelle con maiuscole fuse (`Chi`/`chi`, `$existing`, `$english` in `Export-Identifiers.ps1`): ora confronto esatto.
5. Parola che coincide con una funzione (`Storia`, `Voce`) ereditava la traduzione della funzione: ora quella della chiave.
6. Vocabolari di valori usati come chiavi di tabella (`verde`, `rossa`, `inCorso`, `GiroInterrotto`, `sblocca`, topic di Telegram...):
   41 nomi restano com'e' come chiave (righe «vocabolario di valori» di `overrides.csv`).
7. Il JSON della lezione su stdin in `memoria.ps1` passa dalla lettura doppia.
8. Una riga di stringhe `accessor` non rinomina il testo passato a un comando diverso da `Get-Campo` (`New-Attesa 'sessione'`).

**Cause rimaste (cluster, da chiudere in quest'ordine).** 1) Decisioni e Smistatore (~85): la stessa parola e' chiave
(`Get-Campo $x 'sessione'`) e valore (`New-Attesa ... 'sessione'`, confronti `-eq`). 2) VistaUfficio* (~36): tabelle
indicizzate da valori. 3) Messaggi di errore che citano il nome di una chiave (Config, Memoria, Card). 4) Test che leggono il
testo dei sorgenti (VerificaScript) e Install (operazioni pianificate, cartelle, config). 5) Ado, Telegram, Supervisione (~30).

**Decisioni del 3/12 (sessione madre).**
- Si sceglie la strada «per cluster»; la separazione di chiavi e parametri non si fa: 406 chiavi coincidono con parametri e passano per splatting.
- In questo passo si rinominano i NOMI (chiavi comprese), non i VALORI. I vocabolari di valori (tipo di attesa, tipo di
  azione, colori, esiti) restano com'e' e vanno col passo di ruoli e comandi con la mappa dei valori vecchi.
- Dove una parola e' chiave e valore nello stesso file decide la posizione sintattica: e' chiave cio' che nomina un campo
  (accesso a membro, chiave di tabella, argomento di una funzione che legge o scrive un campo), e' valore cio' che si
  confronta, si assegna a un campo o si passa come contenuto. Le righe a mano di `string-occurrences.csv` restano solo per
  cio' che la regola non sa dire, con il motivo.
- I campi di API esterne (Azure DevOps, Telegram) non si rinominano mai; neppure i nomi che vivono fuori dal repo sui PC
  installati (operazioni pianificate, cartelle, file di configurazione): restano fino al passo dei ponti.
- I testi che una persona legge (schermo, Telegram, commenti, log) non cambiano; se un test su un testo cosi' fallisce e'
  sbagliata la regola di applicazione. Un errore che cita il nome di una chiave cita il nuovo e il test segue la stessa rinomina;
  nessun test si toglie o si indebolisce.
- Si lavora un cluster alla volta con i soli file di test del cluster; suite intera a cluster chiuso, validazione completa alla fine.
- Si ferma: al commit unico con la validazione verde; oppure se, chiusi i cluster 1 e 2, i fallimenti restano >= 80; oppure dopo 4 ore.

**Vocabolari di valori lasciati com'e' (per il passo di ruoli e comandi).** Nomi di ruolo come chiavi (`mentore`, `responsabile`,
`supervisore`); colori e stati delle PR (`verde`, `rossa`, `inCorso`, `scaduta`, `assente`); nomi di attivita' della vista
(`sblocca`, `rispondi`, `prova`, `rilascia`); tipi di riga di log (`GiroInterrotto`, `GiroFermato`, `LetturaNonRiuscita`,
`OnHoldFallito`, `AzioneFallita`, `PatInScadenza`); tipi di commento (`correzione`, `allinea`); nomi logici dei topic di Telegram
(`urgenti`, `riepilogo`, `rilasci`, `diagnosi`, `aggiornamenti`); valori di `inAttesaPer` e di `Tipo` delle azioni. L'elenco
esatto dei 41 nomi e' in `overrides.csv` (motivo «vocabolario di valori»).

**Consegna a chi subentra (3/12, sera, sessione chiusa prima del commit unico).**

*A che punto.* Il rename NON e' applicato al repo: ogni prova sta nella copia in `%TEMP%	rial`. Cluster 1 (Decisioni, Smistatore,
Istantanea) quasi chiuso: Decisioni 2 fallimenti, Istantanea 0, Smistatore 7-8. Ultima suite intera completa: 77 fallimenti su
2706 (sotto la soglia 80), poi altre regole hanno abbassato Config, Memoria e Card; l'ultima suite intera non e' finita
(interrotta a richiesta), quindi il totale attuale e' da rimisurare. Residui noti dalle ultime misure:
Ado 8 (Get-AdoCard, Set-AdoCard/-TogliTag: `Invoke-RestMethod` mai chiamato, campi della card), Telegram 7, Supervisione 4-5
(il test D57 sul gesto, la diagnosi nel riepilogo), SupervisoreGiro 5, Vista 5, VistaServer 5, VerificaScript 5 (leggono il testo
dei sorgenti: l'aspettativa deve seguire la stessa rinomina), Install 3 + Pat 1 (`intervalloMinuti` letto da un file di config
fuori dal repo, ordine dei blocchi), Stato 3 (`occupato` del giro, campi del registro dell'apprendimento), StoredData 3 (mappa
spedita `src/legacy-keys.json`: vuota finche' non si lancia `Export-LegacyKeys` sul repo reale, i test vanno resi non vacui),
Grafo 2 (i test cercano i nomi di funzione nel codice: guardare `string-function-name` e le righe `origini`), Smistatore (il
WhatIf stampa le chiavi dell'azione, il test cerca `Innesco=`; `Remove-AcceptanceEnvironment` chiamato due volte; il commento
«Sessione avviata»), Card 2 (`New-AdoCard` mai chiamato dal test di creazione; `card.ps1` con l'ordine dei moduli), Aggiornamento 1,
CosaFare 1, Impostazioni 1 (`Get-ChiaviDiverse`). Non sono state analizzate tutte: partire dalle prime righe di ogni log.

*Copia di prova (comandi esatti, dalla radice del worktree).* Gli script stanno in `tools/rename/prova/` (copiati dal
blocco appunti della sessione, mai provati dopo lo spostamento dei percorsi: se non partono si correggono i percorsi in cima; i `.sh` con le righe CRLF del checkout si sistemano con `sed -i 's/$//' tools/rename/prova/*.sh`; i test di guardia sui file di `tools/` non sono stati rilanciati dopo l'aggiunta della cartella).
- Costruire la copia, applicare il rename e le due patch manuali (`manual.py`: sezioni di `Impostazioni`, etichetta di `Memoria`,
  e due aspettative di `Memoria.Tests`): `bash tools/rename/prova/build.sh` poi `python tools/rename/prova/manual.py "$TEMP/trial"`.
  La copia si rifa da zero ogni volta (`git ls-files` + `git init`): ogni modifica a `tools/rename/` richiede di rifare
  `pwsh tools/rename/Export-Identifiers.ps1` (rigenera `dictionary.csv`), `Invoke-Rename.ps1 -CheckOnly` (deve dire «nessun
  problema») e poi `build.sh`.
- Solo un cluster: `bash tools/rename/prova/sub.sh Decisioni Smistatore Istantanea` stampa le righe `RESULT`; i dettagli dei
  fallimenti stanno in `$TEMP/tr/<File>.txt` (righe che cominciano con `  - `).
- Il messaggio completo di un fallimento: `pwsh -NoProfile -File tools/rename/prova/why.ps1 <File> '<regex del nome>' 3`.
- Suite intera: `pwsh -NoProfile -File tools/rename/prova/runtrial.ps1 -Throttle 5` (poi sommare le `RESULT` in `$TEMP/tr`;
  `full.sh` fa build + patch + suite). Dura circa 8-10 minuti la sola suite, 11-12 con la ricostruzione: va lanciata in
  background. Un cluster da solo, 1-3 minuti.
- Per capire cosa e' successo dentro la copia: salvare il modulo (`cp src/X.psm1 $TEMP/X.bak`), aggiungere `Write-Host`,
  rilanciare il solo file, ripristinare.
- Applicazione vera, a copia verde: `pwsh tools/rename/Export-LegacyKeys.ps1 -Root .`, poi
  `Invoke-Rename.ps1 -Kind function,parameter,variable,key,json-key,string,embedded-key -Apply`, poi `manual.py` sul worktree,
  poi `ci/Invoke-PrValidation.ps1` in background (il test flaky `Smistatore.Tests.ps1:3498` D59 si rilancia da solo e si conta).

*Regole di decisione trovate (tutte nello scanner `IdentifierScan.psm1`, con test in `Rename.Tests.ps1`).* Argomento di
`.Contains/.ContainsKey/.Remove` = chiave; nome dato a `Remove-Variable` = variabile; una tabella nel corpo di un `It` non e' un
caso di `-ForEach`; il motivo di un lancio (chiavi `Motivo`/`Situazione`, `-Motivo`, secondo argomento di `New-Lancia`) che
coincide con uno stato resta un valore; un nome tra apici in un messaggio, o un nome camelCase dentro un testo, che e' una
chiave, e' un riferimento alla chiave e prende il nome nuovo; nei test, `Should -Throw/-BeLike/-Match '*nome*'` segue la
rinomina solo se il nome e' composto o ha il `-` dei parametri (una parola italiana sola e' testo: `*motivo*`, `*titolo*`).
Righe per occorrenza (`string-occurrences.csv`): solo dove la posizione non basta; ognuna ha il motivo.

*Strade provate e scartate.*
- Rinominare solo le chiavi che non coincidono con un parametro: le 406 che coincidono passano per splatting; si spezzerebbe
  la corrispondenza chiave-parametro (decisione del coordinatore: strada per cluster).
- Una regola unica «ogni stringa uguale a una chiave si rinomina»: rinomina i valori dello stesso nome (verde, rossa, i nomi
  dei topic) — da qui i 41 «vocabolari di valori» lasciati com'e'.
- Applicare le righe `accessor` a qualunque comando: rinomina il testo passato a `New-Attesa` e simili; ora vale solo per
  `Get-Campo` e i comandi che leggono proprieta'.
- Tabelle senza distinzione di maiuscole (`@{}`, `ConvertFrom-Json`, `[hashtable]::new($ht)`): fondono `Chi`/`chi`; l'inglese ha
  la stessa prima lettera dell'italiano e le tabelle del generatore sono `Ordinal`.
- Regola larga per le parole singole nelle aspettative dei test (`*motivo*`): rompe i messaggi in italiano; scartata.

### Passo applicazione: stato finale (4/12)

Applicati al repo funzioni, parametri, variabili, chiavi, chiavi JSON e stringhe (51.227 posizioni in 92 file) in un commit
solo, con la validazione intera verde: 2.789 test passati e 0 falliti, 128 casi degli hook come attesi, 0 violazioni (prima: 2.761, 128, 0;
+22 test degli attrezzi e +1 di StoredData, il resto sono i test degli attrezzi aggiunti dopo quella misura). Rimisura di partenza sulla copia: 118 fallimenti su 2.706.

*Regole nuove dello scanner* (ognuna con il suo test in `tests/Rename.Tests.ps1`): la tabella che descrive un campo (Chiave e
Proprieta sono nomi, Etichetta e' testo); l'argomento di `Get-Campo`/`Set-Impostazione -Nome` e' una chiave anche se nominato solo
li'; un messaggio con `$(...)` cita la chiave tra apici; un nome dopo `?` o `&` e' un parametro di indirizzo; i parametri degli
script `.ps1`; una chiave tra apici in una tabella e' un dato; titoli e classi di `Format-Tabella`/`Format-Cella` sono testo; le
attese su `.Keys`/`.PSObject.Properties.Name` e gli elenchi di soli nomi di chiave (con almeno un nome composto) sono nomi; un
membro assegnato su una tabella splattata e' un parametro; codice scritto in una stringa (funzioni Verbo-Nome, parametri,
`` `$Nome `` di uno script con `param(`); segnaposto `__stato__`; uno stato attaccato a un trattino (`sid-nuova`) resta; l'attesa su
`.Motivo` confronta un motivo; gli indici di `$Matches` e `.Groups` sono nomi di gruppo della regex. `Invoke-Rename`: righe per occorrenza con `riga#n`, valide anche per nomi citati e chiavi di tabella;
nomi di funzione nei JSON di `config/`; il controllo dei nomi di comando guarda solo PowerShell, non le funzioni caricate nella
sessione. `Export-Identifiers`: una chiave lasciata com'e' resta anche citata.

*Corretto dell'ereditato.* Non erano valori ma nomi: `Apri`, `SenzaTest`, `ProvaUmana`, `Raggruppa` (parametri passati per
splatting), `Azione` (campo). Erano valori tradotti per errore: `limite` (Smistatore), `funzionalita`, `validazione`,
`predecessori`, `attesa` (Telegram), il titolo `A` dei test. Era una chiave lasciata italiana: `aggiornamentoAutomatico`,
`pausaSistema`. `vista` (identificativo di problema salvato) ora resta: la lettura doppia lo convertiva. Le patch a mano di
`Memoria` (sorgente e test) sono diventate regole. La regola `` `$Nome `` toccava un testo col dollaro: ora vale solo negli script.

*Sorgenti cambiati per la lettura doppia.* I parametri della query della vista (`ConvertFrom-PageNames`) e i file di `config/`
(`Get-Config`, `Read-ConfigConOverride`) passano dalla mappa dei nomi vecchi. I test della mappa spedita (`StoredData`) la leggono
come il modulo e controllano che non sia vuota.

*Patch a mano rimaste* (`tools/rename/prova/manual.py`, ognuna col motivo): sezioni `limiti`/`supervisore` di `Impostazioni`
(nome di file e chiave diversi); tre espressioni regolari che cercano nomi nel codice (`DatiIsolati`, `Grafo`, il `-Segui` di
`Comune`, che accetta anche il nome vecchio per una vista avviata prima dell'aggiornamento); l'elenco atteso delle funzioni di
`Decisioni` ordinato. Righe per occorrenza: `tools/rename/string-occurrences.csv`, ognuna col motivo.

*Ponte sui parametri (4/12, commit successivo).* I sei script chiamati da fuori (`setup/Install-Attrezzi.ps1`, `src/Smistatore.ps1`,
`src/Supervisore.ps1`, `src/Vista.ps1`, `src/card.ps1`, `src/memoria.ps1`) accettano i nomi italiani dei parametri come `[Alias]`:
la versione di prima che si aggiorna (`Install-Attrezzi.ps1 -Regole -Hook -Pianificazione -RadicePrincipale`), le attivita'
pianificate gia' registrate (`Vista.ps1 -Html -Segui`) e i brief (`card.ps1 -Tipo -Titolo -SenzaTest`) continuano a funzionare.
Il contratto e' `tests/LegacyParameterNames.Tests.ps1`. I nomi dei file non sono cambiati, quindi i tre script d'ingresso non
hanno ancora bisogno di uno script-ponte; serviranno con la rinomina dei file. Gli alias si tolgono con una PR a parte, quando
nessun PC e' piu' sulla versione italiana. Restano valori italiani con nome di controllo del supervisore (`controllo-smistatore`)
e i vocabolari di valori elencati sopra.
