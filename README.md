# DaScript

Per rivedere l'interfaccia dello script di aggiornamento, senza avviare aggiornamenti o riavvii, aprire [Anteprima.bat](windows/windows-update/Anteprima.bat) oppure eseguire dalla radice del repository:

```powershell
.\windows\windows-update\Anteprima.bat
```

La finestra consente di navigare tra le schermate con dati dimostrativi. Vedere [anteprima e avvio operativo](windows/windows-update/README.md).

## Avvio rapido — aggiornamenti Windows

Aprire **Windows PowerShell 5.1 come amministratore** ed eseguire:

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
```

Il comando scarica a ogni avvio l'**ultima versione pubblicata su `main`**, senza dover aggiornare l'URL. Installa aggiornamenti e può riavviare automaticamente il PC: salvare il lavoro prima di avviarlo. Su Windows Server chiede il consenso iniziale ai riavvii automatici: solo `s` autorizza l'avvio; Invio o qualsiasi altra risposta lo annullano. Vedere [opzioni, prerequisiti e rischi](windows/windows-update/README.md).

Raccolta di script PowerShell per **MSP, sysadmin e assistenza IT su Windows**. Obiettivo: automatizzare operazioni ricorrenti senza aggiungere complessità inutile.

Dopo l'avvio riuscito con il comando sopra, la sessione PowerShell interattiva si chiude e resta il monitor. In caso di errore la sessione resta aperta. Il bootstrap accetta `-KeepConsole` per mantenerla aperta; con `-NoMonitor` non richiede la chiusura.

## Script

| Script | Funzione | Stato |
| --- | --- | --- |
| [Aggiornamenti Windows](windows/windows-update/README.md) | Cerca, installa e verifica aggiornamenti Windows; gestisce riavvii e ripresa automatica | Prima versione |
| [IP Config](windows/ip-config/README.md) | Profili IPv4, cambio rapido DHCP/statico e diagnostica della scheda | Funzionamento reale da collaudare; release non ancora pubblicata |

## Piattaforme

Gli script sono progettati considerando Windows 10, Windows 11 e Windows Server dal 2019 con Desktop Experience, incluse varianti Enterprise, LTSC e IoT Enterprise. Server Core è escluso dal supporto. La compatibilità viene valutata attraverso documentazione Microsoft e controlli delle funzionalità disponibili; eventuali limitazioni specifiche sono riportate nel README dello script.

Le operazioni sensibili, in particolare i riavvii dei server, possono richiedere opzioni esplicite.

## Regole di sviluppo

Vedi [AGENTS.md](AGENTS.md): niente supposizioni, soluzioni native e semplici, controlli e test proporzionati, errori espliciti.

## Sicurezza

Gli script possono richiedere privilegi amministrativi ed eseguire modifiche al sistema. Leggere codice e README prima dell'uso, specialmente per esecuzioni remote con `irm | iex`. Provare prima in un ambiente di test.
