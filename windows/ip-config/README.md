# IP Config

Configurazione IPv4 sul campo da un'unica schermata console: quale scheda si sta usando, se ha link e indirizzo DHCP, passaggio a un IP manuale e ritorno in automatico. Il flusso riprende [Simple IP Config](https://github.com/KurtisLiggett/Simple-IP-Config).

- `tui/`: interfaccia `DaScript-IPConfig.exe` (Go, Bubble Tea, Bubbles, Lip Gloss); tema comune in [`ui/`](../../ui).
- `IPConfig.ps1`: logica Windows in Windows PowerShell 5.1. Avviato dall'interfaccia come processo nascosto, riceve una richiesta JSON per riga e risponde allo stesso modo.

## Avvio

Da Windows PowerShell 5.1. Senza privilegi di amministratore le schede si leggono ma non si modificano: in alto compare `SOLA LETTURA` e ogni modifica viene rifiutata con il motivo.

- **Dal bootstrap** (pacchetto dell'ultima release, nessuna installazione di Go). Scarica `DaScript-IPConfig-<amd64|arm64|386>.zip` da `releases/latest/download/`, lo estrae in una cartella temporanea, controlla che contenga eseguibile e worker e li avvia; al termine la cartella viene rimossa, le preferenze restano. Prima della prima release automatica il download fallisce con un messaggio. Il pacchetto non ha una verifica crittografica separata: l'avvio si affida a GitHub e al controllo del repository.

  ```powershell
  irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1' | iex
  ```

  Anteprima: `& ([scriptblock]::Create((irm '<stesso URL>'))) -Preview`.
- **Avvio locale** dalla radice del repository: `.\tools\build.ps1` (richiede Go, versione in [`go.mod`](../../go.mod)) compila `DaScript-IPConfig.exe` accanto allo script, poi `.\windows\ip-config\IPConfig.ps1` (oppure `-Preview`).
- **Anteprima senza compilare**: `go run ./windows/ip-config/tui preview`. Schede, lease e operazioni simulati: nessuna elevazione, nessuna modifica, nessuna preferenza scritta.

## Uso

In alto: nome PC, scheda di destinazione con MAC, `[predefinita]`, stato (`LINK ATTIVO`, `CAVO SCOLLEGATO`, per il Wi-Fi `NON CONNESSA`, `DISABILITATA`, `SCHEDA ASSENTE`, `STATO SCONOSCIUTO`) e velocità. A sinistra i profili con ricerca; a destra stato, configurazione da applicare e azioni; in basso ultimo esito, tasti validi e, a destra della barra dei tasti funzione, la versione in esecuzione (es. `v0.0.12`, assente nelle build locali). Lo stato si rilegge da solo ogni secondo, senza toccare bozza e focus. I riquadri colorati sono verde a posto, ambra in attesa o da verificare, rosso problema (anche lampeggiante), sempre con il testo. Funzionano anche clic e rotellina.

| Tasto | Azione |
| --- | --- |
| `/` | cerca per nome o parte dell'indirizzo |
| `↑` `↓`, `Invio` | scorre i profili e carica quello scelto nella bozza (la rete non cambia) |
| `→` `←`, `Tab` `Shift+Tab` | tra elenco e modulo, tra i campi |
| `Spazio` | DHCP/Manuale, DNS automatici/manuali |
| `F2` | schede: `Invio` destinazione per la sessione, `P` predefinita per DaScript, `V` mostra/nasconde le virtuali |
| `F3` | comprime o espande l'elenco (compresso all'avvio sotto 90 colonne) |
| `F5` | rilegge subito lo stato |
| `F6` | prepara IP e DNS automatici |
| `F7` | rilascia il lease DHCP, dopo conferma: la scheda resta senza IPv4 fino al rinnovo |
| `F8` | rinnova il lease DHCP e riporta l'esito |
| `F9` | abilita la scheda, oppure la disabilita dopo conferma |
| `F10` | applica la bozza valida alla sola scheda indicata |
| `Ctrl+S` | salva la bozza come profilo: stesso nome lo aggiorna, un nome diverso crea un nuovo profilo (anche copia di quello caricato) |
| `Ctrl+N` | nuovo profilo vuoto con IP manuale |
| `Ctrl+R`, `Canc` | rinomina o elimina (dopo conferma) il profilo evidenziato nell'elenco |
| `Ctrl+O`, `Ctrl+X` | importa profili da un file JSON, esporta in un nuovo file (proposto in Documenti) |
| `Esc` | annulla, svuota la ricerca o torna all'elenco |
| `Ctrl+C` | esce (non durante un'operazione in corso) |

Indirizzo come `172.16.30.50/24` o `172.16.30.50/255.255.255.0`; senza suffisso vale il prefisso proposto (`/24` per i modelli `192.168.`, `172.16.`, `10.0.`, modificabile). Gateway e DNS facoltativi con IP manuale; il gateway deve stare nella subnet. Non sono accettati indirizzo di rete o broadcast, loopback, multicast, `0.x` e `240.x`+.

Dopo ogni operazione lo stato viene riletto e l'esito riporta i valori effettivi; se Windows riporta valori diversi da quelli richiesti, l'esito lo dice. Attivazione del DHCP e acquisizione del lease sono segnalate separatamente. Il tempo di attesa DHCP è contato da quando DaScript osserva la scheda con link, DHCP attivo e nessun lease; un indirizzo `169.254.x.x` è mostrato come APIPA senza attribuire una causa.

## Cosa modifica

Solo la scheda indicata, solo IPv4, e solo la parte che cambia (modo, indirizzo e gateway, DNS). Prima di ogni modifica il worker ricontrolla privilegi, GUID e MAC della scheda.

- IPv4: `netsh interface ipv4 set address` (`source=dhcp`, oppure `source=static` con indirizzo, maschera e `gateway` o `none`). Con IP manuale sostituisce indirizzi e gateway della scheda: se ce ne sono altri oltre a quelli del modulo (mostrati come *Altri*), `F10` chiede conferma elencando cosa rimuove. Con IP manuale e link attivo attende fino a 10 secondi il controllo di Windows sugli indirizzi duplicati: se l'indirizzo risulta `Duplicate` l'esito segnala il conflitto e i DNS non vengono modificati.
- DNS: `netsh interface ipv4 set dnsservers` / `add dnsservers`, mantenendo l'impostazione di registrazione DNS esistente.
- Lease: metodi `ReleaseDHCPLease` e `RenewDHCPLease` di `Win32_NetworkAdapterConfiguration`. Scheda: `Enable-NetAdapter` / `Disable-NetAdapter`.
- Se una sessione RDP (porta configurata) o SSH (22) in ingresso via IPv4 passa dalla scheda, applicazione, rilascio e disattivazione chiedono conferma indicandola. Gli strumenti di assistenza che si collegano in uscita non sono riconosciuti: valutare prima di cambiare la scheda in uso.

Metriche, priorità di Windows, IPv6 e le altre schede restano invariati.

## Preferenze

`%LOCALAPPDATA%\DaScript\IPConfig\settings.json`, per utente: profili, scheda predefinita (GUID e nome) e visibilità delle schede virtuali. Al primo avvio contiene DHCP e i tre modelli; i modelli eliminati non vengono ricreati. Restano dopo un nuovo avvio via bootstrap. Nessuna configurazione viene riapplicata all'avvio. Un file illeggibile o con profili non validi non viene sovrascritto: le modifiche valgono solo per la sessione e l'errore è mostrato. L'importazione salta profili non validi o con nome già presente; l'esportazione non sovrascrive file esistenti.

## Limiti

- Le schede con stato *Not Present* (hardware rimosso) non sono elencate: la preferita assente è indicata come `SCHEDA ASSENTE` e nessuna operazione passa a un'altra scheda da sola.
- Una policy di esecuzione impostata da GPO o la modalità linguaggio vincolato (AppLocker/WDAC) possono impedire l'avvio del worker: l'interfaccia si ferma mostrando l'errore di PowerShell.
- Durante un rinnovo (fino a 3 minuti di attesa) lo stato non si aggiorna.

## Da validare

Conferma solo per rilascio, disattivazione e applicazioni che rimuovono valori extra o interrompono sessioni remote; aggiornamento ogni secondo; `F7`/`F8`/`F9`; segnalazione del conflitto IP (due dispositivi con lo stesso indirizzo); `Ctrl+R`, `Canc`, `Ctrl+O`, `Ctrl+X` per i profili; prefisso proposto `/24`; gateway fuori subnet rifiutato (Windows lo consente con un avviso). I tasti vanno provati anche nella console classica (conhost) e in Windows Terminal, dove alcune combinazioni possono essere intercettate.

## Compatibilità

L'eseguibile richiede Windows 10 / Server 2016 o successivi ([requisiti di Go](https://go.dev/wiki/MinimumRequirements#windows)) e una console con [sequenze VT](https://learn.microsoft.com/en-us/windows/console/console-virtual-terminal-sequences). I cmdlet usati (moduli NetAdapter, NetTCPIP, DnsClient) sono documentati per Windows Server 2016 e successivi; [`Win32_NetworkAdapterConfiguration`](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-networkadapterconfiguration) da Windows Vista / Server 2008. Non serve interfaccia grafica: anche Server Core, se la console supporta le sequenze VT. `NO_COLOR` attiva la versione monocromatica.

## Test

```powershell
.\tools\test.ps1
```

Esegue anche i test di Windows Update; solo IP Config: `go test ./windows/ip-config/...` e gli script in `.\windows\ip-config\tests\`. `Test-ApplyIPv4.ps1` carica le funzioni del worker con scheda e `netsh` sintetici e verifica quali comandi partono per ogni tipo di modifica (nessuna, solo DNS, DHCP ↔ manuale, indirizzi extra, conflitto IP, scheda cambiata): `set address` deve partire negli stessi casi in cui l'interfaccia chiede conferma. I test Go percorrono da tastiera i flussi dell'anteprima, le conferme, la sola lettura, i profili, le preferenze (anche file illeggibile) e import/export; uno avvia il worker reale in sola lettura (`-short` lo salta). Il test del bootstrap usa pacchetti locali e non scarica nulla. Le modifiche reali alle schede (DHCP ↔ statico, lease, abilitazione) non sono ancora state collaudate: farlo su una VM con due schede, secondo la verifica di accettazione della issue.
