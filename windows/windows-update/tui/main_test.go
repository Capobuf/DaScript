package main

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/muesli/termenv"

	"github.com/Capobuf/DaScript/ui"
)

func init() {
	ui.Init(os.Stderr)
	// Render with colors, as on a console, so widths are checked with escape sequences.
	lipgloss.DefaultRenderer().SetColorProfile(termenv.TrueColor)
}

const background = "\x1b[48;2;17;19;21m"

func fixed(st *wuState) backend {
	return backend{load: func() (*wuState, error) { return st, nil }}
}

func load(t *testing.T, name string) *wuState {
	t.Helper()
	st, err := readState(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	return st
}

func key(s string) tea.KeyMsg {
	switch s {
	case "esc":
		return tea.KeyMsg{Type: tea.KeyEsc}
	case "ctrl+c":
		return tea.KeyMsg{Type: tea.KeyCtrlC}
	case "down":
		return tea.KeyMsg{Type: tea.KeyDown}
	case "space":
		return tea.KeyMsg{Type: tea.KeySpace, Runes: []rune{' '}}
	}
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(s)}
}

// press sends keys and returns the command of the last one.
func press(m *model, keys ...string) tea.Cmd {
	var cmd tea.Cmd
	for _, k := range keys {
		_, cmd = m.Update(key(k))
	}
	return cmd
}

// testdata/*.json were written by the real Save-State of WindowsUpdate.ps1 (PowerShell 5.1).
func TestReadStateFromPowerShell(t *testing.T) {
	st := load(t, "running.json")
	p := st.Progress
	if st.Phase != "Install" || st.ActiveOperation != "Install" || terminalStates[st.Status] {
		t.Fatalf("unexpected state: %+v", st)
	}
	if p == nil || p.Index != 2 || p.Count != 3 || p.KB != "KB0000002" || p.Percent == nil || *p.Percent != 45 {
		t.Fatalf("progress not parsed: %+v", p)
	}
	if st.Machine.Host != "PC-TEST" || st.Machine.Build != "26100.2894" || len(st.AvailableCategories) != 5 || st.AvailableCategories[3].Label != "Firmware / BIOS" {
		t.Fatalf("machine or categories not parsed: %+v %+v", st.Machine, st.AvailableCategories)
	}
	if len(st.Installed) != 1 || len(st.Queue) != 1 || len(st.Skipped) != 1 || len(st.openFailures()) != 1 || st.Reboots != 1 {
		t.Fatalf("lists not parsed: %+v", st)
	}
	for i, e := range st.Events {
		if e.Seq != i+1 || e.Level == "" {
			t.Fatalf("event %d: %+v", i, e)
		}
	}
	if _, ok := parseTime(st.UpdatedUtc); !ok {
		t.Fatalf("UpdatedUtc not RFC 3339: %q", st.UpdatedUtc)
	}
	final := load(t, "final.json")
	if final.Progress != nil || final.Status != "CompletedWithErrors" {
		t.Fatalf("round-tripped state not terminal: %+v", final)
	}
}

func TestScreenFitsEverySize(t *testing.T) {
	st := load(t, "running.json")
	for _, size := range [][2]int{{80, 24}, {110, 35}, {60, 20}, {200, 50}, {40, 12}, {20, 5}} {
		w, h := size[0], size[1]
		m := newModel(fixed(st), false)
		m.Update(tea.WindowSizeMsg{Width: w, Height: h})
		m.poll()
		view := m.View()
		lines := strings.Split(view, "\n")
		if len(lines) != h {
			t.Fatalf("%dx%d: view has %d lines", w, h, len(lines))
		}
		for _, l := range lines {
			// The last column is never written: the erase-in-line paints it.
			if lipgloss.Width(l) >= w || !strings.HasPrefix(l, background) || !strings.HasSuffix(l, "[K") {
				t.Fatalf("%dx%d: line not on the background within %d cells (%d): %q", w, h, w, lipgloss.Width(l), l)
			}
		}
		if w < 60 {
			continue
		}
		for _, want := range []string{ui.Spaced("INSTALLAZIONE"), "Aggiornamento B", "KB0000002 · Aggiornamento 2 di 3", "45%",
			"aggiornamento corrente", "INSTALLATI", "PC-TEST", "192.0.2.10", "26100.2894", "Arresta", "ATTIVITÀ", "Riavvii automatici"} {
			if !strings.Contains(view, want) {
				t.Fatalf("%dx%d: %q missing", w, h, want)
			}
		}
		if primary, _ := m.detail(w - 4); strings.Contains(primary, "(KB0000002)") {
			t.Fatalf("%dx%d: KB repeated in the title", w, h)
		}
	}
}

func TestFinalOutputKeepsRecordAndScreen(t *testing.T) {
	m := newModel(fixed(load(t, "final.json")), false)
	if !m.poll() {
		t.Fatal("a terminal state must end the TUI")
	}
	out := m.finalOutput(80, 24)
	if !strings.HasSuffix(out, "\x1b[?25l") {
		t.Fatal("cursor not hidden on the final screen")
	}
	lines := strings.Split(strings.TrimSuffix(out, "\x1b[0m\x1b[?25l"), "\r\n")
	for _, l := range lines {
		if lipgloss.Width(l) >= 80 || !strings.HasSuffix(l, "[K") {
			t.Fatalf("line not painted within 80 cells (%d): %q", lipgloss.Width(l), l)
		}
	}
	screen := strings.Join(lines[len(lines)-24:], "\n")
	record := strings.Join(lines[:len(lines)-24], "\n")
	for _, want := range []string{ui.Spaced("COMPLETATO CON ERRORI"), "Alcuni aggiornamenti non sono stati installati", "Durata totale", "Invio", "Chiudi"} {
		if !strings.Contains(screen, want) {
			t.Fatalf("final screen misses %q:\n%s", want, screen)
		}
	}
	for _, want := range []string{"INSTALLATI (1)", "KB0000001 Aggiornamento A", "ERRORI (1)", "Aggiornamento C · installazione: Result=4; HRESULT=0x80070643", "ESCLUSI (1)", "Installazione: Aggiornamento B"} {
		if !strings.Contains(record, want) {
			t.Fatalf("record misses %q:\n%s", want, record)
		}
	}
	if strings.Contains(out, "Pulizia") {
		t.Fatal("cleanup success must not be announced")
	}
}

func TestMissingStateEnds(t *testing.T) {
	m := newModel(backend{load: func() (*wuState, error) { return readState(filepath.Join(t.TempDir(), "state.json")) }}, false)
	if !m.poll() || m.st != nil || !strings.Contains(m.finalOutput(80, 24), "non più disponibile") {
		t.Fatal("a missing state must end the monitor without a result")
	}
}

func TestOnlyStopEndsTheRun(t *testing.T) {
	calls := 0
	st := &wuState{Status: "Running", Phase: "Install"}
	m := newModel(backend{load: func() (*wuState, error) { return st, nil }, stop: func() (string, error) { calls++; return "ok", nil }}, false)
	m.Update(tea.WindowSizeMsg{Width: 110, Height: 35})
	m.poll()
	for _, k := range []string{"esc", "ctrl+c", "q", "Q"} {
		if cmd := press(m, k); cmd != nil {
			t.Fatalf("%s returned a command (it must not quit)", k)
		}
	}
	if !strings.Contains(m.View(), "Per interrompere usare S") {
		t.Fatal("no hint after an exit key")
	}
	if cmd := press(m, "s"); cmd != nil || !m.confirm {
		t.Fatal("s must ask for confirmation first")
	}
	if cmd := press(m, "x"); cmd != nil || m.confirm {
		t.Fatal("another key must cancel the stop")
	}
	cmd := press(m, "s", "S")
	if cmd == nil {
		t.Fatal("confirmed stop not requested")
	}
	m.Update(cmd())
	if calls != 1 || !m.stopSent {
		t.Fatalf("stop called %d times", calls)
	}
	if label, _ := m.status(); label != "ARRESTO IN CORSO" {
		t.Fatalf("status after stop: %s", label)
	}
	if press(m, "s"); m.confirm {
		t.Fatal("a second stop was offered")
	}
}

func TestCategoryChoiceIsCoalescedAndPending(t *testing.T) {
	st := load(t, "running.json") // Ordinary, Drivers active
	var saved [][]string
	fail := false
	m := newModel(backend{load: func() (*wuState, error) { return st, nil }, save: func(k []string) error {
		saved = append(saved, k)
		if fail {
			return errors.New("busy")
		}
		return nil
	}}, false)
	m.poll()
	first := press(m, "down", "space") // Optional on
	if first == nil || m.list.Items[1].Note != "in attesa" || !m.list.Items[1].Checked {
		t.Fatal("toggle not saved or not pending")
	}
	if press(m, "down", "space") != nil { // Drivers off while the first write is in flight
		t.Fatal("writes not coalesced")
	}
	_, next := m.Update(first())
	if next == nil {
		t.Fatal("latest choice not written after the first")
	}
	m.Update(next())
	if len(saved) != 2 || strings.Join(saved[0], ",") != "Ordinary,Optional,Drivers" || strings.Join(saved[1], ",") != "Ordinary,Optional" {
		t.Fatalf("saved: %v", saved)
	}
	st.Categories = []string{"Ordinary", "Optional"} // applied by the worker
	m.poll()
	if m.list.Items[1].Note == "in attesa" || m.list.Items[2].Note != categoryNote["Drivers"] {
		t.Fatalf("applied choice still pending: %+v", m.list.Items)
	}
	fail = true
	cmd := press(m, "space")
	m.Update(cmd())
	if m.saveErr == nil || m.flush() == nil {
		t.Fatal("a failed write must be reported and retried")
	}
	one := &wuState{Status: "Running", AvailableCategories: []wuCategory{{"Ordinary", "Ordinari"}}, Categories: []string{"Ordinary"}}
	empty := newModel(backend{load: func() (*wuState, error) { return one, nil }, save: func(k []string) error { saved = append(saved, k); return nil }}, false)
	empty.poll()
	empty.Update(press(empty, "space")())
	if last := saved[len(saved)-1]; last == nil || len(last) != 0 {
		t.Fatalf("an empty choice must be written as [], not null: %#v", last)
	}
}

func TestEventsMergedBySeq(t *testing.T) {
	ev := func(seq int) wuEvent { return wuEvent{Seq: seq, Level: "INFO", Message: "e" + string(rune('0'+seq))} }
	states := []*wuState{
		{Status: "Running", Events: []wuEvent{ev(1), ev(2), ev(3)}},
		{Status: "Running", Events: []wuEvent{ev(3), ev(4), ev(5)}}, // 1-2 dropped by the worker's bound
	}
	i := 0
	m := newModel(backend{load: func() (*wuState, error) { s := states[min(i, len(states)-1)]; i++; return s, nil }}, false)
	m.poll()
	m.scroll = 1
	m.poll()
	var seqs []int
	for _, e := range m.events {
		seqs = append(seqs, e.Seq)
	}
	if !slices.Equal(seqs, []int{1, 2, 3, 4, 5}) || m.scroll != 3 {
		t.Fatalf("events %v, scroll %d", seqs, m.scroll)
	}
}

// runPreview polls a preview until it ends.
func runPreview(t *testing.T, m *model) {
	t.Helper()
	for i := 0; i < 2000; i++ {
		if m.poll() {
			return
		}
	}
	t.Fatal("preview did not end")
}

func TestPreviewScenarios(t *testing.T) {
	cases := map[string]struct {
		status                           string
		installed, skipped, failed, boot int
	}{
		"client":  {"CompletedWithExclusions", 7, 1, 0, 1},
		"win10":   {"CompletedWithExclusions", 7, 1, 0, 1},
		"server":  {"CompletedWithExclusions", 3, 5, 0, 1},
		"errors":  {"CompletedWithErrors", 6, 1, 1, 1},
		"blocked": {"Blocked", 0, 1, 0, 0},
	}
	for scenario, want := range cases {
		b, err := newPreview(scenario)
		if err != nil {
			t.Fatal(err)
		}
		m := newModel(b, true)
		runPreview(t, m)
		st := m.st
		if st.Status != want.status || len(st.Installed) != want.installed || len(st.Skipped) != want.skipped ||
			len(st.openFailures()) != want.failed || st.Reboots != want.boot {
			t.Fatalf("%s: %s installed=%d skipped=%d failed=%d reboots=%d", scenario, st.Status, len(st.Installed), len(st.Skipped), len(st.openFailures()), st.Reboots)
		}
		if scenario == "blocked" && st.ActiveOperation == "" {
			t.Fatal("blocked preview must keep the unknown operation")
		}
		for i := 1; i < len(m.events); i++ {
			if m.events[i].Level == m.events[i-1].Level && m.events[i].Message == m.events[i-1].Message {
				t.Fatalf("%s: repeated event %q", scenario, m.events[i].Message)
			}
		}
	}
	if _, err := newPreview("other"); err == nil {
		t.Fatal("unknown scenario accepted")
	}
}

func TestPreviewCategoryChangeDuringInstall(t *testing.T) {
	b, _ := newPreview("client")
	m := newModel(b, true)
	for !m.poll() && (m.st == nil || m.st.Phase != "Install") {
	}
	cmd := press(m, "down", "down", "space") // Drivers off while the first update installs
	if m.list.Items[2].Key != "Drivers" || m.list.Items[2].Note != "in attesa" {
		t.Fatalf("pending choice not shown: %+v", m.list.Items[2])
	}
	m.Update(cmd())
	runPreview(t, m)
	driver := "Driver di rete di esempio 1.2.3"
	if slices.ContainsFunc(m.st.Installed, func(it wuItem) bool { return it.Title == driver }) {
		t.Fatal("an update of a disabled category was installed")
	}
	if !slices.ContainsFunc(m.st.Skipped, func(it wuItem) bool { return it.Title == driver && it.Reason == "Categoria disattivata: Driver" }) {
		t.Fatalf("disabled category not reported: %+v", m.st.Skipped)
	}
	if len(m.st.Installed) != 6 || !slices.ContainsFunc(m.events, func(e wuEvent) bool { return e.Message == "Categoria disattivata: Driver" }) {
		t.Fatalf("installed %d, events %+v", len(m.st.Installed), m.events)
	}
}

func TestPreviewStopCompletesCurrentInstall(t *testing.T) {
	b, _ := newPreview("client")
	m := newModel(b, true)
	for !m.poll() && (m.st == nil || m.st.Phase != "Install") {
	}
	m.Update(press(m, "s", "s")())
	m.poll()
	if label, _ := m.status(); label != "ARRESTO IN CORSO" || m.st.ActiveOperation != "Install" {
		t.Fatalf("installation not completed under stop: %s %s", label, m.st.ActiveOperation)
	}
	runPreview(t, m)
	if m.st.Status != "Stopped" || len(m.st.Installed) != 1 || m.st.Reboots != 0 {
		t.Fatalf("stop ended as %s with %d installed, %d reboots", m.st.Status, len(m.st.Installed), m.st.Reboots)
	}
}

// The build version closes the footer at 80 columns, in the monitor, in the preview after
// its simulated restart and on the final screen; local builds show none.
func TestFooterVersion(t *testing.T) {
	defer func(v string) { ui.Version = v }(ui.Version)
	last := func(view string) string {
		lines := strings.Split(view, "\n")
		return ansiStrip(lines[len(lines)-1])
	}
	monitor := func() string {
		m := newModel(fixed(load(t, "running.json")), false)
		m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
		m.poll()
		return m.View()
	}
	ui.Version = ""
	if strings.Contains(last(monitor()), "v0.") {
		t.Fatal("local build shows a version")
	}

	ui.Version = "0.0.1"
	b, _ := newPreview("client")
	resumed := newModel(b, true)
	resumed.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	for !resumed.poll() && (resumed.st == nil || resumed.st.Reboots == 0) {
	}
	final := newModel(fixed(load(t, "final.json")), false)
	final.poll()
	for name, view := range map[string]string{
		"monitor": monitor(), "preview after restart": resumed.View(),
		"final": strings.TrimSuffix(final.finalOutput(80, 24), "\x1b[0m\x1b[?25l"),
	} {
		view = strings.ReplaceAll(view, "\r\n", "\n")
		footer := last(view)
		if !strings.HasSuffix(footer, "v0.0.1") || !strings.Contains(footer, "Arresta") && !strings.Contains(footer, "Chiudi") {
			t.Fatalf("%s: footer without keys and version: %q", name, footer)
		}
		if strings.Count(view, "v0.0.1") != 1 {
			t.Fatalf("%s: version shown outside the footer", name)
		}
	}
}

func ansiStrip(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == 0x1b {
			for i++; i < len(s) && (s[i] < '@' || s[i] > '~' || s[i] == '['); i++ {
			}
			continue
		}
		b.WriteByte(s[i])
	}
	return strings.TrimRight(b.String(), " ")
}
