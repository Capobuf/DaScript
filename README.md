# DaScript

Raccolta di script per **MSP, sysadmin e assistenza IT su Windows**. Obiettivo: automatizzare operazioni ricorrenti senza aggiungere complessità inutile.

## Avvio rapido — aggiornamenti Windows

Aprire **Windows PowerShell 5.1 come amministratore** ed eseguire:

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
```

L'esecuzione parte subito, con **riavvii automatici e chiusura forzata delle applicazioni**: salvare il lavoro prima. Sono attive tutte le categorie (ordinari, facoltativi, driver, firmware, feature update) tranne l'upgrade a Windows 11, che va attivato esplicitamente; le categorie si cambiano anche durante l'esecuzione. Su Windows Server partono i soli ordinari e serve `-AllowServerReboot`. Al termine l'esito resta in console e non rimane nulla di DaScript sul sistema. Anteprima senza modifiche: aggiungere `-Preview` (vedere [opzioni, prerequisiti e rischi](windows/windows-update/README.md)).

## Script

| Script | Funzione | Stato |
| --- | --- | --- |
| [Aggiornamenti Windows](windows/windows-update/README.md) | Installa gli aggiornamenti Windows per categoria; gestisce riavvii, ripresa e pulizia | v2 in sviluppo |
| [IP Config](windows/ip-config/README.md) | Profili IPv4, cambio rapido DHCP/statico e diagnostica della scheda | Funzionamento reale da collaudare; release non ancora pubblicata |

## Piattaforme

Gli script sono progettati considerando Windows 10, Windows 11 e Windows Server, incluse varianti Enterprise, LTSC e IoT Enterprise e, dove non serve una GUI, Server Core. La compatibilità viene valutata attraverso documentazione Microsoft e controlli delle funzionalità disponibili; eventuali limitazioni specifiche sono riportate nel README dello script.

Le operazioni sensibili, in particolare i riavvii dei server, richiedono un consenso esplicito.

## Struttura

- `windows/<script>/`: uno script per cartella, con README.
- `ui/`: pochi componenti comuni (palette, sfondo, checklist, barre, separatori) per le interfacce console in Go con [Bubble Tea](https://github.com/charmbracelet/bubbletea); la logica operativa resta in PowerShell.

## Regole di sviluppo

Vedi [AGENTS.md](AGENTS.md): niente supposizioni, soluzioni native e semplici, controlli e test proporzionati, errori espliciti.

## Sicurezza

Gli script possono richiedere privilegi amministrativi ed eseguire modifiche al sistema. Leggere codice e README prima dell'uso, specialmente per esecuzioni remote con `irm | iex`. Provare prima in un ambiente di test.
