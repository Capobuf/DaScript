# DaScript

Script per **MSP, sysadmin e assistenza IT su Windows**: operazioni ricorrenti automatizzate, senza complessità inutile.

## Script

Da **Windows PowerShell 5.1**, senza installare nulla: ogni comando scarica e avvia l'ultima versione pubblicata. Gli script sono da collaudare sul campo.

### Aggiornamenti Windows

Installa gli aggiornamenti Windows per categoria; gestisce riavvii, ripresa e pulizia. Da PowerShell come amministratore. Parte subito, con **riavvii automatici e chiusura forzata delle applicazioni**: salvare il lavoro prima. [Opzioni e rischi](windows/windows-update/README.md)

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
```

Anteprima con dati simulati, senza elevazione né modifiche:

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1'))) -Preview
```

### IP Config

Profili IPv4, cambio rapido DHCP/statico e diagnostica della scheda. Le modifiche alle schede richiedono PowerShell come amministratore. [Opzioni e rischi](windows/ip-config/README.md)

```powershell
irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1' | iex
```

Anteprima con dati simulati, senza elevazione né modifiche:

```powershell
& ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1'))) -Preview
```

## Compatibilità

Windows 10, Windows 11 e Windows Server, incluse Enterprise, LTSC e IoT Enterprise e, dove non serve una GUI, Server Core. La compatibilità si basa sulla documentazione Microsoft e sulle funzionalità rilevate a runtime; i limiti specifici sono nel README di ogni script. I riavvii dei server richiedono un consenso esplicito.

## Versioni

Ogni push su `main` pubblica la release `v0.0.N` (`N` = numero di esecuzione del workflow), unica per tutti gli script, con uno ZIP per script e architettura (`DaScript-<Script>-<amd64|arm64|386>.zip`). Resta pubblicata solo l'ultima release; i tag `v0.0.*`, riservati al workflow, restano per ritrovare i sorgenti. Una build fallita lascia attiva la release precedente. La versione in esecuzione è in basso a destra nel footer di ogni interfaccia.

## Sviluppo

Richiede Go (versione in [`go.mod`](go.mod)). Dalla radice del repository, in Windows PowerShell 5.1:

```powershell
.\tools\build.ps1
```

Compila l'interfaccia di ogni script accanto al suo worker per l'avvio locale (es. `.\windows\ip-config\IPConfig.ps1 -Preview`), senza versione nel footer. Con `-Version 0.0.1` produce in `dist\` gli ZIP come in CI.

```powershell
.\tools\test.ps1
```

Sintassi PowerShell 5.1, test in `windows\*\tests`, `go vet` e `go test`, con arresto al primo errore. Da PowerShell elevata; nessun aggiornamento, riavvio o modifica di rete.

Struttura: `windows/<script>/` (README, worker PowerShell, `bootstrap.ps1`, interfaccia Go in `tui/`, `tests/`), `ui/` (componenti comuni delle interfacce [Bubble Tea](https://github.com/charmbracelet/bubbletea)), `tools/` (build, test, pubblicazione, parte comune dei test dei bootstrap) e `.github/workflows/release.yml`. Regole di sviluppo in [AGENTS.md](AGENTS.md).

Per aggiungere uno script:

1. Cartella `windows/<nome>/` sul modello degli script esistenti.
2. Nel worker la riga `$DaScriptVersion = ''` (la build la sostituisce con la versione); nel footer della TUI `ui.WithVersion`.
3. Una riga in `$Scripts` di `tools/build.ps1`: workflow, pacchetti e pubblicazione non cambiano.
4. Una sezione in [Script](#script) con i comandi `irm` di avvio e di anteprima.

## Sicurezza

Gli script possono richiedere privilegi amministrativi e modificare il sistema: leggere codice e README prima dell'uso e provare prima in un ambiente di test. `irm | iex` si affida a GitHub e al controllo del repository, senza una verifica crittografica separata dei pacchetti.
