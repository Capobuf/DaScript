# Aggiornamenti Windows

Installa gli aggiornamenti Windows per categoria tramite le API native **Windows Update Agent (WUA)** e la sorgente già configurata (Windows Update, Microsoft Update o WSUS). Un task temporaneo `SYSTEM` riavvia quando WUA lo richiede e riprende al boot, fino a due scansioni consecutive senza aggiornamenti idonei. A fine esecuzione non resta nulla di DaScript sul sistema.

- `bootstrap.ps1`: scarica il pacchetto dell'ultima release DaScript e avvia il worker.
- `WindowsUpdate.ps1`: worker e orchestrazione (Windows PowerShell 5.1).
- `tui/`: interfaccia console `DaScript-WindowsUpdate.exe` (Go, Bubble Tea); componenti comuni in [`ui/`](../../ui).

## Avvio

Da **Windows PowerShell 5.1 come amministratore**:

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
```

L'esecuzione parte subito, senza domande: su PC con tutte le categorie tranne l'upgrade a Windows 11, su Server con i soli ordinari. **L'avvio autorizza riavvii automatici senza preavviso e la chiusura forzata delle applicazioni**: salvare il lavoro prima. Su Windows Server serve `-AllowServerReboot` (comando sotto), altrimenti l'avvio si ferma senza modifiche.

Un'unica schermata mostra categorie (in alto a sinistra), macchina (host, IPv4 e MAC dell'interfaccia della route predefinita, edizione, release, build), fase corrente, aggiornamento in corso con KB e posizione, barra, tempo trascorso, contatori (installati, in coda, esclusi, errori non risolti, riavvii verificati), attività e, in basso a destra, la versione in esecuzione (es. `v0.0.12`, assente nelle build locali). La barra riporta solo la percentuale reale di WUA per l'aggiornamento corrente; quando WUA non la fornisce scorre senza percentuale.

| Tasto | Azione |
| --- | --- |
| `↑` `↓`, `Spazio` | sceglie e attiva/disattiva una categoria durante l'esecuzione |
| `PgSu` `PgGiù` `Home` `Fine` | scorre l'attività |
| `S`, poi `S` | arresto: l'installazione in corso viene completata, poi nessun altro aggiornamento o riavvio |
| `Invio` | chiude la schermata finale |

Una categoria disattivata non avvia altri aggiornamenti (quello in corso si completa); una riattivata rientra in coda nello stesso passaggio. La scelta vale per l'esecuzione, anche dopo i riavvii, e non tocca le policy Windows Update. `Esc`, `Ctrl+C` e `Q` non chiudono il monitor. Nella console classica il pulsante di chiusura è disattivato durante l'esecuzione; se il monitor si chiude comunque (scheda di Windows Terminal chiusa, processo terminato, logoff) il worker lo tratta come un arresto. Il riavvio pianificato non conta come chiusura: dopo il boot il monitor si riapre al login dello stesso operatore (nessun autologon, nessuna credenziale salvata); finché nessuno accede l'esecuzione prosegue da sola. Rilanciando il comando durante un'esecuzione attiva si riapre il monitor senza avviarne un'altra. Worker ed eseguibile vengono copiati in `%ProgramData%` all'avvio: l'esecuzione, anche dopo i riavvii, resta sulla versione con cui è partita, anche se nel frattempo esce una release nuova.

Al termine resta la schermata finale con l'esito reale; sopra, nello scrollback della console, la cronologia completa: attività, installati, non installati, esclusi con motivo, errori. `Invio` chiude. Il motore è già fermo e la pulizia non attende la chiusura.

Avvio non interattivo (categorie e, su Server, consenso espliciti):

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1'))) -Categories Ordinary,Drivers -AllowServerReboot
```

Anteprima con dati simulati (nessuna elevazione, WUA, task, file runtime o riavvio): stesso comando con `-Preview`, oppure da una build locale (`.\tools\build.ps1`) `.\windows\windows-update\DaScript-WindowsUpdate.exe preview --scenario client|win10|server|errors|blocked`.

Durante un'esecuzione, da PowerShell amministratore:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:ProgramData\DaScript\WindowsUpdate\WindowsUpdate.ps1" -Action Status
```

`-Action Stop` richiede lo stop cooperativo; se il riavvio è già stato confermato a Windows, lo stop si applica al boot successivo, prima di altro lavoro.

## Categorie

| Categoria (`-Categories`) | Criterio WUA | PC | Server |
| --- | --- | --- | --- |
| Ordinari (`Ordinary`) | software non facoltativo (`BrowseOnly=false`), non upgrade | sì | sì (default) |
| Facoltativi (`Optional`) | software `BrowseOnly=true` (anteprime) | sì | no di default |
| Driver (`Drivers`) | `Type=2`, classe diversa da Firmware | sì | no di default |
| Firmware/BIOS/UEFI (`Firmware`) | `Type=2` con `DriverClass=Firmware` | sì | no di default |
| Feature update (`FeatureUpdate`) | classificazione Upgrades, titolo della stessa famiglia | sì | mai |
| Windows 11 (`Windows11`) | classificazione Upgrades con «Windows 11», solo su Windows 10 | no di default: va attivato | — |

Sempre esclusi: beta, upgrade di Windows Server, upgrade con destinazione non identificabile, classificazione non determinabile. Le esclusioni valgono solo per DaScript: nessuna policy Windows Update, WSUS, GPO o MDM viene modificata. Il filtro firmware è **best effort**: riconosce i pacchetti con classe INF `Firmware`, quella documentata per gli aggiornamenti firmware; la documentazione WUA però non elenca i valori di `DriverClass`, quindi il riconoscimento va confermato su hardware reale. Firmware incluso in pacchetti driver di altra classe resta in «Driver» (il monitor lo ricorda accanto alla categoria): per escluderlo occorre escludere anche i driver. WUA non espone la versione di destinazione degli upgrade: si usa il nome nel titolo e, in mancanza, l'upgrade viene escluso. Installare Windows 11 resta soggetto a requisiti hardware e licenza, e all'offerta della sorgente: se non offerto l'esito lo indica.

## Funzionamento e limiti

Flusso: riavvio pendente → scansione → filtri → per ogni aggiornamento, nell'ordine della scansione: controllo di arresto e categorie, download se serve, installazione (gli esclusivi da soli) → esiti → riavvio se richiesto da WUA → ripresa. Prima del riavvio lo stato è salvato e la decisione presa sotto lock (uno stop concorrente vince), poi `shutdown /r /t 0 /f`: nessun countdown, nessun riavvio che WUA non richieda.

Limiti: 8 riavvii, 3 tentativi per aggiornamento, 3 errori generali consecutivi, 30 passaggi per avvio del worker, 180 minuti per operazione WUA (poi annullamento cooperativo e, dopo 5 minuti, `Blocked`), 7 giorni per esecuzione, nuovo tentativo ogni 15 minuti. Se l'esito di un'operazione WUA è sconosciuto, nessuna nuova operazione o riavvio: esito `Blocked`. Lo stesso vale per un riavvio confermato a Windows e non avvenuto entro 15 minuti. In questi due casi lo stato resta sul disco e il comando di avvio riapre l'esito finché Windows non viene riavviato: solo un nuovo avvio prova che l'operazione non è più in corso, e da lì una nuova esecuzione può partire.

Un nuovo avvio di Windows è riconosciuto con un identificativo casuale in una chiave di registro volatile (`HKLM\SOFTWARE\DaScript-WindowsUpdate-Boot`): Windows la tiene in memoria e la perde solo a un arresto completo, quindi non dipende dall'orologio di sistema.

Esiti: `Completed`, `CompletedWithExclusions`, `CompletedWithErrors`, `Blocked`, `Stopped`. «Completato» significa solo che la sorgente configurata non offre altri aggiornamenti idonei: non certifica che il sistema sia sicuro o supportato.

Una sola esecuzione per macchina (mutex SYSTEM/Administrators). Stato in `%ProgramData%\DaScript\WindowsUpdate\state.json`, scritto in modo atomico; contiene scelte, fase, esiti e gli ultimi 400 eventi. La cartella contiene anche il codice eseguito come `SYSTEM`: viene creata con proprietario Administrators e accesso ai soli SYSTEM e Administrators. Ogni azione si ferma senza modifiche, indicando il percorso, se la cartella (o `%ProgramData%\DaScript`) esiste già con un altro proprietario o concede permessi ad altri account: va verificata e rimossa a mano. Le scelte di categoria fatte nel monitor passano da `categories.json` nella stessa cartella e le applica solo il worker. Nessun log persistente.

## Pulizia

A esecuzione conclusa (anche con stop o errore) il worker rimuove i due task, `state.json` e backup, la copia di worker ed eseguibile, la cartella runtime e la chiave di registro volatile; `%ProgramData%\DaScript` solo se creata dall'esecuzione e vuota. Il bootstrap elimina la propria cartella temporanea. La pulizia è silenziosa: compare un avviso solo se fallisce, se restano file o task, o se lo stato resta perché serve alla sicurezza (operazione WUA di esito sconosciuto o riavvio già confermato): in quel caso riavviare Windows, verificare il sistema e rilanciare il comando di avvio. Event Log, cronologia di Windows Update, cache WUA e cronologia PowerShell non vengono toccati.

## Sicurezza del bootstrap

`irm | iex` esegue con privilegi amministrativi il `bootstrap.ps1` presente su `main`. Il bootstrap scarica via HTTPS `DaScript-WindowsUpdate-<amd64|arm64|386>.zip` dall'ultima release (`releases/latest/download/`), lo estrae in una cartella temporanea, controlla che contenga `DaScript-WindowsUpdate.exe` e `WindowsUpdate.ps1` e avvia il worker; download fallito, ZIP illeggibile o incompleto fermano l'avvio senza modifiche. Il pacchetto non ha una verifica crittografica separata: l'avvio si affida a GitHub e al controllo del repository (chi controlla `main` e le release controlla il codice eseguito). Da sessione elevata la cartella temporanea è accessibile solo a SYSTEM e Administrators. Prima della prima release automatica il download fallisce con un messaggio: usare l'avvio locale.

## Compatibilità

Progettata, sulla base della documentazione Microsoft, per Windows 10 e 11 (anche Enterprise, Education, LTSC, IoT Enterprise) e Windows Server 2016 e successivi (Standard/Datacenter, anche **Server Core**: l'interfaccia è solo console). Client/server sono distinti con `Win32_OperatingSystem.ProductType`, Windows 10/11 con la build (11 da 22000), non con i nomi localizzati delle edizioni.

- Requisiti: Windows PowerShell 5.1 ([incluso](https://learn.microsoft.com/en-us/powershell/scripting/windows-powershell/wmf/overview) da Windows 10 1607 e Server 2016), amministratore, servizio Windows Update, Utilità di pianificazione, CIM, `Add-Type` per il callback COM di WUA. Il minimo di Go per l'eseguibile è Windows 10 / Server 2016; build per x64, ARM64 e x86.
- Interfaccia: console classica (conhost), Windows Terminal o RDP, senza installazioni. Richiede le sequenze VT della console; se non si attivano (es. console legacy) l'avvio interattivo si ferma e si usa `-Categories`. `NO_COLOR` attiva la versione monocromatica. Il layout si adatta alle dimensioni e al ridimensionamento; nella console classica la finestra viene allargata a 110×35 se lo schermo lo consente (mai ridotta, impostazioni salvate non toccate), mentre in Windows Terminal dimensioni e chiusura restano del terminale.
- Unified Write Filter attivo: avvio rifiutato, usare la modalità di manutenzione UWF.

## Sviluppo e test

Avvio locale dalla radice del repository (richiede Go, versione in [`go.mod`](../../go.mod)): `.\tools\build.ps1` compila `DaScript-WindowsUpdate.exe` accanto a `WindowsUpdate.ps1`, poi `.\windows\windows-update\WindowsUpdate.ps1` (oppure `-Categories ...`). Le release si pubblicano da sole a ogni push su `main` (vedi il [README principale](../../README.md#versioni-e-release)).

```powershell
.\tools\test.ps1
```

I test PowerShell caricano solo le funzioni del worker con oggetti WUA, job e download sintetici: non installano aggiornamenti, non registrano task e non riavviano. Cartella runtime e chiave di avvio sono provate su una cartella temporanea e su una chiave volatile del test sotto `HKCU`, rimosse alla fine. `Test-UpdateLifecycle.ps1` richiede una PowerShell elevata (mutex e proprietario delle cartelle riservati agli amministratori). I test Go leggono stati prodotti dal vero `Save-State`. Restano da collaudare su VM con snapshot: installazioni e riavvii reali, ripresa al boot, Server, Windows 10 → 11, WSUS, UWF, RDP.

## Riferimenti

- [Windows Update Agent API](https://learn.microsoft.com/en-us/windows/win32/wua_sdk/portal-client) e [operazioni asincrone](https://learn.microsoft.com/en-us/windows/win32/wua_sdk/guidelines-for-asynchronous-wua-operations)
- [IUpdate: Type, Categories](https://learn.microsoft.com/en-us/windows/win32/api/wuapi/nn-wuapi-iupdate), [BrowseOnly](https://learn.microsoft.com/en-us/windows/win32/api/wuapi/nf-wuapi-iupdate3-get_browseonly), [DriverClass](https://learn.microsoft.com/en-us/windows/win32/api/wuapi/nf-wuapi-iwindowsdriverupdate-get_driverclass), [classe INF Firmware](https://learn.microsoft.com/en-us/windows-hardware/drivers/bringup/authoring-an-update-driver-package), [firmware tramite Windows Update](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/updating-device-firmware-using-windows-update)
- [InstallationBehavior.Impact](https://learn.microsoft.com/en-us/windows/win32/api/wuapi/ne-wuapi-installationimpact), [OperationResultCode](https://learn.microsoft.com/en-us/windows/win32/api/wuapi/ne-wuapi-operationresultcode), [codici di errore Windows Update](https://learn.microsoft.com/en-us/windows/deployment/update/windows-update-error-reference)
- [Win32_OperatingSystem](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-operatingsystem), [build Windows 11](https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information), [build Windows Server](https://learn.microsoft.com/en-us/windows/release-health/windows-server-release-info)
- [Sequenze VT della console](https://learn.microsoft.com/en-us/windows/console/console-virtual-terminal-sequences), [requisiti di Go per Windows](https://go.dev/wiki/MinimumRequirements#windows)
- [Chiavi di registro volatili (`REG_OPTION_VOLATILE`)](https://learn.microsoft.com/en-us/windows/win32/api/winreg/nf-winreg-regcreatekeyexa)
- [Contesti di sicurezza dei task](https://learn.microsoft.com/en-us/windows/win32/taskschd/security-contexts-for-running-tasks), [shutdown](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/shutdown), [UWF e aggiornamenti](https://learn.microsoft.com/en-us/windows/configuration/unified-write-filter/uwf-apply-windows-updates)
