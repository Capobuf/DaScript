package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Preview: the real screen fed by a simulated worker that follows the rules of
// WindowsUpdate.ps1. No elevation, WUA, files, tasks or restarts.

type offer struct {
	title, kb, category string
	reboot              bool
}

type previewPlatform struct {
	machine             wuMachine
	server, win10       bool
	available, defaults []string
}

var clientCategories = []string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate"}

// Mirrors Get-CategoryChoice and $CategoryLabels in WindowsUpdate.ps1. Addresses are
// documentation values (RFC 5737, RFC 7042).
var previewPlatforms = map[string]previewPlatform{
	"client": {machine: wuMachine{"PC-DEMO", "192.0.2.10", "00:00:5E:00:53:01", "Windows 11 Pro", "24H2", "26100.2894"},
		available: clientCategories, defaults: clientCategories},
	"win10": {machine: wuMachine{"PC-DEMO", "192.0.2.10", "00:00:5E:00:53:01", "Windows 10 Pro", "22H2", "19045.5131"},
		win10: true, available: append(slices.Clone(clientCategories), "Windows11"), defaults: clientCategories},
	"server": {machine: wuMachine{"SRV-DEMO", "192.0.2.20", "00:00:5E:00:53:02", "Windows Server 2022 Standard", "21H2", "20348.2849"},
		server: true, available: []string{"Ordinary", "Optional", "Drivers", "Firmware"}, defaults: []string{"Ordinary"}},
}

var previewLabels = map[string]string{
	"Ordinary": "Ordinari", "Optional": "Facoltativi", "Drivers": "Driver", "Firmware": "Firmware / BIOS",
	"FeatureUpdate": "Feature update", "Windows11": "Upgrade a Windows 11",
}

// Exclusions that no category enables (Get-Candidates).
var previewExcluded = map[string]string{
	"Beta": "Versione beta esclusa", "ServerUpgrade": "Upgrade di Windows Server non autorizzato",
}

var previewOffers = []offer{
	{"Aggiornamento cumulativo di esempio per Windows (KB0000001)", "KB0000001", "Ordinary", true},
	{"Aggiornamento cumulativo di esempio per .NET Framework (KB0000002)", "KB0000002", "Ordinary", false},
	{"Aggiornamento di esempio dell'intelligence di sicurezza (KB0000003)", "KB0000003", "Ordinary", false},
	{"Aggiornamento cumulativo di anteprima di esempio (KB0000004)", "KB0000004", "Optional", false},
	{"Driver di rete di esempio 1.2.3", "", "Drivers", false},
	{"Firmware di sistema di esempio 1.0.4", "", "Firmware", true},
	{"Driver beta di esempio 0.9", "", "Beta", false},
	{"Aggiornamento delle funzionalità di esempio", "", "FeatureUpdate", true},
	{"Upgrade di esempio di Windows Server", "", "ServerUpgrade", false},
}

const previewFailing = "1" // errors scenario: the .NET update fails to install

func newPreview(scenario string) (backend, error) {
	key := scenario
	if scenario == "errors" || scenario == "blocked" {
		key = "client"
	}
	p, ok := previewPlatforms[key]
	if !ok {
		return backend{}, fmt.Errorf("scenario sconosciuto: %s (client, win10, server, errors, blocked)", scenario)
	}
	s := &sim{p: p, scenario: scenario, step: make(chan struct{}), ready: make(chan *wuState)}
	s.st = wuState{RunId: "preview", Status: "Running", Phase: "Queued", StartedUtc: now(),
		Machine: p.machine, IsServer: p.server, Categories: slices.Clone(p.defaults), Windows11UpgradeStatus: "NotRequested"}
	for _, k := range p.available {
		s.st.AvailableCategories = append(s.st.AvailableCategories, wuCategory{k, previewLabels[k]})
	}
	go s.run()
	return backend{load: s.load, stop: s.requestStop, save: s.save}, nil
}

func now() string { return time.Now().UTC().Format(time.RFC3339Nano) }

// sim runs a scripted worker one step per state read, so tests advance it deterministically.
type sim struct {
	p        previewPlatform
	scenario string
	step     chan struct{}
	ready    chan *wuState
	st       wuState // owned by the run goroutine

	mu     sync.Mutex
	wanted []string // the monitor's latest category choice
	stop   bool
}

func (s *sim) load() (*wuState, error) {
	s.step <- struct{}{}
	return <-s.ready, nil
}

func (s *sim) save(keys []string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.wanted = slices.Clone(keys)
	return nil
}

func (s *sim) requestStop() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.stop = true
	return "Arresto richiesto (simulato): nessun nuovo aggiornamento o riavvio.", nil
}

// show publishes the current state for the next n reads.
func (s *sim) show(n int) {
	for range n {
		<-s.step
		data, _ := json.Marshal(s.st)
		var c wuState
		_ = json.Unmarshal(data, &c)
		c.UpdatedUtc = now()
		s.ready <- &c
	}
}

func (s *sim) log(tag, msg string) {
	s.st.Events = append(s.st.Events, wuEvent{len(s.st.Events) + 1, now(), tag, msg})
}

// check applies the monitor's choices like Sync-Categories and Test-StopFile.
func (s *sim) check() bool {
	s.mu.Lock()
	wanted, stop := s.wanted, s.stop
	s.mu.Unlock()
	st := &s.st
	if wanted != nil && !slices.Equal(wanted, st.Categories) {
		for _, k := range s.p.available {
			if on := slices.Contains(wanted, k); on != slices.Contains(st.Categories, k) {
				verb := map[bool]string{true: "attivata", false: "disattivata"}[on]
				s.log("INFO", fmt.Sprintf("Categoria %s: %s", verb, previewLabels[k]))
			}
		}
		st.Categories = slices.Clone(wanted)
		s.requeue()
	}
	if stop && !st.StopRequested {
		st.StopRequested, st.StopReason = true, "Operator"
		s.log("STOP", "Arresto richiesto dall'operatore.")
	}
	return st.StopRequested
}

// requeue mirrors Set-QueueByCategory.
func (s *sim) requeue() {
	st := &s.st
	var queue, skipped []wuItem
	for _, it := range append(slices.Clone(st.Queue), st.Skipped...) {
		switch {
		case it.Category == "":
			skipped = append(skipped, it)
		case slices.Contains(st.Categories, it.Category):
			it.Reason = ""
			queue = append(queue, it)
		default:
			it.Reason = "Categoria disattivata: " + previewLabels[it.Category]
			skipped = append(skipped, it)
		}
	}
	st.Queue, st.Skipped = queue, skipped
}

func (s *sim) run() {
	s.script()
	for {
		s.show(1) // the final state stays readable
	}
}

func (s *sim) finish(status, msg string) {
	st := &s.st
	st.Status, st.Phase, st.Message, st.Progress, st.ActiveOperation = status, status, msg, nil, ""
	tag := map[string]string{"Completed": "OK", "CompletedWithExclusions": "OK", "Stopped": "STOP"}[status]
	if tag == "" {
		tag = "ERROR"
	}
	s.log(tag, msg)
}

func (s *sim) stopped() {
	s.finish("Stopped", "Arrestato dall'operatore: nessun altro aggiornamento o riavvio.")
}

func (s *sim) script() {
	st := &s.st
	var names []string
	for _, k := range st.Categories {
		names = append(names, previewLabels[k])
	}
	s.log("INFO", "Avvio. Categorie: "+strings.Join(names, ", ")+".")
	s.show(2)
	done := map[string]bool{} // installed or failed: not offered again in the preview
	for {
		if s.check() {
			s.stopped()
			return
		}
		if st.EmptyScans > 0 {
			s.log("SCAN", "Ricerca di conferma.")
		} else {
			s.log("SCAN", "Ricerca aggiornamenti.")
		}
		st.Phase, st.Message, st.ActiveOperation = "Scan", "", "Scan"
		s.show(3)
		st.ActiveOperation = ""
		if s.check() {
			s.stopped()
			return
		}
		pass := s.candidates(done)
		if len(st.Queue) == 0 {
			st.EmptyScans++
			if st.EmptyScans < 2 {
				st.Phase, st.Message = "Verify", "Nessun aggiornamento eleggibile: nuova ricerca di conferma."
				s.show(3)
				continue
			}
			s.complete()
			return
		}
		st.EmptyScans = 0
		reboot, ok := s.install(pass, done)
		if !ok {
			return
		}
		if s.check() {
			s.stopped()
			return
		}
		if !reboot {
			continue
		}
		st.Status, st.RebootCommitted = "WaitingForReboot", true
		s.log("BOOT", "Riavvio richiesto: Windows Update richiede un riavvio.")
		st.Phase, st.Message = "Restart", "Windows Update richiede un riavvio."
		s.show(4)
		st.Status, st.RebootCommitted = "Running", false
		st.Reboots++
		s.log("BOOT", "Riavvio completato.")
		st.Phase, st.Message = "Resume", ""
		s.show(3)
		if s.scenario == "errors" && st.Reboots == 1 {
			s.log("ERROR", "Errore Windows Update: La ricerca ha restituito ResultCode=4.")
			s.log("WARN", "Errore temporaneo: nuovo tentativo entro 15 minuti.")
			st.Phase, st.Message = "Retry", "Errore temporaneo: nuovo tentativo entro 15 minuti."
			s.show(4)
		}
	}
}

// candidates mirrors Get-Candidates: queue and exclusions from the latest scan only.
func (s *sim) candidates(done map[string]bool) []wuItem {
	st := &s.st
	known := map[string]bool{}
	for _, it := range st.Skipped {
		known[it.Id] = true
	}
	st.Queue, st.Skipped = nil, nil
	offered := 0
	for i, o := range previewOffers {
		id := strconv.Itoa(i)
		if done[id] || (o.category == "FeatureUpdate" && s.p.server) || (o.category == "ServerUpgrade" && !s.p.server) {
			continue
		}
		offered++
		it := wuItem{Id: id, Title: o.title, KB: o.kb}
		if reason := previewExcluded[o.category]; reason != "" {
			it.Reason = reason
			st.Skipped = append(st.Skipped, it)
			continue
		}
		it.Category = o.category
		st.Queue = append(st.Queue, it)
	}
	pass := slices.Clone(st.Queue)
	s.requeue()
	for _, it := range st.Skipped {
		if !known[it.Id] {
			s.log("SKIP", it.Title+" - "+it.Reason)
		}
	}
	s.log("INFO", fmt.Sprintf("%d aggiornamenti rilevati, %d in coda.", offered, len(st.Queue)))
	return pass
}

// install mirrors Install-Queue: one update at a time, choices checked before each one,
// an installation always completes. It reports whether a restart is needed and whether
// the run goes on.
func (s *sim) install(pass []wuItem, done map[string]bool) (bool, bool) {
	st := &s.st
	reboot, attempted := false, 0
	for _, it := range pass {
		if s.check() {
			s.stopped()
			return false, false
		}
		i := slices.IndexFunc(st.Queue, func(q wuItem) bool { return q.Id == it.Id })
		if i < 0 {
			continue // its category was disabled
		}
		st.Queue = slices.Delete(st.Queue, i, i+1)
		attempted++
		p := &wuProgress{Title: it.Title, KB: it.KB, Index: attempted, Count: attempted + len(st.Queue)}
		s.log("DL", "Download: "+it.Title)
		st.Phase, st.Message, st.ActiveOperation, st.Progress = "Download", "", "Download", p
		for pct := 0.0; pct <= 100; pct += 25 {
			p.Percent = &pct
			s.show(1)
			if s.scenario == "blocked" && pct == 50 {
				s.block()
				return false, false
			}
			if s.check() {
				st.Phase, p.Percent = "Cancelling", nil
				s.show(2)
				s.stopped()
				return false, false
			}
		}
		s.log("DL", "Scaricato: "+it.Title)
		s.log("INST", "Installazione: "+it.Title)
		st.Phase, st.ActiveOperation = "Install", "Install"
		p.Percent = nil
		s.show(1)
		for pct := 0.0; pct <= 100; pct += 20 {
			p.Percent = &pct
			s.show(1)
			s.check()
		}
		st.ActiveOperation, st.Progress = "", nil
		done[it.Id] = true
		if s.scenario == "errors" && it.Id == previewFailing {
			reason := "Result=4; HRESULT=0x80070643"
			st.Failures = append(st.Failures, wuItem{Id: it.Id, Title: it.Title, KB: it.KB, Stage: "Install", Reason: reason, Attempts: 1})
			s.log("ERROR", "Installazione non riuscita: "+it.Title+" - "+reason)
			continue
		}
		st.Installed = append(st.Installed, wuItem{Id: it.Id, Title: it.Title, KB: it.KB})
		s.log("OK", "Installato: "+it.Title)
		n, _ := strconv.Atoi(it.Id)
		reboot = reboot || previewOffers[n].reboot
	}
	return reboot, true
}

// block mirrors Wait-WuaJob when WUA does not honour a cancellation: the run is blocked
// and the operation is left on record.
func (s *sim) block() {
	st := &s.st
	msg := "Operazione oltre il tempo massimo: annullamento cooperativo di Windows Update."
	st.Phase, st.Message, st.Progress.Percent = "Cancelling", msg, nil
	s.log("WARN", msg)
	s.show(3)
	msg = "WUA non ha concluso l'annullamento entro 5 minuti: l'operazione potrebbe essere ancora attiva. Nessun altro aggiornamento o riavvio automatico; verifica dell'operatore necessaria."
	st.Status, st.Phase, st.Message, st.Progress = "Blocked", "OperationStillRunning", msg, nil
	s.log("ERROR", msg)
}

// complete mirrors Complete-UpdateRun.
func (s *sim) complete() {
	st := &s.st
	failures, excluded := len(st.openFailures()), len(st.Skipped)
	status, msg := "Completed", "Nessun aggiornamento eleggibile offerto dalla sorgente configurata."
	switch {
	case failures > 0:
		status, msg = "CompletedWithErrors", "Alcuni aggiornamenti non sono stati installati: vedere gli errori."
	case excluded > 0:
		status, msg = "CompletedWithExclusions", "Nessun altro aggiornamento eleggibile. Gli aggiornamenti esclusi non sono stati installati."
	case len(st.Installed) > 0:
		msg = "Tutti gli aggiornamenti eleggibili sono stati installati."
	}
	if s.p.win10 && slices.Contains(st.Categories, "Windows11") {
		// The preview source never offers Windows 11.
		st.Windows11UpgradeStatus = "NotOffered"
		msg += " Windows 11 non offerto dalla sorgente configurata."
		if failures == 0 {
			status = "CompletedWithExclusions"
		}
	}
	s.finish(status, msg)
}
