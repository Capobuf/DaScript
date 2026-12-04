package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/charmbracelet/bubbles/viewport"
)

// Preview: the real screens fed with simulated state. No elevation, WUA, files, tasks or restarts.

type previewPlatform struct {
	host, caption, version string
	server, win10          bool
	available, defaults    []string
}

// Mirrors Get-CategoryChoice in WindowsUpdate.ps1.
var previewPlatforms = map[string]previewPlatform{
	"client": {"PC-DEMO", "Windows 11 Pro", "10.0.26100", false, false,
		[]string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate"},
		[]string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate"}},
	"win10": {"PC-DEMO", "Windows 10 Pro", "10.0.19045", false, true,
		[]string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate", "Windows11"},
		[]string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate"}},
	"server": {"SRV-DEMO", "Windows Server 2022 Standard", "10.0.20348", true, false,
		[]string{"Ordinary", "Optional", "Drivers", "Firmware"},
		[]string{"Ordinary"}},
}

func newPreview(scenario string) (*model, error) {
	key := scenario
	if scenario == "errors" || scenario == "blocked" {
		key = "client"
	}
	p, ok := previewPlatforms[key]
	if !ok {
		return nil, fmt.Errorf("scenario sconosciuto: %s (client, win10, server, errors, blocked)", scenario)
	}
	m := newSelectModel(p.host, p.caption+" "+p.version, p.available, p.defaults, p.server)
	m.onChoose = func(m *model) {
		s := newSim(p, m.categories(), scenario)
		m.mode, m.load, m.stop = modeRun, s.load, s.requestStop
		m.details = viewport.New(m.width, max(1, m.height-2))
	}
	return m, nil
}

type sim struct {
	mu     sync.Mutex
	frames []wuState
	next   int
	stopAt int // load count when stop was requested; 0 = none
}

func (s *sim) load() (*wuState, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.next++
	i := s.next
	if s.stopAt > 0 {
		i = s.stopAt
	}
	f := clone(s.frames[min(i, len(s.frames))-1])
	f.UpdatedUtc = time.Now().UTC().Format(time.RFC3339Nano)
	if s.stopAt > 0 {
		f.Events = append(f.Events, wuEvent{f.UpdatedUtc, "INFO", "Stop richiesto dall'operatore."})
		if f.ActiveOperation != "" && s.next-s.stopAt < 3 {
			f.Message = "Stop richiesto: attesa della conclusione dell'operazione " + f.ActiveOperation + "."
		} else {
			f.Status, f.Phase, f.ActiveOperation, f.Progress = "Stopped", "Stopped", "", nil
			f.Message = "Arrestato dall'operatore. Nessun altro riavvio verrà richiesto."
		}
	}
	return &f, nil
}

func (s *sim) requestStop() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopAt == 0 {
		s.stopAt = max(1, s.next)
	}
	return "Stop richiesto (simulato): il worker si ferma prima della prossima operazione.", nil
}

func clone(s wuState) wuState {
	data, _ := json.Marshal(s)
	var c wuState
	_ = json.Unmarshal(data, &c)
	return c
}

// newSim scripts a plausible run with the worker's own phases and messages.
func newSim(p previewPlatform, categories []string, scenario string) *sim {
	start := time.Now().UTC().Add(-47 * time.Minute)
	clock := start
	st := wuState{Status: "Running", Host: p.host, PlatformCaption: p.caption,
		PlatformVersion: p.version, Categories: categories, MaxReboots: 8,
		StartedUtc: start.Format(time.RFC3339Nano), Windows11UpgradeStatus: "NotRequested"}
	win11 := p.win10 && slices.Contains(categories, "Windows11")
	if win11 {
		st.Windows11UpgradeStatus = "Requested"
	}
	s := &sim{}
	add := func(n int) {
		for range n {
			s.frames = append(s.frames, clone(st))
		}
	}
	log := func(level, msg string) {
		clock = clock.Add(2 * time.Minute)
		st.Events = append(st.Events, wuEvent{clock.Format(time.RFC3339Nano), level, msg})
	}
	phase := func(name, msg, level string) { st.Phase, st.Message = name, msg; log(level, msg) }
	scan := func(frames int) {
		st.Scans++
		phase("Scan", fmt.Sprintf("Ricerca aggiornamenti (scansione %d).", st.Scans), "INFO")
		add(frames)
	}
	progress := func(op string, titles []string, stopAt float64) bool {
		st.ActiveOperation = op
		for pct := 0.0; pct <= 100; pct += 20 {
			done := pct / 100 * float64(len(titles))
			i := min(int(done), len(titles)-1)
			item := min(100, (done-float64(i))*100)
			batch := pct
			st.Progress = &wuProgress{Index: &i, Count: len(titles), Title: titles[i], BatchPercent: &batch, UpdatePercent: &item}
			add(1)
			if pct >= stopAt {
				return false
			}
		}
		st.ActiveOperation, st.Progress = "", nil
		return true
	}

	phase("Queued", "In attesa del worker.", "INFO")
	add(1)
	scan(3)
	offers := [][2]string{
		{"Aggiornamento cumulativo di esempio (KB0000001)", "Ordinary"},
		{"Aggiornamento .NET di esempio (KB0000002)", "Ordinary"},
		{"Anteprima facoltativa di esempio (KB0000003)", "Optional"},
		{"Driver di rete di esempio 1.2.3", "Drivers"},
		{"Firmware di sistema di esempio 1.0.4", "Firmware"},
		{"Driver beta di esempio", "Beta"},
	}
	if p.server {
		offers = append(offers, [2]string{"Upgrade di esempio di Windows Server", "ServerUpgrade"})
	} else {
		offers = append(offers, [2]string{"Feature update di esempio, stessa famiglia", "FeatureUpdate"})
	}
	var titles []string
	for i, o := range offers {
		reason := map[string]string{"Beta": "Versione beta esclusa", "ServerUpgrade": "Upgrade di Windows Server non autorizzato"}[o[1]]
		if reason == "" && !slices.Contains(categories, o[1]) {
			reason = "Categoria non selezionata: " + o[1]
		}
		if reason != "" {
			st.Skipped = append(st.Skipped, wuItem{Id: fmt.Sprint(i), Title: o[0], Reason: reason})
		} else {
			titles = append(titles, o[0])
		}
	}
	if len(titles) > 0 { // nothing to install when only the (never offered) Windows 11 upgrade is selected
		log("INFO", fmt.Sprintf("Trovati %d aggiornamenti; da elaborare: %d.", len(offers), len(titles)))
		phase("Download", fmt.Sprintf("Download di %d aggiornamenti.", len(titles)), "INFO")
		stopAt := 101.0
		if scenario == "blocked" {
			stopAt = 40
		}
		if !progress("Download", titles, stopAt) {
			phase("Cancelling", "Download oltre il tempo massimo: attesa dell'annullamento cooperativo di WUA.", "INFO")
			add(3)
			st.Status = "Blocked"
			phase("OperationStillRunning", "WUA non ha concluso l'annullamento entro 5 minuti: l'operazione potrebbe essere ancora attiva. Nessun altro aggiornamento o riavvio automatico. Verifica dell'operatore necessaria.", "INFO")
			add(1)
			return s
		}
		phase("Install", fmt.Sprintf("Installazione di %d aggiornamenti.", len(titles)), "INFO")
		progress("Install", titles, 101)
		for i, t := range titles {
			if scenario == "errors" && i == len(titles)-1 {
				reason := "Result=4; HRESULT=0x80070643"
				st.Failures = append(st.Failures, wuItem{Id: t, Title: t, Stage: "Install", Reason: reason, Attempts: 1})
				log("ERROR", "Install: "+t+": "+reason)
				continue
			}
			st.Installed = append(st.Installed, wuItem{Id: t, Title: t})
			log("INFO", "Installato: "+t)
		}
		st.Status, st.Reboots = "WaitingForReboot", 1
		phase("Restart", "Riavvio 1/8: Windows Update richiede un riavvio.", "INFO")
		add(3)
		st.Status = "Running"
		phase("Resume", "Riavvio completato: ripresa degli aggiornamenti.", "INFO")
		add(3)
		if scenario == "errors" {
			scan(2)
			log("ERROR", "Errore worker 1/3: La ricerca ha restituito ResultCode=4.")
			phase("Retry", "Errore temporaneo: nuovo tentativo entro 15 minuti.", "WARN")
			add(3)
		}
		scan(2)
	}
	phase("Verify", "Nessun aggiornamento idoneo: seconda scansione di verifica.", "INFO")
	add(2)
	scan(2)

	// Same outcome rules as Complete-UpdateRun.
	errors := len(st.openFailures())
	st.Status = "Completed"
	if errors > 0 {
		st.Status = "CompletedWithErrors"
	} else if len(st.Skipped) > 0 {
		st.Status = "CompletedWithExclusions"
	}
	msg := fmt.Sprintf("Due scansioni senza altri aggiornamenti idonei. Errori aperti: %d, esclusi: %d.", errors, len(st.Skipped))
	if win11 {
		st.Windows11UpgradeStatus = "NotOffered"
		msg += " Windows 11 non offerto dalla sorgente configurata."
		if errors == 0 {
			st.Status = "CompletedWithExclusions"
		}
	}
	level := "INFO"
	if errors > 0 {
		level = "ERROR"
	}
	phase(st.Status, msg, level)
	add(1)
	return s
}
