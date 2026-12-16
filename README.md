# DaScript

Raccolta di script per **MSP, sysadmin e assistenza IT su Windows**. Obiettivo: automatizzare operazioni ricorrenti senza aggiungere complessità inutile.

## Avvio rapido

Da **Windows PowerShell 5.1** (come amministratore per Windows Update e per modificare le schede di rete), senza installare nulla:

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
```

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1' | iex
```

Windows Update parte subito, con **riavvii automatici e chiusura forzata delle applicazioni**: salvare il lavoro prima. Opzioni, prerequisiti e rischi nel README di ciascuno script.

Anteprima con dati simulati, senza elevazione né modifiche al sistema:

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1'))) -Preview
```

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1'))) -Preview
```

## Script

| Script | Funzione | Stato |
| --- | --- | --- |
| [Aggiornamenti Windows](windows/windows-update/README.md) | Installa gli aggiornamenti Windows per categoria; gestisce riavvii, ripresa e pulizia | Da collaudare sul campo |
| [IP Config](windows/ip-config/README.md) | Profili IPv4, cambio rapido DHCP/statico e diagnostica della scheda | Da collaudare sul campo |

## Piattaforme

Gli script sono progettati considerando Windows 10, Windows 11 e Windows Server, incluse varianti Enterprise, LTSC e IoT Enterprise e, dove non serve una GUI, Server Core. La compatibilità viene valutata attraverso documentazione Microsoft e controlli delle funzionalità disponibili; eventuali limitazioni specifiche sono riportate nel README dello script.

Le operazioni sensibili, in particolare i riavvii dei server, richiedono un consenso esplicito.

## Struttura

- `windows/<script>/`: uno script per cartella con `README.md`, worker PowerShell, `bootstrap.ps1`, interfaccia in `tui/` e test in `tests/`.
- `ui/`: pochi componenti comuni (palette, sfondo, checklist, barre, separatori, versione nel footer) per le interfacce console in Go con [Bubble Tea](https://github.com/charmbracelet/bubbletea); la logica operativa resta in PowerShell.
- `tools/`: `build.ps1` (compilazione e pacchetti), `test.ps1` (verifiche senza effetti sul sistema), `publish.ps1` (release, usato dal workflow).
- `.github/workflows/release.yml`: verifiche, build e pubblicazione a ogni push su `main`.

## Versioni e release

A ogni push su `main` il workflow pubblica la release `v0.0.N`, con `N` il numero di esecuzione del workflow: una sola versione per tutti gli script, nessun commit automatico. Numeri saltati dopo build fallite o push ravvicinati sono normali. La release contiene uno ZIP per script e architettura (`DaScript-<Script>-<amd64|arm64|386>.zip`) con l'eseguibile e il worker, entrambi marcati con la versione. Il footer di ogni interfaccia mostra in basso a destra la versione in esecuzione; le build locali non ne mostrano.

I bootstrap scaricano sempre il pacchetto dell'ultima release da `releases/latest/download/`, senza fissare tag o hash. Dopo una pubblicazione riuscita e verificata il workflow elimina le release automatiche precedenti e i loro ZIP; i tag `v0.0.*` restano per ritrovare i sorgenti di ogni build. Una build fallita lascia disponibile l'ultima release funzionante. I tag `v0.0.*` sono riservati al workflow; le altre release (per esempio driver o materiali futuri) non vengono toccate.

## Sviluppo

Richiede Go (versione in [`go.mod`](go.mod)). Dalla radice del repository, in Windows PowerShell 5.1:

```powershell
.\tools\build.ps1
```

Compila l'interfaccia di ogni script accanto al suo worker, per l'avvio locale (es. `.\windows\ip-config\IPConfig.ps1 -Preview`). `.\tools\build.ps1 -Version 0.0.1` produce in `dist\` gli ZIP come in CI.

```powershell
.\tools\test.ps1
```

Sintassi PowerShell 5.1, test in `windows\*\tests` e `go vet`/`go test`, con arresto al primo errore; da PowerShell elevata. Nessun aggiornamento, riavvio o modifica di rete.

### Aggiungere uno script

1. Cartella `windows/<nome>/` con `README.md`, worker `<Nome>.ps1`, `bootstrap.ps1`, `tui/` e `tests/`, sul modello degli script esistenti.
2. Nel worker la riga `$DaScriptVersion = ''` (la build la sostituisce con la versione); nel footer della TUI `ui.WithVersion`.
3. Una riga in `$Scripts` di `tools/build.ps1`: workflow, pacchetti e pubblicazione non cambiano.

## Regole di sviluppo

Vedi [AGENTS.md](AGENTS.md): niente supposizioni, soluzioni native e semplici, controlli e test proporzionati, errori espliciti.

## Sicurezza

Gli script possono richiedere privilegi amministrativi ed eseguire modifiche al sistema. Leggere codice e README prima dell'uso, specialmente per esecuzioni remote con `irm | iex`: l'avvio si affida a GitHub e al controllo del repository, senza verifica crittografica separata dei pacchetti. Provare prima in un ambiente di test.
