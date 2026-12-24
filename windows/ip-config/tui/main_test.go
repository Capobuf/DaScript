package main

import (
	"os"
	"strings"
	"testing"
	"time"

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

func TestParseAddress(t *testing.T) {
	ok := map[string]string{
		"172.16.30.50/24":              "172.16.30.50/24",
		" 172.16.30.50 ":               "172.16.30.50/24", // proposed prefix
		"10.0.0.1/255.255.0.0":         "10.0.0.1/16",
		"169.254.1.1/16":               "169.254.1.1/16",
		"192.0.2.0/31":                 "192.0.2.0/31",
		"192.0.2.7/32":                 "192.0.2.7/32",
		"192.168.1.10/255.255.255.252": "192.168.1.10/30",
	}
	for in, want := range ok {
		if p, err := parseAddress(in, 24); err != nil || p.String() != want {
			t.Errorf("%q: %v %v, want %s", in, p, err, want)
		}
	}
	for _, in := range []string{"", "172.16.", "172.16.300.1/24", "010.0.0.1/8", "10.0.0.0/24", "10.0.0.255/24",
		"127.0.0.1/8", "224.0.0.1/24", "10.0.0.1/33", "10.0.0.1/0", "10.0.0.1/255.0.255.0", "10.0.0.1/", "::1/64"} {
		if p, err := parseAddress(in, 24); err == nil {
			t.Errorf("%q accepted as %v", in, p)
		}
	}
	if _, err := parseAddress("172.16.30.50", 0); err == nil {
		t.Error("an address without prefix and no proposal was accepted")
	}
	p, _ := parseAddress("192.0.2.10/24", 24)
	for gw, valid := range map[string]bool{"": true, "192.0.2.1": true, "192.0.2.10": false, "192.0.2.255": false, "198.51.100.1": false} {
		if _, err := parseGateway(gw, p); (err == nil) != valid {
			t.Errorf("gateway %q: %v", gw, err)
		}
	}
	if dns, err := parseDNS("192.0.2.53, 198.51.100.53;127.0.0.1"); err != nil || len(dns) != 3 {
		t.Errorf("dns: %v %v", dns, err)
	}
	if mask(24) != "255.255.255.0" || mask(30) != "255.255.255.252" {
		t.Error("mask")
	}
}

type harness struct {
	t   *testing.T
	m   *model
	s   *sim
	now time.Time
}

func newHarness(t *testing.T) *harness {
	h := &harness{t: t, now: time.Date(2026, 12, 16, 9, 0, 0, 0, time.UTC)}
	clock = func() time.Time { return h.now }
	t.Cleanup(func() { clock = time.Now })
	b, s := newPreview()
	s.delay = 0
	h.m, h.s = newModel(b, previewSettings(), true), s
	h.m.Update(tea.WindowSizeMsg{Width: 120, Height: 32})
	return h
}

// press sends keys; a command started by the last key (the apply) runs to completion.
func (h *harness) press(keys ...string) {
	var cmd tea.Cmd
	for _, k := range keys {
		_, cmd = h.m.Update(keyMsg(k))
	}
	h.finish(cmd)
}

func (h *harness) finish(cmd tea.Cmd) {
	if cmd != nil {
		if msg, ok := cmd().(appliedMsg); ok {
			h.m.Update(msg)
		}
	}
}

// click presses the left button dx cells into the last place that shows text.
func (h *harness) click(text string, dx int) { h.mouse(text, dx, tea.MouseButtonLeft) }

func (h *harness) mouse(text string, dx int, b tea.MouseButton) {
	h.t.Helper()
	lines := strings.Split(h.screen(), "\n")
	for y := len(lines) - 1; y >= 0; y-- {
		if i := strings.LastIndex(lines[y], text); i >= 0 {
			_, cmd := h.m.Update(tea.MouseMsg{X: lipgloss.Width(lines[y][:i]) + dx, Y: y, Button: b, Action: tea.MouseActionPress})
			h.finish(cmd)
			return
		}
	}
	h.t.Fatalf("nothing to click: %q", text)
}

func (h *harness) wait(d time.Duration) {
	h.now = h.now.Add(d)
	h.m.Update(tickMsg{})
}

func (h *harness) nic(id string) nic {
	for _, n := range h.s.nics {
		if n.ID == id {
			return n
		}
	}
	h.t.Fatalf("%s not present", id)
	return nic{}
}

func (h *harness) screen() string {
	h.t.Helper()
	lines := h.m.screen(h.m.width, h.m.height)
	if len(lines) != h.m.height {
		h.t.Fatalf("%d lines, want %d", len(lines), h.m.height)
	}
	for i, l := range lines {
		if w := lipgloss.Width(l); w >= h.m.width {
			h.t.Fatalf("line %d is %d cells wide on %d: %q", i, w, h.m.width, l)
		}
	}
	return ansiStrip(strings.Join(lines, "\n"))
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
	return b.String()
}

func (h *harness) expect(text string) {
	h.t.Helper()
	if s := h.screen(); !strings.Contains(s, text) {
		h.t.Fatalf("screen has no %q:\n%s", text, s)
	}
}

// Flow 1: open on the preferred adapter, follow link and DHCP while focus and draft stay.
func TestArrival(t *testing.T) {
	h := newHarness(t)
	h.expect("Ethernet USB · Realtek USB GbE Family Controller")
	h.expect("[predefinita]")
	h.expect("LINK ATTIVO · 1 Gbps")
	h.expect("MAC 00-00-5E-00-53-02")
	h.expect("in attesa · 0 s")
	h.press("tab", "space", "tab", "1") // manual, then a character in the address
	focus, draft := h.m.focus, h.m.address.Value()
	h.wait(apipaAfter)
	h.expect("nessun lease · 8 s")
	h.expect("aggiornato 09:00:08") // refreshed by the tick, without F5
	h.press("f5")
	h.expect("Rilettura richiesta")
	h.expect("IPv4 · APIPA")
	h.expect("169.254.83.17/16")
	if h.m.focus != focus || h.m.address.Value() != draft {
		t.Fatalf("refresh moved focus or draft: %v %q", h.m.focus, h.m.address.Value())
	}
	h.press("alt+1")
	h.expect("CAVO SCOLLEGATO")
	h.expect("senza link")
	h.press("alt+1")
	h.expect("in attesa · 0 s")
	if n := h.nic("usb"); n.DHCP != true || n.Address != "" {
		t.Fatalf("simulation keys changed the configuration: %+v", n)
	}
}

// Flow 2: search by IP, load a saved profile, apply it with one explicit command.
func TestSavedProfile(t *testing.T) {
	h := newHarness(t)
	h.press("/", "172.16")
	h.expect("2/7")
	h.expect("172.16.x.x")
	h.expect("Switch (demo)")
	h.press("down", "enter")
	if h.m.address.Value() != "172.16.0.10/24" || h.m.dhcp || h.m.profiles[h.m.loaded].Name != "Switch (demo)" {
		t.Fatalf("profile not loaded: %q", h.m.address.Value())
	}
	h.expect("■ Switch (demo)")
	h.expect("* modifiche non applicate")
	if n := h.nic("usb"); !n.DHCP {
		t.Fatal("loading a profile changed the network")
	}
	h.press("f10") // applies at once
	if n := h.nic("usb"); n.DHCP || n.Address != "172.16.0.10/24" || n.Gateway != "" || len(n.DNS) != 0 {
		t.Fatalf("not applied: %+v", n)
	}
	h.expect("Applicato a «Ethernet USB». Ora: manuale 172.16.0.10/24")
	h.expect("uguale alla scheda")
}

// Flow 3: a template, the rest typed, a wrong value and a fix, applied without saving.
func TestAddressOnTheFly(t *testing.T) {
	h := newHarness(t)
	h.press("/", "172.16", "enter")
	if h.m.focus != fAddress || h.m.address.Value() != "172.16." || h.m.address.Position() != 7 {
		t.Fatalf("template: focus %v value %q pos %d", h.m.focus, h.m.address.Value(), h.m.address.Position())
	}
	h.press("30.50/24")
	h.expect("Valida · maschera 255.255.255.0 · rete 172.16.30.0/24")
	h.expect("■ 172.16.x.x · modificato")
	h.press("home", "right", "right", "right", "right", "right", "right", "backspace", "backspace", "20")
	if h.m.address.Value() != "172.20.30.50/24" {
		t.Fatalf("second octet not edited: %q", h.m.address.Value())
	}
	h.press("down", "1.2.3.4") // gateway outside the subnet
	h.press("f10")
	if h.m.applying || h.m.focus != fGateway || !h.nic("usb").DHCP {
		t.Fatal("an invalid gateway was applied")
	}
	h.expect("Non applicabile, gateway: 1.2.3.4 è fuori da 172.20.30.0/24")
	h.press("ctrl+s")
	if h.m.q != nil {
		t.Fatal("an invalid draft can be saved")
	}
	h.m.gateway.SetValue("")
	h.press("f10")
	if n := h.nic("usb"); n.Address != "172.20.30.50/24" {
		t.Fatalf("not applied: %+v", n)
	}
	if len(h.m.profiles) != 7 {
		t.Fatal("applying saved a profile")
	}
	// A pasted address with mask replaces the field.
	h.m.setFocus(fAddress)
	h.m.address.SetValue("")
	h.m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("192.0.2.33/255.255.255.0\n"), Paste: true})
	if c, _, err := h.m.draft(); err != nil || c.Address.String() != "192.0.2.33/24" {
		t.Fatalf("paste: %q %v", h.m.address.Value(), err)
	}
}

// Flow 4: back to DHCP; enabling DHCP and getting a lease are reported apart.
func TestBackToDHCP(t *testing.T) {
	h := newHarness(t)
	h.press("f2", "up", "enter") // Ethernet, where a DHCP server answers
	if h.m.selID != "eth" {
		t.Fatalf("destination %s", h.m.selID)
	}
	h.press("/", "192.168", "enter", "192.0.2.80/24")
	h.press("f10")
	h.press("f6")
	if !h.m.dhcp || !h.m.dnsAuto {
		t.Fatal("F6 did not prepare DHCP")
	}
	h.press("f10")
	h.expect("DHCP attivato su «Ethernet»: lease non ancora acquisito")
	h.expect("in attesa · 0 s")
	h.wait(leaseAfter)
	h.expect("Lease acquisito su «Ethernet»: 192.0.2.57/24 da 192.0.2.1.")
	h.expect("DHCP · LEASE")
	h.expect("server 192.0.2.1")
	if n := h.nic("usb"); !n.DHCP || n.Address != "" {
		t.Fatalf("the other adapter changed: %+v", n)
	}
}

// Flow 5: the preferred USB adapter goes away; nothing moves to another adapter by itself.
func TestAdapterChoice(t *testing.T) {
	h := newHarness(t)
	h.press("alt+2")
	h.expect("ASSENTE")
	h.expect("Scheda «Ethernet USB» non presente.")
	h.press("f6", "f10")
	if h.m.applying || h.m.selID != "usb" {
		t.Fatal("applied without a destination")
	}
	h.expect("scegliere la destinazione con [F2] prima di applicare")
	h.press("f2")
	h.expect("Ethernet USB")
	h.expect("assente · pred.")
	h.press("up", "up", "p", "enter") // Wi-Fi, also marked as preferred
	if h.m.selID != "wifi" || h.m.preferred != "wifi" {
		t.Fatalf("destination %s preferred %s", h.m.selID, h.m.preferred)
	}
	h.expect("Wi-Fi · Intel(R) Wi-Fi 6 AX201 160MHz")
	h.expect("[predefinita]")
	// A failed apply reports the error and leaves the adapter as it was.
	before := h.nic("wifi")
	h.press("/", "Ufficio", "enter", "alt+3", "f10")
	h.expect("Rischio si interrompe RDP 198.51.100.77: sessione remota su questa scheda") // asked before applying
	h.press("f10")
	h.expect("Applicazione su «Wi-Fi» non riuscita: errore simulato (Alt+3): nessuna modifica. Stato riletto.")
	if after := h.nic("wifi"); after.Address != before.Address || after.DHCP != before.DHCP {
		t.Fatalf("failed apply changed the adapter: %+v", after)
	}
	// Saving keeps the network as it is.
	h.press("ctrl+s")
	h.m.answer.SetValue("Cliente demo")
	h.press("enter")
	if h.m.profiles[len(h.m.profiles)-1].Name != "Cliente demo" || h.nic("wifi").Address != before.Address {
		t.Fatal("profile not saved, or the network changed")
	}
}

// The arrows cross between the list and the form; a toggle picks its options with them.
func TestArrows(t *testing.T) {
	h := newHarness(t)
	h.press("right")
	if h.m.focus != fMode {
		t.Fatalf("→ from the list: focus %v", h.m.focus)
	}
	h.press("right")
	if h.m.dhcp || h.m.focus != fMode {
		t.Fatal("→ on IPv4 did not pick Manuale")
	}
	h.press("left")
	if !h.m.dhcp || h.m.focus != fMode {
		t.Fatal("← on Manuale did not pick DHCP")
	}
	h.press("left")
	if h.m.focus != fList {
		t.Fatalf("← on the first option: focus %v", h.m.focus)
	}
	h.press("right", "space", "down", "1", "left", "left")
	if h.m.focus != fList || h.m.address.Value() != "1" {
		t.Fatalf("← at the start of a field: focus %v value %q", h.m.focus, h.m.address.Value())
	}
	h.press("right") // back to the last field used
	if h.m.focus != fAddress {
		t.Fatalf("→ went to %v", h.m.focus)
	}
	h.m.setFocus(fActions)
	h.press("right", "right", "right", "left", "left", "left")
	if h.m.focus != fList {
		t.Fatalf("← on the first button: focus %v", h.m.focus)
	}
}

// The selected row is a colored bar: amber with the focus there, gray otherwise; a marker without colors.
func TestSelectionBar(t *testing.T) {
	h := newHarness(t)
	row := func() string {
		for _, l := range h.m.screen(h.m.width, h.m.height) {
			if strings.Contains(ansiStrip(l), "DHCP + DNS automatici") {
				return l
			}
		}
		t.Fatal("no row")
		return ""
	}
	amber, gray := bg(ui.Accent), bg(ui.Surface)
	if l := row(); !strings.Contains(l, amber) {
		t.Fatalf("focused selection without the amber bar: %q", l)
	}
	h.press("right")
	if l := row(); strings.Contains(l, amber) || !strings.Contains(l, gray) {
		t.Fatalf("selection without focus: %q", l)
	}
	r := lipgloss.DefaultRenderer()
	r.SetColorProfile(termenv.Ascii)
	defer r.SetColorProfile(termenv.TrueColor)
	h.press("left")
	h.expect("»  DHCP + DNS automatici")
	h.expect("< Applica a «Ethernet USB» [F10] >")
}

// bg is the escape sequence of a background color, as the renderer writes it.
func bg(c lipgloss.Color) string {
	s := lipgloss.NewStyle().Background(c).Render("x")
	return s[2:strings.Index(s, "m")]
}

// Errors blink: the background of the badge alternates, the text stays.
func TestBlink(t *testing.T) {
	h := newHarness(t)
	badge := func() string {
		for _, l := range h.m.screen(h.m.width, h.m.height) {
			if strings.Contains(l, "CAVO SCOLLEGATO") {
				return l
			}
		}
		t.Fatal("no badge")
		return ""
	}
	h.press("alt+1")
	h.m.Update(blinkMsg{})
	on := badge()
	h.m.Update(blinkMsg{})
	off := badge()
	if !strings.Contains(on, bg(ui.Failure)) || strings.Contains(off, bg(ui.Failure)) {
		t.Fatalf("the badge does not blink:\n%q\n%q", on, off)
	}
	if h.m.blink {
		h.m.Update(blinkMsg{})
	}
	h.press("alt+1")
	if strings.Contains(strings.Join(h.m.screen(h.m.width, h.m.height), ""), bg(ui.Failure)) {
		t.Fatal("red with the link up")
	}
}

// F7 releases after a confirmation, F8 renews; both only where DHCP is on and there is link.
func TestReleaseRenew(t *testing.T) {
	h := newHarness(t)
	h.press("f2", "up", "enter") // Ethernet, where a DHCP server answers
	h.expect("DHCP · LEASE")
	h.press("f7")
	h.expect("Rilasciare il lease DHCP di «Ethernet»?")
	h.press("esc")
	if n := h.nic("eth"); !n.leased() {
		t.Fatal("Esc released the lease")
	}
	h.press("f7", "enter")
	if n := h.nic("eth"); n.Address != "" || !n.DHCP {
		t.Fatalf("not released: %+v", n)
	}
	h.expect("Lease rilasciato su «Ethernet»")
	h.wait(time.Minute)
	h.expect("nessuna richiesta")
	h.press("f8")
	if n := h.nic("eth"); n.Address != "192.0.2.57/24" || !n.leased() {
		t.Fatalf("not renewed: %+v", n)
	}
	h.expect("Lease rinnovato su «Ethernet»: 192.0.2.57/24 da 192.0.2.1.")

	h.press("f2", "down", "enter") // back to the USB adapter: nobody answers
	h.press("f8")
	h.expect("Rinnovo del lease su «Ethernet USB» non riuscito: nessuna risposta DHCP")
	h.expect("169.254.83.17/16")
	h.press("alt+1", "f8")
	h.expect("non ha link: rilascio e rinnovo non sono possibili")
	h.press("alt+1", "f2", "down", "enter") // Wi-Fi, then a manual address
	h.press("/", "Ufficio", "enter", "f10", "f10")
	h.press("f7")
	if h.m.q != nil {
		t.Fatal("release offered with DHCP off")
	}
	h.expect("DHCP disattivato su «Wi-Fi»: [F6] e [F10] per passare al DHCP.")
}

// + and Ctrl+N start an empty manual draft; it joins the list only when saved.
func TestNewProfile(t *testing.T) {
	h := newHarness(t)
	h.m.Update(tea.WindowSizeMsg{Width: 165, Height: 60})
	h.click("+ Nuovo", 0)
	if !h.m.fresh || h.m.dhcp || h.m.focus != fAddress || h.m.address.Value() != "" || len(h.m.profiles) != 7 {
		t.Fatal("+ did not start an empty profile")
	}
	h.expect("+ nuovo profilo · salvarlo con [Ctrl+S]")
	h.press("esc", "/", "Ufficio", "enter") // a loaded profile is replaced by Ctrl+N
	h.press("ctrl+n")
	if !h.m.fresh || h.m.gateway.Value() != "" || h.m.loaded != -1 {
		t.Fatal("Ctrl+N kept the loaded profile")
	}
	h.press("192.0.2.44/24", "ctrl+s")
	if h.m.q == nil || !h.m.q.input || h.m.answer.Value() != "" {
		t.Fatal("Ctrl+S does not ask a new name")
	}
	h.press("Banco prova", "enter")
	if len(h.m.profiles) != 8 || h.m.profiles[7].Address != "192.0.2.44/24" || h.m.fresh || !h.nic("usb").DHCP {
		t.Fatal("new profile not saved, or the network changed")
	}
}

func TestMouse(t *testing.T) {
	h := newHarness(t)
	h.m.Update(tea.WindowSizeMsg{Width: 165, Height: 60})
	h.mouse("Stampante (demo)", 0, tea.MouseButtonWheelDown)
	if h.m.cursor != 1 {
		t.Fatalf("wheel: cursor %d", h.m.cursor)
	}
	h.click("Switch (demo)", 0)
	if h.m.loaded < 0 || h.m.profiles[h.m.loaded].Name != "Switch (demo)" || h.m.focus != fList {
		t.Fatal("click on a profile did not load it")
	}
	h.click("[ ] DHCP", 0)
	if !h.m.dhcp || h.m.focus != fMode {
		t.Fatal("click on DHCP")
	}
	h.click("[ ] Manuale", 0)
	h.click("172.16.0.10/24", 4) // on the "1" of "16": the cursor goes before it
	if h.m.focus != fAddress || h.m.address.Position() != 4 {
		t.Fatalf("click in the address: focus %v cursor %d", h.m.focus, h.m.address.Position())
	}
	h.click("Applica a «Ethernet USB» [F10]", 0) // applies at once
	if n := h.nic("usb"); n.DHCP || n.Address != "172.16.0.10/24" {
		t.Fatalf("click on Applica: %+v", n)
	}
	h.click("Scheda [F2]", 0)
	h.click("Wi-Fi", 0)
	if h.m.picker || h.m.selID != "wifi" {
		t.Fatalf("picker by click: %v %s", h.m.picker, h.m.selID)
	}
	h.click("Rilascia lease [F7]", 0)
	if h.m.q == nil {
		t.Fatal("click on Rilascia did not ask")
	}
	h.click("[ ] DHCP", 0) // only the question can be clicked now
	if h.m.q == nil || h.m.dhcp {
		t.Fatal("the form reacted under the question")
	}
	h.click("Annulla [Esc]", 0)
	if n := h.nic("wifi"); h.m.q != nil || !n.leased() {
		t.Fatal("cancel by click")
	}
	h.click("Elenco [Esc]", 0) // footer keys can be clicked
	if h.m.focus != fList {
		t.Fatalf("click on Esc: focus %v", h.m.focus)
	}
}

func TestScreenSizes(t *testing.T) {
	h := newHarness(t)
	for _, size := range [][2]int{{220, 100}, {160, 45}, {120, 30}, {100, 26}, {89, 24}, {70, 20}, {40, 12}, {20, 5}} {
		h.m.Update(tea.WindowSizeMsg{Width: size[0], Height: size[1]})
		h.screen()
		h.press("f2")
		h.screen()
		h.press("esc", "/", "172.16", "enter", "300")
		h.screen()
		h.press("f10")
		h.screen()
		h.press("esc", "esc")
	}
	h.m.sized = false
	h.m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	if !h.m.collapsed || strings.Contains(h.screen(), "PROFILI") {
		t.Fatal("the list is not collapsed on a narrow console")
	}
	h.press("/")
	h.expect("PROFILI")
}

// The build version closes the function-key bar without covering keys or their clicks;
// local builds show none.
func TestFooterVersion(t *testing.T) {
	defer func(v string) { ui.Version = v }(ui.Version)
	h := newHarness(t)
	h.m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	if strings.Contains(h.screen(), "v0.") {
		t.Fatal("local build shows a version")
	}
	ui.Version = "0.0.1"
	for _, size := range [][2]int{{80, 24}, {120, 32}} {
		h.m.Update(tea.WindowSizeMsg{Width: size[0], Height: size[1]})
		lines := strings.Split(strings.TrimRight(h.screen(), "\n "), "\n")
		bar := strings.TrimRight(lines[len(lines)-1], " ")
		if !strings.HasSuffix(bar, "v0.0.1") || !strings.Contains(bar, "Scheda [F2]") || strings.Count(h.screen(), "v0.0.1") != 1 {
			t.Fatalf("%v: bar %q", size, bar)
		}
	}
	h.m.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	h.press("/", "192.168", "enter", "192.0.2.80/24")
	h.click("DHCP [F6]", 1)
	if !h.m.dhcp {
		t.Fatal("a key of the bar no longer reacts to a click")
	}
	// A pending question replaces the bar, version included: nothing else to read there.
	h.press("f2", "up", "enter", "f7") // Ethernet: DHCP with link, so F7 asks first
	if h.m.q == nil || strings.Contains(h.screen(), "v0.0.1") {
		t.Fatal("version shown under a question")
	}
}
