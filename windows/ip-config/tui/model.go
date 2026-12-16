package main

import (
	"cmp"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/cursor"
	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"

	"github.com/Capobuf/DaScript/ui"
)

// backend reads and changes the interfaces: the preview simulation for now.
type backend struct {
	load     func() (snapshot, error)
	apply    func(id string, c config) error
	release  func(id string) error // DHCP lease
	renew    func(id string) error
	simulate func(key, id string) string // preview only
}

type focus int

const (
	fList focus = iota
	fSearch
	fMode
	fAddress
	fGateway
	fDNSMode
	fDNS
	fActions
)

var actions = []string{"Applica", "Salva profilo", "Riparti dai valori attuali"}

type tickMsg struct{}

type blinkMsg struct{}

// appliedMsg ends an operation on an interface: "apply", "release" or "renew".
type appliedMsg struct {
	id, op string
	c      config
	err    error
}

// level of the last outcome, shown with its color.
type level int

const (
	info level = iota
	note
	good
	bad
)

type model struct {
	b             backend
	preview       bool
	width, height int
	sized         bool

	snap      snapshot
	readErr   error
	readAt    time.Time         // last successful read: the status refreshes every second
	names     map[string]string // last known name of every adapter, also once it is gone
	selID     string            // destination for this session
	preferred string            // DaScript's default adapter: Windows priorities are not touched

	profiles []profile
	cursor   int // position in the filtered list
	loaded   int // profile in the draft, -1 none
	edited   bool
	proposed int // prefix used when the address has none

	focus     focus
	lastForm  focus // where → goes back to from the list
	collapsed bool
	action    int
	zones     []zone

	search, address, gateway, dns, name textinput.Model
	dhcp, dnsAuto                       bool

	picker      bool
	pickCursor  int
	showVirtual bool

	naming         bool
	fresh          bool // draft started with Ctrl+N, not saved yet
	confirmRelease bool
	applying       bool
	awaitLease     string // DHCP enabled there, lease not seen yet
	blink          bool   // phase of the alerts that blink

	result      string
	resultLevel level
	resultAt    time.Time
}

func newInput(placeholder string) textinput.Model {
	t := textinput.New()
	t.Prompt, t.Placeholder = "", placeholder
	t.TextStyle, t.PlaceholderStyle = st.field, st.fieldDim
	t.Cursor.Style, t.Cursor.TextStyle = ui.S.Accent, st.field
	t.Cursor.SetMode(cursor.CursorStatic)
	return t
}

func newModel(b backend, preferred string, profiles []profile, preview bool) *model {
	initLooks()
	m := &model{lastForm: fMode, b: b, preview: preview, preferred: preferred, profiles: profiles, loaded: -1, proposed: 24,
		dhcp: true, dnsAuto: true, names: map[string]string{}}
	m.search, m.address, m.gateway = newInput("nome o indirizzo"), newInput("es. 192.168.1.10/24"), newInput("nessuno")
	m.dns, m.name = newInput("nessuno"), newInput("nome del profilo")
	m.reload()
	m.selID = preferred
	if preferred == "" {
		for _, n := range m.snap.Adapters {
			if !n.Virtual {
				m.selID = n.ID
				break
			}
		}
	}
	if m.sel() == nil {
		m.say(bad, "Scheda predefinita non presente: scegliere la destinazione con [F2].")
	} else {
		m.fromAdapter()
		m.say(info, "Stato letto da «"+m.selName()+"». Nessuna modifica finché non si applica con [F10].")
	}
	m.setFocus(fList)
	return m
}

func tick() tea.Cmd { return tea.Tick(time.Second, func(time.Time) tea.Msg { return tickMsg{} }) }

func blinkTick() tea.Cmd {
	return tea.Tick(500*time.Millisecond, func(time.Time) tea.Msg { return blinkMsg{} })
}

func (m *model) Init() tea.Cmd { return tea.Batch(tick(), blinkTick()) }

func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
		if !m.sized {
			m.sized = true
			m.setCollapsed(msg.Width < 90)
		}
		m.resizeInputs()
	case tickMsg:
		m.reload()
		return m, tick()
	case blinkMsg:
		m.blink = !m.blink
		return m, blinkTick()
	case appliedMsg:
		m.applied(msg)
	case tea.KeyMsg:
		return m, m.key(msg)
	case tea.MouseMsg:
		return m, m.mouse(msg)
	default: // clipboard paste of the focused text input
		t := m.input(m.focus)
		if m.naming {
			t = &m.name
		}
		if t != nil {
			var cmd tea.Cmd
			*t, cmd = t.Update(msg)
			return m, cmd
		}
	}
	return m, nil
}

func (m *model) say(lv level, text string) {
	m.result, m.resultLevel, m.resultAt = text, lv, clock()
}

// modal: a question in the footer takes every key.
func (m *model) modal() bool { return m.confirmRelease || m.naming }

func (m *model) find(id string) *nic {
	for i := range m.snap.Adapters {
		if m.snap.Adapters[i].ID == id {
			return &m.snap.Adapters[i]
		}
	}
	return nil
}

func (m *model) sel() *nic { return m.find(m.selID) }

func (m *model) selName() string {
	if name := m.names[m.selID]; name != "" {
		return name
	}
	return m.selID
}

// reload rereads the interfaces; draft and focus are left as they are.
func (m *model) reload() {
	snap, err := m.b.load()
	if err != nil {
		m.readErr = err
		return
	}
	m.snap, m.readErr, m.readAt = snap, nil, clock()
	for _, n := range snap.Adapters {
		m.names[n.ID] = n.Name
	}
	if m.awaitLease == "" {
		return
	}
	switch n := m.find(m.awaitLease); {
	case n == nil || !n.DHCP:
		m.awaitLease = ""
	case n.leased():
		m.say(good, fmt.Sprintf("Lease acquisito su «%s»: %s da %s.", n.Name, n.Address, n.DHCPServer))
		m.awaitLease = ""
	}
}

func (m *model) input(f focus) *textinput.Model {
	switch f {
	case fSearch:
		return &m.search
	case fAddress:
		return &m.address
	case fGateway:
		return &m.gateway
	case fDNS:
		return &m.dns
	}
	return nil
}

func (m *model) setFocus(f focus) {
	for _, t := range []*textinput.Model{&m.search, &m.address, &m.gateway, &m.dns} {
		t.Blur()
	}
	m.focus, m.picker = f, false
	if f >= fMode {
		m.lastForm = f
	}
	if t := m.input(f); t != nil {
		t.Focus()
	}
	if f == fList || f == fSearch {
		m.collapsed = false
	}
}

func (m *model) setCollapsed(c bool) {
	m.collapsed = c
	if c && (m.focus == fList || m.focus == fSearch) {
		m.setFocus(fMode)
	}
}

// stops is the Tab order; fields that the mode makes irrelevant are skipped.
func (m *model) stops() []focus {
	var s []focus
	if !m.collapsed {
		s = append(s, fList)
	}
	s = append(s, fMode)
	if !m.dhcp {
		s = append(s, fAddress, fGateway)
	}
	s = append(s, fDNSMode)
	if !m.dnsAuto {
		s = append(s, fDNS)
	}
	return append(s, fActions)
}

// toForm is → from the list: back to the last field used.
func (m *model) toForm() {
	f := m.lastForm
	if !slices.Contains(m.stops(), f) {
		f = fMode
	}
	m.setFocus(f)
}

func (m *model) move(d int) {
	s, f := m.stops(), m.focus
	if f == fSearch {
		f = fList
	}
	i := slices.Index(s, f)
	if i < 0 {
		i = 0
	} else {
		i = (i + d + len(s)) % len(s)
	}
	m.setFocus(s[i])
}

func (m *model) key(k tea.KeyMsg) tea.Cmd {
	s := k.String()
	if s == "ctrl+c" {
		return tea.Quit
	}
	switch {
	case m.applying:
		return nil
	case m.confirmRelease:
		m.confirmRelease = false
		if s == "f7" || s == "enter" {
			return m.start("release", config{})
		}
		m.say(info, "Rilascio annullato: nessuna modifica.")
		return nil
	case m.naming:
		switch s {
		case "enter":
			m.saveProfile()
		case "esc":
			m.naming = false
			m.say(info, "Salvataggio annullato.")
		default:
			var cmd tea.Cmd
			m.name, cmd = m.name.Update(k)
			return cmd
		}
		return nil
	case m.picker:
		m.pickerKey(s)
		return nil
	}
	switch s {
	case "f2":
		m.picker, m.collapsed = true, false
		m.pickCursor = max(0, slices.IndexFunc(m.pickItems(), func(p pick) bool { return p.id == m.selID }))
	case "f3":
		m.setCollapsed(!m.collapsed)
	case "f5":
		m.reload()
		m.say(info, "Stato aggiornato ora; senza [F5] si aggiorna da solo ogni secondo.")
	case "f6":
		m.dhcp, m.dnsAuto, m.edited = true, true, false
		m.loaded = slices.IndexFunc(m.profiles, func(p profile) bool { return p.DHCP && p.DNSAuto })
		m.say(note, "Bozza: IP e DNS automatici. [F10] per applicare a «"+m.selName()+"».")
	case "f7":
		return m.dhcpOp("release")
	case "f8":
		return m.dhcpOp("renew")
	case "f10":
		return m.requestApply()
	case "ctrl+s":
		m.askName()
	case "ctrl+n":
		m.newProfile()
	case "tab":
		m.move(1)
	case "shift+tab":
		m.move(-1)
	case "alt+1", "alt+2", "alt+3":
		if m.b.simulate != nil {
			m.say(note, m.b.simulate(s, m.selID))
			m.reload()
		}
	default:
		return m.fieldKey(k)
	}
	return nil
}

func (m *model) fieldKey(k tea.KeyMsg) tea.Cmd {
	s := k.String()
	if t := m.input(m.focus); m.focus != fSearch && t != nil {
		switch s {
		case "enter", "down":
			m.move(1)
		case "up":
			m.move(-1)
		case "esc":
			m.setFocus(fList)
		case "left":
			if t.Position() == 0 {
				m.setFocus(fList)
				return nil
			}
			fallthrough
		default:
			before := t.Value()
			var cmd tea.Cmd
			*t, cmd = t.Update(k)
			m.edited = m.edited || t.Value() != before
			return cmd
		}
		return nil
	}
	if m.focus == fList || m.focus == fSearch {
		items := m.items()
		switch s {
		case "up":
			m.cursor = max(0, m.cursor-1)
		case "down":
			m.cursor = max(0, min(len(items)-1, m.cursor+1))
		case "enter":
			if m.cursor < len(items) {
				m.load(items[m.cursor])
			}
		case "esc":
			if m.search.Value() != "" {
				m.search.SetValue("")
				m.cursor = 0
			} else if m.focus == fSearch {
				m.setFocus(fList)
			} else {
				m.say(info, "[Ctrl+C] per uscire.")
			}
		case "right":
			if m.focus == fList || m.search.Position() == len([]rune(m.search.Value())) {
				m.toForm()
				return nil
			}
			fallthrough
		case "/":
			if m.focus == fList {
				m.setFocus(fSearch)
				return nil
			}
			fallthrough
		default:
			if m.focus == fSearch {
				before := m.search.Value()
				var cmd tea.Cmd
				m.search, cmd = m.search.Update(k)
				if m.search.Value() != before {
					m.cursor = 0
				}
				return cmd
			}
		}
		return nil
	}
	switch s {
	case "/":
		m.setFocus(fSearch)
	case "esc":
		m.setFocus(fList)
	case "up":
		m.move(-1)
	case "down":
		m.move(1)
	}
	// ← at the left edge of a row goes back to the list; → never leaves the row.
	if m.focus == fActions {
		switch s {
		case "left":
			if m.action == 0 {
				m.setFocus(fList)
			} else {
				m.action--
			}
		case "right":
			m.action = min(len(actions)-1, m.action+1)
		case " ", "enter":
			return m.runAction()
		}
		return nil
	}
	leftOn := m.focus == fMode && m.dhcp || m.focus == fDNSMode && m.dnsAuto
	switch s {
	case " ", "enter":
		m.setOption(m.focus, !leftOn)
	case "right":
		if leftOn {
			m.setOption(m.focus, false)
		}
	case "left":
		if leftOn || !m.setOption(m.focus, true) {
			m.setFocus(fList)
		}
	}
	return nil
}

// setOption picks the left option (DHCP, automatic DNS) or the right one of a toggle.
func (m *model) setOption(f focus, left bool) bool {
	switch {
	case f == fMode:
		m.dhcp, m.edited = left, true
		if !left {
			m.dnsAuto = false
		}
	case f == fDNSMode && left && !m.dhcp:
		m.say(note, "Con IPv4 manuale i DNS sono manuali: lasciare vuoto per nessun DNS.")
		return false
	case f == fDNSMode:
		m.dnsAuto, m.edited = left, true
	}
	return true
}

func (m *model) mouse(e tea.MouseMsg) tea.Cmd {
	if m.applying {
		return nil
	}
	switch e.Button {
	case tea.MouseButtonWheelUp, tea.MouseButtonWheelDown:
		if m.modal() {
			return nil
		}
		d := 1
		if e.Button == tea.MouseButtonWheelUp {
			d = -1
		}
		if m.picker {
			m.pickCursor = max(0, min(len(m.pickItems())-1, m.pickCursor+d))
		} else {
			m.cursor = max(0, min(len(m.items())-1, m.cursor+d))
		}
	case tea.MouseButtonLeft:
		if e.Action != tea.MouseActionPress {
			return nil
		}
		for _, z := range m.zones {
			if e.Y == z.y && e.X >= z.x0 && e.X < z.x1 {
				return z.do(e.X - z.x0)
			}
		}
	}
	return nil
}

// keyTypes names the special keys; keyMsg builds the message for clicks on hints and for tests.
var keyTypes = map[string]tea.KeyType{
	"enter": tea.KeyEnter, "esc": tea.KeyEsc, "tab": tea.KeyTab, "shift+tab": tea.KeyShiftTab, "space": tea.KeySpace,
	"up": tea.KeyUp, "down": tea.KeyDown, "left": tea.KeyLeft, "right": tea.KeyRight, "home": tea.KeyHome,
	"end": tea.KeyEnd, "backspace": tea.KeyBackspace, "ctrl+s": tea.KeyCtrlS, "ctrl+c": tea.KeyCtrlC, "ctrl+n": tea.KeyCtrlN,
	"f2": tea.KeyF2, "f3": tea.KeyF3, "f5": tea.KeyF5, "f6": tea.KeyF6, "f7": tea.KeyF7, "f8": tea.KeyF8,
	"f9": tea.KeyF9, "f10": tea.KeyF10,
}

func keyMsg(name string) tea.KeyMsg {
	if k, ok := strings.CutPrefix(name, "alt+"); ok {
		msg := keyMsg(k)
		msg.Alt = true
		return msg
	}
	if t, ok := keyTypes[name]; ok {
		return tea.KeyMsg{Type: t}
	}
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(name)}
}

func (m *model) runAction() tea.Cmd {
	switch m.action {
	case 0:
		return m.requestApply()
	case 1:
		m.askName()
	default:
		if m.sel() == nil {
			m.say(bad, "Scheda «"+m.selName()+"» non presente: nessun valore da leggere.")
			return nil
		}
		m.fromAdapter()
		m.say(info, "Bozza ripartita dai valori attuali di «"+m.selName()+"».")
	}
	return nil
}

// items are the profiles that match the search, by name or address.
func (m *model) items() []int {
	q := strings.ToLower(strings.TrimSpace(m.search.Value()))
	var out []int
	for i, p := range m.profiles {
		if q == "" || strings.Contains(strings.ToLower(p.Name), q) || strings.Contains(p.Address, q) {
			out = append(out, i)
		}
	}
	return out
}

// load puts a profile in the draft; the network is not touched.
func (m *model) load(i int) {
	p := m.profiles[i]
	m.loaded, m.edited, m.fresh = i, false, false
	m.dhcp, m.dnsAuto = p.DHCP, p.DHCP && p.DNSAuto
	m.address.SetValue(p.Address)
	m.address.CursorEnd()
	m.gateway.SetValue(p.Gateway)
	m.dns.SetValue(strings.Join(p.DNS, ", "))
	m.proposed = cmp.Or(p.Prefix, 24)
	if p.Template {
		m.setFocus(fAddress)
		m.say(note, fmt.Sprintf("Modello %s: completare l'indirizzo (prefisso /%d se omesso), poi [F10].", p.Address, m.proposed))
		return
	}
	m.say(note, "Profilo «"+p.Name+"» nella bozza. [F10] per applicare a «"+m.selName()+"».")
}

func (m *model) fromAdapter() {
	n := m.sel()
	m.loaded, m.edited, m.proposed, m.fresh = -1, false, 24, false
	m.dhcp, m.dnsAuto = n.DHCP, n.DHCP && n.DNSAuto
	addr := n.Address
	if isAPIPA(addr) {
		addr = ""
	}
	m.address.SetValue(addr)
	m.address.CursorEnd()
	m.gateway.SetValue(n.Gateway)
	m.dns.SetValue(strings.Join(n.DNS, ", "))
}

// draft validates the form; on error it also names the field to fix.
func (m *model) draft() (config, focus, error) {
	c := config{DHCP: m.dhcp, DNSAuto: m.dnsAuto}
	var err error
	if !m.dhcp {
		if c.Address, err = parseAddress(m.address.Value(), m.proposed); err != nil {
			return c, fAddress, fmt.Errorf("indirizzo: %w", err)
		}
		if c.Gateway, err = parseGateway(m.gateway.Value(), c.Address); err != nil {
			return c, fGateway, fmt.Errorf("gateway: %w", err)
		}
	}
	if !m.dnsAuto {
		if c.DNS, err = parseDNS(m.dns.Value()); err != nil {
			return c, fDNS, fmt.Errorf("DNS: %w", err)
		}
		if m.dhcp && len(c.DNS) == 0 {
			return c, fDNS, errors.New("DNS: indicare almeno un server o scegliere DNS automatici")
		}
	}
	return c, 0, nil
}

// requestApply applies a valid draft to the destination at once.
func (m *model) requestApply() tea.Cmd {
	if m.sel() == nil {
		m.say(bad, "Scheda «"+m.selName()+"» non presente: scegliere la destinazione con [F2] prima di applicare.")
		return nil
	}
	c, f, err := m.draft()
	if err != nil {
		m.say(bad, "Non applicabile, "+err.Error())
		m.setFocus(f)
		return nil
	}
	return m.start("apply", c)
}

var opNames = map[string][2]string{
	"apply":   {"Applicazione", "non riuscita"},
	"release": {"Rilascio del lease", "non riuscito"},
	"renew":   {"Rinnovo del lease", "non riuscito"},
}

// start runs an operation on the destination; the outcome comes back as appliedMsg.
func (m *model) start(op string, c config) tea.Cmd {
	m.applying = true
	m.say(note, opNames[op][0]+" su «"+m.selName()+"» in corso...")
	id, b := m.selID, m.b
	return func() tea.Msg {
		var err error
		switch op {
		case "release":
			err = b.release(id)
		case "renew":
			err = b.renew(id)
		default:
			err = b.apply(id, c)
		}
		return appliedMsg{id, op, c, err}
	}
}

// dhcpOp releases (after a confirmation: the adapter is left without IPv4) or renews the lease.
func (m *model) dhcpOp(op string) tea.Cmd {
	n := m.sel()
	switch {
	case n == nil:
		m.say(bad, "Scheda «"+m.selName()+"» non presente: scegliere la destinazione con [F2].")
	case !n.DHCP:
		m.say(bad, "DHCP disattivato su «"+n.Name+"»: [F6] e [F10] per passare al DHCP.")
	case n.Status != "Up":
		m.say(bad, "«"+n.Name+"» non ha link: rilascio e rinnovo non sono possibili.")
	case op == "release":
		m.confirmRelease = true
	default:
		return m.start(op, config{})
	}
	return nil
}

// applied rereads Windows and reports what the interface really has now.
func (m *model) applied(msg appliedMsg) {
	m.applying = false
	m.reload()
	name := m.names[msg.id]
	n := m.find(msg.id)
	switch {
	case msg.err != nil:
		m.say(bad, opNames[msg.op][0]+" su «"+name+"» "+opNames[msg.op][1]+": "+msg.err.Error()+". Stato riletto.")
	case n == nil && msg.op != "apply":
		m.say(bad, "Scheda «"+name+"» non più presente.")
	case msg.op == "release":
		m.say(good, "Lease rilasciato su «"+name+"»: nessun IPv4 finché non si rinnova [F8].")
	case msg.op == "renew" && n.leased():
		m.say(good, fmt.Sprintf("Lease rinnovato su «%s»: %s da %s.", name, n.Address, n.DHCPServer))
	case msg.op == "renew":
		m.say(bad, "Rinnovo su «"+name+"» senza lease. Ora: "+n.describe()+".")
	case n == nil:
		m.say(bad, "Scheda «"+name+"» non più presente dopo l'applicazione.")
	case msg.c.DHCP && !n.leased():
		m.awaitLease = msg.id
		m.say(good, "DHCP attivato su «"+name+"»: lease non ancora acquisito. Ora: "+n.describe()+".")
	default:
		m.say(good, "Applicato a «"+name+"». Ora: "+n.describe()+".")
	}
}

func (m *model) askName() {
	if _, f, err := m.draft(); err != nil {
		m.say(bad, "Non salvabile, "+err.Error())
		m.setFocus(f)
		return
	}
	m.naming = true
	m.name.SetValue("")
	if m.loaded >= 0 && !m.profiles[m.loaded].Template {
		m.name.SetValue(m.profiles[m.loaded].Name)
	}
	m.name.CursorEnd()
	m.name.Focus()
}

// newProfile starts an empty manual draft; Ctrl+S then saves it under a name.
func (m *model) newProfile() {
	m.loaded, m.edited, m.fresh, m.proposed = -1, false, true, 24
	m.dhcp, m.dnsAuto = false, false
	for _, t := range []*textinput.Model{&m.address, &m.gateway, &m.dns} {
		t.SetValue("")
	}
	m.setFocus(fAddress)
	m.say(note, "Nuovo profilo: compilare i campi, poi [Ctrl+S] per salvarlo con un nome. Rete non modificata.")
}

// saveProfile stores the draft under a name; a profile with the same name is replaced.
func (m *model) saveProfile() {
	name := strings.TrimSpace(m.name.Value())
	if name == "" {
		m.say(bad, "Indicare un nome per il profilo.")
		return
	}
	c, _, _ := m.draft()
	p := profile{Name: name, DHCP: c.DHCP, DNSAuto: c.DNSAuto, DNS: addrList(c.DNS)}
	if !c.DHCP {
		p.Address = c.Address.String()
		if c.Gateway.IsValid() {
			p.Gateway = c.Gateway.String()
		}
	}
	verb := "salvato"
	if i := slices.IndexFunc(m.profiles, func(q profile) bool { return strings.EqualFold(q.Name, name) }); i >= 0 {
		m.profiles[i], m.loaded, verb = p, i, "aggiornato"
	} else {
		m.profiles, m.loaded = append(m.profiles, p), len(m.profiles)
	}
	m.naming, m.edited, m.fresh = false, false, false
	extra := ""
	if m.preview {
		extra = " (anteprima: solo in memoria)"
	}
	m.say(good, "Profilo «"+name+"» "+verb+extra+". Rete non modificata.")
}

type pick struct {
	id string
	n  *nic
}

// pickItems lists the interfaces; the destination and the preferred one stay listed when absent.
func (m *model) pickItems() []pick {
	var out []pick
	for i := range m.snap.Adapters {
		n := &m.snap.Adapters[i]
		if !n.Virtual || m.showVirtual || n.ID == m.selID {
			out = append(out, pick{n.ID, n})
		}
	}
	for _, id := range []string{m.selID, m.preferred} {
		if id != "" && m.find(id) == nil && !slices.ContainsFunc(out, func(p pick) bool { return p.id == id }) {
			out = append(out, pick{id, nil})
		}
	}
	return out
}

func (m *model) pickerKey(s string) {
	items := m.pickItems()
	if len(items) == 0 {
		m.picker = s != "esc" && s != "f2"
		return
	}
	m.pickCursor = min(m.pickCursor, len(items)-1)
	switch s {
	case "up":
		m.pickCursor = max(0, m.pickCursor-1)
	case "down":
		m.pickCursor = min(len(items)-1, m.pickCursor+1)
	case "enter":
		m.selID, m.picker = items[m.pickCursor].id, false
		m.say(note, "Destinazione per questa sessione: «"+m.selName()+"». Bozza invariata.")
	case "p", "P":
		m.preferred = items[m.pickCursor].id
		extra := ""
		if m.preview {
			extra = " Anteprima: non salvata."
		}
		m.say(note, "«"+m.names[m.preferred]+"» è la scheda predefinita di DaScript; priorità di Windows invariate."+extra)
	case "v", "V":
		m.showVirtual = !m.showVirtual
		m.pickCursor = 0
	case "esc", "f2":
		m.picker = false
	}
}
