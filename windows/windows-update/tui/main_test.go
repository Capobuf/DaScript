package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"

	"github.com/Capobuf/DaScript/ui"
)

func init() { ui.Init(os.Stderr) }

// testdata/*.json were written by the real Save-State of WindowsUpdate.ps1 (PowerShell 5.1).
func TestReadStateFromPowerShell(t *testing.T) {
	st, err := readState(filepath.Join("testdata", "running.json"))
	if err != nil {
		t.Fatal(err)
	}
	if st.Phase != "Install" || st.ActiveOperation != "Install" || terminalStates[st.Status] {
		t.Fatalf("unexpected state: %+v", st)
	}
	p := st.Progress
	if p == nil || p.Index == nil || *p.Index != 1 || p.Count != 3 || *p.BatchPercent != 45 || *p.UpdatePercent != 30 {
		t.Fatalf("progress not parsed: %+v", p)
	}
	if len(st.Installed) != 1 || len(st.Skipped) != 1 || len(st.openFailures()) != 1 || len(st.Events) == 0 {
		t.Fatalf("lists not parsed: %+v", st)
	}
	if _, ok := parseTime(st.UpdatedUtc); !ok {
		t.Fatalf("UpdatedUtc not RFC 3339: %q", st.UpdatedUtc)
	}

	final, err := readState(filepath.Join("testdata", "final.json"))
	if err != nil {
		t.Fatal(err)
	}
	if final.Progress != nil || !terminalStates[final.Status] {
		t.Fatalf("round-tripped state not terminal: %+v", final)
	}
	if out := summary(final, 80); !strings.Contains(out, "COMPLETATO CON ERRORI") || !strings.Contains(out, "Aggiornamento C") {
		t.Fatalf("summary misses outcome or failure:\n%s", out)
	}
}

func TestReadStateMissing(t *testing.T) {
	m := newRunModel(func() (*wuState, error) { return readState(filepath.Join(t.TempDir(), "state.json")) }, nil)
	if !m.poll() || m.st != nil {
		t.Fatal("a missing state must end the monitor without a result")
	}
}

func key(s string) tea.KeyMsg {
	switch s {
	case "enter":
		return tea.KeyMsg{Type: tea.KeyEnter}
	case "down":
		return tea.KeyMsg{Type: tea.KeyDown}
	case "space":
		return tea.KeyMsg{Type: tea.KeySpace, Runes: []rune{' '}}
	case "esc":
		return tea.KeyMsg{Type: tea.KeyEsc}
	}
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(s)}
}

func press(m *model, keys ...string) tea.Cmd {
	var cmd tea.Cmd
	for _, k := range keys {
		_, cmd = m.Update(key(k))
	}
	return cmd
}

func TestSelectionClient(t *testing.T) {
	all := []string{"Ordinary", "Optional", "Drivers", "Firmware", "FeatureUpdate", "Windows11"}
	m := newSelectModel("PC", "Windows 10 Pro", all, all[:5], false)
	if got := strings.Join(m.categories(), ","); got != "Ordinary,Optional,Drivers,Firmware,FeatureUpdate" {
		t.Fatalf("defaults: %s", got)
	}
	press(m, "t") // "Tutti" includes the clearly labelled Windows 11 upgrade
	if got := strings.Join(m.categories(), ","); got != strings.Join(all, ",") {
		t.Fatalf("preset all: %s", got)
	}
	press(m, "o", "down", "down", "space") // only ordinary, then add Drivers
	if got := strings.Join(m.categories(), ","); got != "Ordinary,Drivers" {
		t.Fatalf("toggle: %s", got)
	}
	if cmd := press(m, "enter"); cmd == nil || !m.chosen || m.consent() {
		t.Fatal("enter must confirm a client selection")
	}
}

func TestSelectionRequiresCategory(t *testing.T) {
	m := newSelectModel("PC", "Windows 11", []string{"Ordinary"}, []string{"Ordinary"}, false)
	press(m, "space", "enter")
	if m.chosen || m.note == "" {
		t.Fatal("an empty selection must not start")
	}
	press(m, "esc")
	if m.chosen {
		t.Fatal("esc must cancel")
	}
}

func TestSelectionServerConsent(t *testing.T) {
	m := newSelectModel("SRV", "Windows Server 2022", []string{"Ordinary", "Optional", "Drivers", "Firmware"}, []string{"Ordinary"}, true)
	press(m, "enter")
	if m.chosen {
		t.Fatal("server must not start without consent")
	}
	press(m, "t") // presets never grant consent
	if m.consent() {
		t.Fatal("preset granted server consent")
	}
	press(m, "down", "down", "down", "down", "space", "enter")
	if !m.chosen || !m.consent() || strings.Join(m.categories(), ",") != "Ordinary,Optional,Drivers,Firmware" {
		t.Fatalf("consent selection: chosen=%v consent=%v %v", m.chosen, m.consent(), m.categories())
	}
}

func TestRunViewFits80x24(t *testing.T) {
	st, err := readState(filepath.Join("testdata", "running.json"))
	if err != nil {
		t.Fatal(err)
	}
	m := newRunModel(func() (*wuState, error) { return st, nil }, nil)
	m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	m.poll()
	lines := strings.Split(m.View(), "\n")
	if len(lines) != 24 {
		t.Fatalf("view has %d lines", len(lines))
	}
	for _, l := range lines {
		if w := lipgloss.Width(l); w > 80 {
			t.Fatalf("line wider than 80 (%d): %q", w, l)
		}
	}
}

func TestStopNeedsConfirmation(t *testing.T) {
	calls := 0
	st := &wuState{Status: "Running", Phase: "Install"}
	m := newRunModel(func() (*wuState, error) { return st, nil }, func() (string, error) { calls++; return "ok", nil })
	m.poll()
	if cmd := press(m, "s"); cmd != nil {
		t.Fatal("first s must only arm the stop")
	}
	cmd := press(m, "s")
	if cmd == nil {
		t.Fatal("second s must request the stop")
	}
	cmd()
	if calls != 1 {
		t.Fatalf("stop called %d times", calls)
	}
	press(m, "q")
	if !m.detached {
		t.Fatal("q must detach the monitor")
	}
}

func TestPreviewScenariosEnd(t *testing.T) {
	cases := map[string]string{"client": "CompletedWithExclusions", "win10": "CompletedWithExclusions", "server": "CompletedWithExclusions", "errors": "CompletedWithErrors", "blocked": "Blocked"}
	for scenario, want := range cases {
		m, err := newPreview(scenario)
		if err != nil {
			t.Fatal(err)
		}
		press(m, "t")
		if scenario == "server" {
			press(m, "down", "down", "down", "down", "space")
		}
		press(m, "enter")
		if m.mode != modeRun {
			t.Fatalf("%s: selection did not start the simulated run", scenario)
		}
		for i := 0; i < 200 && !m.poll(); i++ {
		}
		if m.st.Status != want {
			t.Fatalf("%s: final status %s, want %s", scenario, m.st.Status, want)
		}
		if scenario == "blocked" && m.st.ActiveOperation == "" {
			t.Fatal("blocked preview must keep the unknown operation")
		}
	}
	m, _ := newPreview("client")
	press(m, "enter")
	m.poll()
	m.stop()
	for i := 0; i < 10 && !m.poll(); i++ {
	}
	if m.st.Status != "Stopped" {
		t.Fatalf("stop preview ended as %s", m.st.Status)
	}
}
