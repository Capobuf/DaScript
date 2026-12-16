# IP Config

Configurazione IPv4 sul campo da un'unica schermata console: quale scheda si sta usando, se ha link e indirizzo DHCP, passaggio a un IP manuale e ritorno in automatico. Il flusso riprende [Simple IP Config](https://github.com/KurtisLiggett/Simple-IP-Config).

**Stato: prima consegna, solo anteprima dell'interfaccia.** Schede, lease e applicazioni sono simulati: nessuna elevazione, nessuna modifica alla rete, nessuna preferenza salvata. Il funzionamento reale (logica Windows in PowerShell 5.1, preferenze in `%LOCALAPPDATA%`, bootstrap con eseguibile verificato) arriva con la seconda consegna.

- `tui/`: interfaccia `DaScript-IPConfig.exe` (Go, Bubble Tea, Bubbles, Lip Gloss); tema comune in [`ui/`](../../ui).

## Anteprima

Dalla radice del repository, con Go (versione in [`go.mod`](../../go.mod)):

```powershell
go run ./windows/ip-config/tui preview
```

In alto restano sempre nome PC, scheda di destinazione con il MAC sotto il nome, indicazione `[predefinita]`, stato del link e velocità. A sinistra i profili con ricerca e `+ Nuovo`, a destra stato, configurazione da applicare e azioni; in basso l'ultimo esito, i tasti validi per il campo attivo e la barra dei tasti funzione. Ogni tasto compare tra parentesi accanto alla sua descrizione, per esempio `Scheda [F2]`. Lo stato è riassunto in riquadri colorati (IPv4, gateway, DHCP): verde a posto, ambra in attesa o da verificare, rosso problema; cavo scollegato, scheda assente e indirizzo APIPA lampeggiano, sempre con il testo che dice lo stato. Lo stato si aggiorna da solo ogni secondo (l'ora dell'ultima lettura è nel titolo *Stato*); la bozza non viene mai toccata dall'aggiornamento. La selezione è una barra ambra dove sta il focus e grigia altrove; il profilo caricato è indicato da `■`, i campi diversi dalla scheda da `*`. Sulle finestre alte le righe si distanziano e il contenuto resta centrato.

Carattere e dimensione del testo sono del terminale, non del programma: in Windows Terminal *Impostazioni → profilo → Aspetto → Tipo di carattere* e `Ctrl+=`/`Ctrl+-` o `Ctrl`+rotellina; nella console classica *Proprietà → Tipo di carattere*.

Con il mouse: clic su un profilo lo carica, su scheda in alto apre la scelta, su opzioni, campi (il cursore va dove si clicca) e pulsanti come da tastiera; anche i tasti in fondo e i pulsanti delle domande sono cliccabili; la rotellina scorre l'elenco.

| Tasto | Azione |
| --- | --- |
| `/` | cerca per nome o parte dell'indirizzo |
| `↑` `↓`, `Invio` | scorre i profili e carica quello scelto nella bozza (la rete non cambia) |
| `→` `←` | dall'elenco al modulo (ultimo campo usato) e ritorno: `←` dalla prima opzione, dal primo pulsante o a inizio campo |
| `Tab` `Shift+Tab` | sposta il focus; nei campi anche `↑` `↓` e `Invio` |
| `Spazio`, `←` `→` | DHCP/Manuale, DNS automatici/manuali; tra i pulsanti delle azioni |
| `F2` | schede: `Invio` destinazione per la sessione, `P` predefinita per DaScript, `V` mostra/nasconde le virtuali |
| `F3` | comprime o espande l'elenco (compresso all'avvio sotto 90 colonne) |
| `F5` | aggiorna subito lo stato, senza attendere l'aggiornamento automatico |
| `F6` | prepara IP e DNS automatici |
| `F7` | rilascia il lease DHCP della scheda, dopo conferma (`F7` o `Invio`): resta senza IPv4 fino al rinnovo |
| `F8` | rinnova il lease DHCP e riporta l'esito |
| `Ctrl+N`, `+ Nuovo` | nuovo profilo: bozza vuota con IP manuale, entra nell'elenco quando si salva |
| `Ctrl+S` | salva la bozza come profilo (stesso nome: sostituisce) |
| `F10` | applica subito la bozza valida alla sola scheda indicata; l'esito riporta i valori letti dopo |
| `Esc` | annulla, svuota la ricerca o torna all'elenco |
| `Ctrl+C` | esce |

Rilascio e rinnovo agiscono subito sulla scheda, non sulla bozza, e solo con DHCP attivo e link presente; altrimenti il messaggio dice perché.

Solo in anteprima: `Alt+1` collega/scollega il cavo della scheda selezionata, `Alt+2` inserisce/rimuove la scheda USB predefinita, `Alt+3` fa fallire la prossima operazione (anche cliccabili in alto). La rete *Ethernet* ha un server DHCP simulato (lease dopo 3 s), la *Ethernet USB* no (dopo 8 s indirizzo `169.254.x.x`, senza attribuire una causa; il rinnovo lì fallisce). Indirizzi e MAC sono di documentazione (RFC 5737, RFC 7042); il profilo `172.16` serve solo a provare la ricerca.

Indirizzo: `172.16.30.50/24`, oppure con maschera `172.16.30.50/255.255.255.0`; senza suffisso vale il prefisso proposto (i modelli `192.168.`, `172.16.`, `10.0.` propongono `/24`). Gli ottetti restano tutti modificabili e si può incollare un indirizzo completo. Gateway e DNS sono facoltativi con IP manuale; il gateway deve stare nella subnet. Con IP manuale i DNS sono manuali (vuoto = nessuno). Non sono accettati indirizzo di rete o broadcast, loopback, multicast, `0.x` e `240.x`+.

## Da validare

Scelte prese in assenza di indicazioni nella richiesta: conferma con riepilogo prima di rilasciare il lease (applicazione e rinnovo partono subito), aggiornamento automatico ogni secondo, `F7`/`F8` per rilascio e rinnovo con i tasti di simulazione spostati su `Alt+1`–`Alt+3`, nuovo profilo come bozza vuota salvata poi con `Ctrl+S`, prefisso proposto `/24` per i modelli, gateway fuori subnet rifiutato (Windows lo consente con un avviso), uscita con `Ctrl+C`, `F3` per comprimere l'elenco. I tasti proposti vanno provati anche nella console classica (conhost) e in Windows Terminal, dove alcune combinazioni possono essere intercettate.

## Compatibilità

L'eseguibile richiede Windows 10 / Server 2016 o successivi ([requisiti di Go](https://go.dev/wiki/MinimumRequirements#windows)) e una console con [sequenze VT](https://learn.microsoft.com/en-us/windows/console/console-virtual-terminal-sequences): se non si attivano l'avvio si ferma con errore. `NO_COLOR` attiva la versione monocromatica, con `»` al posto della barra di selezione e `< >` attorno ai pulsanti.

## Test

```powershell
go test ./windows/ip-config/...
```

I test percorrono da tastiera i cinque flussi della richiesta (arrivo, profilo esistente, IP al volo, ritorno al DHCP, cambio scheda), con errore di validazione, scheda assente e applicazione fallita; provano rilascio e rinnovo, nuovo profilo, lampeggio, frecce e clic simulati, la barra di selezione con e senza colori, e verificano che lo schermo resti nelle dimensioni da 20×5 a 220×100.
