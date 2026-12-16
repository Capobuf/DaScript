package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// The worker answer becomes the adapters shown: main address, extra values, DHCP waits.
func TestConvert(t *testing.T) {
	l := &live{since: map[string]time.Time{}, released: map[string]bool{}}
	t0 := time.Date(2026, 12, 16, 9, 0, 0, 0, time.UTC)
	w := wireState{Host: "PC", Elevated: true, Adapters: []wireNIC{
		{ID: "wait", Status: "Up", DHCP: true, Addresses: []wireAddress{{"169.254.1.2/16", "WellKnown"}}},
		{ID: "static", Status: "Up", Addresses: []wireAddress{{"192.0.2.10/24", "Manual"}, {"192.0.2.11/24", "Manual"}},
			Gateways: []string{"192.0.2.1", "192.0.2.254"}},
		{ID: "leased", Status: "Up", DHCP: true, DHCPServer: "192.0.2.1", Addresses: []wireAddress{{"192.0.2.57/24", "Dhcp"}}},
		{ID: "odd", Status: "Not Present"},
	}}
	s := l.convert(w, t0)
	wait, static, leased := s.Adapters[0], s.Adapters[1], s.Adapters[2]
	if wait.Address != "169.254.1.2/16" || len(wait.Extra) != 0 || !wait.WaitingSince.Equal(t0) {
		t.Fatalf("waiting adapter: %+v", wait)
	}
	if static.Address != "192.0.2.10/24" || static.Gateway != "192.0.2.1" ||
		!slices.Equal(static.Extra, []string{"192.0.2.11/24", "gateway 192.0.2.254"}) {
		t.Fatalf("static adapter: %+v", static)
	}
	if !leased.leased() || !leased.WaitingSince.IsZero() || s.Adapters[3].Status != "Unknown" || !s.Elevated {
		t.Fatalf("leased adapter or status: %+v %+v", leased, s.Adapters[3])
	}
	if s = l.convert(w, t0.Add(5*time.Second)); !s.Adapters[0].WaitingSince.Equal(t0) {
		t.Fatal("the wait restarted on the next read")
	}
	l.released["wait"] = true // after a release Windows does not ask until a renew
	if s = l.convert(w, t0.Add(6*time.Second)); !s.Adapters[0].WaitingSince.IsZero() {
		t.Fatal("a released lease shows a wait")
	}
	w.Adapters[0].Status = "Disconnected"
	l.convert(w, t0.Add(7*time.Second))
	if l.released["wait"] || len(l.since) != 0 {
		t.Fatal("link down did not end the wait")
	}
}

func TestSettingsFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "IPConfig", "settings.json")
	s, st, err := loadSettings(path)
	if err != nil || len(s.Profiles) != 4 || !s.Profiles[1].Template {
		t.Fatalf("first use: %v %+v", err, s)
	}
	s.Profiles, s.Preferred, s.PreferredName = nil, "{guid}", "Ethernet USB" // every template deleted
	if err := st.save(s); err != nil {
		t.Fatal(err)
	}
	if s, _, err = loadSettings(path); err != nil || len(s.Profiles) != 0 || s.Preferred != "{guid}" {
		t.Fatalf("templates recreated or preference lost: %v %+v", err, s)
	}
	broken := []byte(`{"profiles": [{"name": "x", "address": "300.1.1.1/24"}]}`)
	if err := os.WriteFile(path, broken, 0o644); err != nil {
		t.Fatal(err)
	}
	s, st, err = loadSettings(path)
	if err == nil || len(s.Profiles) != 4 {
		t.Fatalf("an invalid file was used: %v %+v", err, s)
	}
	if st.save(s) == nil {
		t.Fatal("an unreadable file can be overwritten")
	}
	if b, _ := os.ReadFile(path); string(b) != string(broken) {
		t.Fatal("the unreadable file changed")
	}
}

// saved is a preview harness that writes its settings to a temporary file.
func saved(t *testing.T) (*harness, string) {
	h := newHarness(t)
	path := filepath.Join(t.TempDir(), "settings.json")
	h.m.save = (&store{path: path}).save
	return h, path
}

func TestProfileEdits(t *testing.T) {
	h, path := saved(t)
	h.press("down", "down", "down", "down", "ctrl+r") // Ufficio (demo)
	if h.m.q == nil || h.m.answer.Value() != "Ufficio (demo)" {
		t.Fatal("Ctrl+R does not ask the new name")
	}
	h.press("ctrl+a", "ctrl+k", "switch (DEMO)", "enter") // a name already used, case aside
	h.expect("Esiste già un profilo «switch (DEMO)»")
	h.press("ctrl+r")
	h.m.answer.SetValue("Cliente Rossi")
	h.press("enter")
	h.press("delete")
	h.expect("Eliminare il profilo «Cliente Rossi»?")
	h.press("esc")
	h.press("up", "up", "up", "up", "delete", "delete") // the DHCP entry
	s, _, err := loadSettings(path)
	if err != nil || len(s.Profiles) != 6 || s.Profiles[0].Name != "192.168.x.x" || s.Profiles[3].Name != "Cliente Rossi" {
		t.Fatalf("not saved as edited: %v %+v", err, s.Profiles)
	}
	h.press("f2", "up", "p", "enter")
	if s, _, _ = loadSettings(path); s.Preferred != "eth" || s.PreferredName != "Ethernet" {
		t.Fatalf("preferred adapter not saved: %+v", s)
	}
	if !h.nic("usb").DHCP || h.nic("usb").Address != "" {
		t.Fatal("editing profiles changed the network")
	}
}

func TestImportExport(t *testing.T) {
	h, _ := saved(t)
	h.m.preview = false // the preview writes no file
	file := filepath.Join(t.TempDir(), "profili.json")
	h.press("ctrl+x")
	h.m.answer.SetValue(file)
	h.press("enter")
	h.expect("7 profili esportati")
	h.press("ctrl+x")
	h.m.answer.SetValue(file)
	h.press("enter")
	h.expect("il file esiste già")
	other := filepath.Join(t.TempDir(), "altri.json")
	data := `{"profiles": [{"name": "Switch (demo)", "address": "172.16.0.10/24"},
		{"name": "Nuovo", "address": "192.0.2.80/24", "gateway": "192.0.2.1", "dns": ["192.0.2.53"]},
		{"name": "Rotto", "address": "192.0.2.80/24", "gateway": "198.51.100.1"}]}`
	if err := os.WriteFile(other, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
	h.press("ctrl+o")
	h.m.answer.SetValue(other)
	h.press("enter")
	h.expect("1 profili importati")
	if p := h.m.profiles[len(h.m.profiles)-1]; len(h.m.profiles) != 8 || p.Name != "Nuovo" || p.Gateway != "192.0.2.1" {
		t.Fatalf("import: %+v", h.m.profiles)
	}
}

// Values that the form does not show are listed before a manual apply removes them.
func TestApplyRemovesExtra(t *testing.T) {
	h := newHarness(t)
	h.s.find("usb").Extra = []string{"192.0.2.99/24", "gateway 192.0.2.254"}
	h.m.reload()
	h.expect("Altri      192.0.2.99/24 · gateway 192.0.2.254")
	h.press("/", "Switch", "enter", "f10")
	h.expect("Rimuove 192.0.2.99/24 · gateway 192.0.2.254")
	h.press("esc")
	if n := h.nic("usb"); !n.DHCP || len(n.Extra) == 0 {
		t.Fatal("applied without the confirmation")
	}
	h.press("f10", "f10")
	if n := h.nic("usb"); n.DHCP || len(n.Extra) != 0 {
		t.Fatalf("not applied: %+v", n)
	}
	h.expect("Applicato a «Ethernet USB»")
}

func TestReadOnly(t *testing.T) {
	h := newHarness(t)
	load := h.m.b.load
	h.m.b.load = func() (snapshot, error) { s, err := load(); s.Elevated = false; return s, err }
	h.m.preview = false
	h.m.reload()
	h.expect("SOLA LETTURA")
	for _, k := range []string{"f10", "f8", "f9"} {
		h.press(k)
		h.expect("Servono privilegi di amministratore")
		if h.m.applying || h.m.q != nil {
			t.Fatalf("%s started without rights", k)
		}
	}
}

func TestEnableDisable(t *testing.T) {
	h := newHarness(t)
	h.press("f9")
	h.expect("Disabilitare «Ethernet USB»?")
	h.press("f9")
	if h.nic("usb").Status != "Disabled" {
		t.Fatal("not disabled")
	}
	h.expect("DISABILITATA")
	h.expect("Abilita scheda [F9]")
	h.press("f10")
	h.expect("scheda disabilitata") // apply refused by the backend, reported
	h.press("f9")
	if h.nic("usb").Status != "Up" {
		t.Fatal("not enabled")
	}
	h.expect("Scheda «Ethernet USB» abilitata: link attivo.")
}

// The real worker on this PC, read only: it must start and answer in the expected form.
func TestWorkerRead(t *testing.T) {
	if testing.Short() {
		t.Skip("starts Windows PowerShell")
	}
	script, err := filepath.Abs(filepath.Join("..", "IPConfig.ps1"))
	if err != nil {
		t.Fatal(err)
	}
	l, err := newLive(script)
	if err != nil {
		t.Fatal(err)
	}
	s, err := l.load()
	if err != nil || s.Host == "" || len(s.Adapters) == 0 || s.ReadAt.IsZero() {
		t.Fatalf("read: %v %+v", err, s)
	}
	for _, n := range s.Adapters {
		if n.ID == "" || n.Name == "" || !strings.Contains("Up Disconnected Disabled Unknown", n.Status) {
			t.Fatalf("adapter: %+v", n)
		}
	}
	if err := l.w.call(request{Op: "nope"}, readTimeout, nil); err == nil || !strings.Contains(err.Error(), "richiesta sconosciuta") {
		t.Fatalf("unknown request: %v", err)
	}
	// A change for an adapter that does not exist is refused before anything is touched.
	if err := l.w.call(request{Op: "renew", ID: "{00000000-0000-0000-0000-000000000000}"}, readTimeout, nil); err == nil {
		t.Fatal("renew of a missing adapter")
	}
}
