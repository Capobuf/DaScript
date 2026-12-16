package main

import (
	"fmt"
	"slices"
	"strings"

	"github.com/charmbracelet/bubbles/textinput"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
	"github.com/muesli/termenv"

	"github.com/Capobuf/DaScript/ui"
)

// Selection, sections, states and buttons are drawn with backgrounds; without colors
// (NO_COLOR) text markers take their place.
var (
	surface = lipgloss.Color("#2B3036")
	raised  = lipgloss.Color("#3A4047")
	fieldBg = lipgloss.Color("#1E2226")
)

func paint(fg, bg lipgloss.Color, bold bool) lipgloss.Style {
	return lipgloss.NewStyle().Foreground(fg).Background(bg).Bold(bold)
}

type looks struct{ sel, idle, primary, off, field, fieldDim, caret, band, bandText lipgloss.Style }

var st looks

// initLooks binds the styles to the renderer of ui.Init.
func initLooks() {
	st = looks{
		sel:      paint(ui.Background, ui.Accent, true),
		idle:     paint(ui.Text, surface, false),
		primary:  paint(ui.Accent, surface, true),
		off:      paint(ui.Secondary, fieldBg, false),
		field:    paint(ui.Text, fieldBg, false),
		fieldDim: paint(ui.Secondary, fieldBg, false),
		caret:    lipgloss.NewStyle().Background(ui.Accent),
		band:     paint(ui.Accent, surface, true),
		bandText: paint(ui.Secondary, surface, false),
	}
}

func plain() bool { return ui.Profile() == termenv.Ascii }

// tone is the meaning of a state: its background color.
type tone int

const (
	calm tone = iota
	fine
	warn
	fail
)

var toneColor = map[tone]lipgloss.Color{calm: surface, fine: ui.Success, warn: ui.Accent, fail: ui.Failure}

// flag draws s on the color of its tone; an alert alternates it with the plain surface.
func (m *model) flag(s string, t tone, alert, strong bool) string {
	switch {
	case plain():
		return s
	case t == calm && strong:
		return paint(ui.Text, surface, true).Render(s)
	case t == calm:
		return paint(ui.Secondary, surface, false).Render(s)
	case alert && !m.blink:
		return paint(toneColor[t], surface, strong).Render(s)
	}
	return paint(ui.Background, toneColor[t], strong).Render(s)
}

// hit is a clickable span of a line; do receives the column clicked within the span.
type hit struct {
	x0, x1 int
	do     func(dx int) tea.Cmd
}

type line struct {
	text string
	hits []hit
	prio int // when rows are short the highest prio goes first; 0 always stays
	gap  int // blank lines that may follow when rows are plenty
}

// zone is a hit placed on the screen by the last render.
type zone struct {
	y, x0, x1 int
	do        func(dx int) tea.Cmd
}

func (l *line) put(s string, do func(int) tea.Cmd) *line {
	if do != nil {
		x := lipgloss.Width(l.text)
		l.hits = append(l.hits, hit{x, x + lipgloss.Width(s), do})
	}
	l.text += s
	return l
}

func (l *line) join(r line) *line {
	x := lipgloss.Width(l.text)
	for _, h := range r.hits {
		l.hits = append(l.hits, hit{h.x0 + x, h.x1 + x, h.do})
	}
	l.text += r.text
	return l
}

func text(s string) line { return line{text: s} }

func spread(l, r line, w int) line {
	l.put(strings.Repeat(" ", max(1, w-lipgloss.Width(l.text)-lipgloss.Width(r.text))), nil)
	return *l.join(r)
}

func padTo(s string, w int) string { return s + strings.Repeat(" ", max(0, w-lipgloss.Width(s))) }

// band is a section title across the pane; extra (already on the band color) goes right.
func band(w int, title, info string, extra line) line {
	var l line
	l.put(st.band.Render(" "+title+" "), nil)
	if info != "" {
		l.put(st.bandText.Render(info+" "), nil)
	}
	rest := w - lipgloss.Width(l.text) - lipgloss.Width(extra.text)
	if rest < 0 {
		extra, rest = line{}, w-lipgloss.Width(l.text)
	}
	l.put(st.bandText.Render(strings.Repeat(" ", max(0, rest))), nil)
	return *l.join(extra)
}

// chip is a button: highlighted when focused, accented when it is the main action.
func chip(label string, focused, primary bool) string {
	switch {
	case plain() && focused:
		return "» " + label + " «"
	case plain():
		return "< " + label + " >"
	case focused:
		return st.sel.Render(" " + label + " ")
	case primary:
		return st.primary.Render(" " + label + " ")
	}
	return st.idle.Render(" " + label + " ")
}

// chipOff is a button that cannot act now; a click still explains why.
func chipOff(label string) string {
	if plain() {
		return "( " + label + " )"
	}
	return st.off.Render(" " + label + " ")
}

// kbd is a key as it appears next to its description: Scheda [F2].
func kbd(key string) string { return ui.S.Accent.Bold(true).Render("[" + key + "]") }

func hint(desc, key string) string { return ui.S.Dim.Render(desc+" ") + kbd(key) }

// space gives the lines one blank between rows when the window is tall enough; when even
// the compact form does not fit, the least important lines are dropped.
func space(ls []line, rows int) ([]line, int) {
	airy := len(ls)
	for _, l := range ls {
		airy += l.gap
	}
	if airy <= rows {
		var out []line
		for _, l := range ls {
			out = append(out, l)
			for range l.gap {
				out = append(out, line{})
			}
		}
		return out, 1
	}
	for p := 4; len(ls) > rows && p > 0; p-- {
		ls = slices.DeleteFunc(ls, func(l line) bool { return l.prio == p })
	}
	return ls[:min(len(ls), rows)], 0
}

// layout returns the content width and the widths of the two panes (lw 0: list hidden).
func (m *model) layout(w int) (cw, lw, rw int) {
	cw = min(180, max(1, w-4))
	if m.collapsed || cw < 70 {
		return cw, 0, cw
	}
	lw = min(56, max(28, cw/3))
	return cw, lw, cw - lw - 3
}

const searchLabel = "Cerca [/] "

const valueColumn = 15 // label cell and change mark before a field

func (m *model) resizeInputs() {
	cw, lw, rw := m.layout(m.width)
	m.search.Width = max(4, lw-len(searchLabel)-2)
	for _, t := range []*textinput.Model{&m.address, &m.gateway, &m.dns} {
		t.Width = max(8, min(32, rw-valueColumn-18))
	}
	m.answer.Width = max(8, min(72, cw-4)) // also file paths
}

func (m *model) View() string {
	if m.width <= 0 || m.height <= 0 {
		return ""
	}
	return strings.Join(m.screen(m.width, m.height), "\n")
}

const footRows = 3 // the same for every footer: the panes do not jump when a question opens

// screen renders exactly h painted lines, centered in the window, and records where
// the clickable spans are.
func (m *model) screen(w, h int) []string {
	cw, lw, rw := m.layout(w)
	x0 := max(0, (w-cw)/2)
	head, foot := m.header(cw), m.footer(cw)
	for len(foot) < footRows {
		foot = append(foot, line{})
	}
	avail := max(0, h-len(head)-len(foot)-1)
	right, g := space(m.right(rw), avail)
	left := m.left(lw, avail, g)
	block := slices.Clone(head)
	for i := range min(avail, max(len(left), len(right))) {
		var l line
		if lw > 0 {
			if i < len(left) {
				l = left[i]
			}
			l.text = padTo(l.text, lw)
			l.put(ui.S.Rule.Render(" │ "), nil)
		}
		if i < len(right) {
			l.join(right[i])
		}
		block = append(block, l)
	}
	block = append(block, text(ui.Rule(cw)))
	block = append(block, foot...)

	m.zones = m.zones[:0]
	top := max(0, (h-len(block))/2)
	out := make([]string, 0, h)
	for range top {
		out = append(out, ui.Paint(""))
	}
	for i, l := range block {
		if !m.modal() || i >= len(block)-len(foot) { // under a question only the question can be clicked
			for _, ht := range l.hits {
				m.zones = append(m.zones, zone{len(out), x0 + ht.x0, x0 + min(ht.x1, cw), ht.do})
			}
		}
		out = append(out, ui.Paint(strings.Repeat(" ", x0)+ansi.Truncate(l.text, cw, "")))
	}
	for len(out) < h {
		out = append(out, ui.Paint(""))
	}
	return out[:min(len(out), h)]
}

func (m *model) press(name string) func(int) tea.Cmd {
	return func(int) tea.Cmd { return m.key(keyMsg(name)) }
}

func linkStatus(n *nic) (string, tone) {
	if n == nil {
		return "SCHEDA ASSENTE", fail
	}
	switch n.Status {
	case "Up":
		return "LINK ATTIVO", fine
	case "Disconnected":
		if n.Wireless {
			return "NON CONNESSA", fail
		}
		return "CAVO SCOLLEGATO", fail
	case "Disabled":
		return "DISABILITATA", warn
	}
	return "STATO SCONOSCIUTO", calm
}

// header: always visible, with the destination of any change.
func (m *model) header(cw int) []line {
	var title, right line
	title.put(ui.S.Accent.Bold(true).Render("IP CONFIG"), nil)
	if m.preview {
		right.put(ui.S.Accent.Bold(true).Render("ANTEPRIMA"), nil)
		if cw >= 100 {
			for _, k := range [][2]string{{"Cavo", "Alt+1"}, {"Scheda USB", "Alt+2"}, {"Errore", "Alt+3"}} {
				right.put("   ", nil).put(hint(k[0], k[1]), m.press(strings.ToLower(k[1])))
			}
		}
		right.put("     ", nil)
	} else if !m.snap.Elevated {
		right.put(m.flag(" SOLA LETTURA ", warn, false, true)+"     ", nil)
	}
	right.put(ui.S.Bold.Render(m.snap.Host), nil)

	n := m.sel()
	status, t := linkStatus(n)
	if n != nil && n.Speed != "" && n.Status == "Up" {
		status += " · " + n.Speed
	}
	badge := m.flag(" "+status+" ", t, t == fail, true)
	tag := ""
	if m.selID == m.preferred {
		tag = ui.S.Accent.Render("   [predefinita]")
	}
	label := m.selName()
	if n != nil {
		label += " · " + n.Description
	}
	room := max(4, cw-lipgloss.Width(badge)-lipgloss.Width(tag)-20)
	var adapter, mac line
	adapter.put(hint("Scheda", "F2")+"  ", m.press("f2")).
		put(chip(ui.Truncate(label, room), false, true), m.press("f2")).
		put(tag, nil)
	if n != nil { // under the name, where the chip text starts
		mac.put(strings.Repeat(" ", lipgloss.Width(hint("Scheda", "F2"))+3)+ui.S.Dim.Render("MAC ")+ui.S.Text.Render(n.MAC), nil)
	}
	return []line{spread(title, right, cw), {}, spread(adapter, text(badge), cw), mac, text(ui.Rule(cw))}
}

// fieldView draws a text input as a box of constant width.
func fieldView(t *textinput.Model) string {
	w := t.Width + 1
	if t.Value() != "" {
		v := t.View()
		return st.field.Render(" ") + v + st.field.Render(strings.Repeat(" ", max(0, w-lipgloss.Width(v))))
	}
	caret := ""
	if t.Focused() {
		caret, w = st.caret.Render(" "), w-1
	}
	return st.field.Render(" ") + caret + st.fieldDim.Render(padTo(ui.Truncate(t.Placeholder, w), w))
}

// clickField focuses a field and puts the cursor where it was clicked.
func (m *model) clickField(f focus) func(int) tea.Cmd {
	return func(dx int) tea.Cmd {
		m.setFocus(f)
		if t := m.input(f); t != nil {
			// shortcut: ignores the scroll of a value longer than the box, fine for IPv4 values.
			t.SetCursor(dx - 1) // the box starts with a blank
		}
		return nil
	}
}

// barRow is a list row; the selection is a colored bar.
func barRow(w int, selected, focused bool, left, right string, do func(int) tea.Cmd) line {
	room := w - 3 - lipgloss.Width(right)
	if right == "" || room < 8 {
		right, room = "", w-2
	}
	left = ui.Truncate(left, room)
	gap := strings.Repeat(" ", max(1, w-2-lipgloss.Width(left)-lipgloss.Width(right)))
	var l line
	switch {
	case selected && plain():
		l.put("»"+left+gap+right+" ", do)
	case selected && focused:
		l.put(st.sel.Render(" "+left+gap+right+" "), do)
	case selected:
		l.put(st.idle.Render(" "+left+gap+right+" "), do)
	default:
		l.put(" "+ui.S.Text.Render(left)+gap+ui.S.Dim.Render(right)+" ", do)
	}
	return l
}

func (m *model) left(lw, rows, g int) []line {
	if lw == 0 {
		return nil
	}
	if m.picker {
		return m.pickerView(lw, rows, g)
	}
	items := m.items()
	cur := min(m.cursor, len(items)-1)
	find := hint("Cerca", "/") + " "
	if m.focus == fSearch {
		find = ui.S.Accent.Bold(true).Render(searchLabel)
	}
	label := "+ Nuovo"
	if lw >= 40 {
		label += " [Ctrl+N]"
	}
	var add, search line
	if plain() {
		add.put("[ "+label+" ]", func(int) tea.Cmd { m.newProfile(); return nil })
	} else {
		add.put(paint(ui.Accent, raised, true).Render(" "+label+" "), func(int) tea.Cmd { m.newProfile(); return nil })
	}
	search.put(find, m.clickField(fSearch)).put(fieldView(&m.search), m.clickField(fSearch))
	lines := []line{band(lw, "PROFILI", fmt.Sprintf("%d/%d", len(items), len(m.profiles)), add), search, {}}
	if len(items) == 0 {
		return append(lines, text(ui.S.Dim.Render(" nessun risultato")))
	}
	visible := max(1, (rows-len(lines)+g)/(1+g))
	start := max(0, cur-visible+1)
	for i := start; i < min(len(items), start+visible); i++ {
		p := m.profiles[items[i]]
		mark := "  "
		if items[i] == m.loaded {
			mark = "■ "
		}
		detail := p.Address
		switch {
		case p.Template:
			detail = fmt.Sprintf("modello /%d", p.Prefix)
		case p.DHCP:
			detail = ""
		}
		if i > start && g > 0 {
			lines = append(lines, line{})
		}
		lines = append(lines, barRow(lw, i == cur, m.focus == fList || m.focus == fSearch, mark+p.Name, detail, func(int) tea.Cmd {
			m.setFocus(fList)
			m.cursor = i
			m.load(items[i])
			return nil
		}))
	}
	return lines
}

func (m *model) pickerView(lw, rows, g int) []line {
	items := m.pickItems()
	lines := []line{band(lw, "SCHEDE", "■ destinazione", line{}), {}}
	short := map[string]string{"Up": "link", "Disconnected": "scollegata", "Disabled": "disabilitata"}
	for i, it := range items {
		if len(lines)+1+g >= rows {
			break
		}
		mark := "  "
		if it.id == m.selID {
			mark = "■ "
		}
		state := "assente"
		if it.n != nil {
			state = short[it.n.Status]
			if state == "" {
				state = "sconosciuto"
			}
		}
		if it.id == m.preferred {
			state += " · pred."
		}
		label := m.names[it.id]
		if label == "" {
			label = it.id
		}
		if i > 0 && g > 0 {
			lines = append(lines, line{})
		}
		lines = append(lines, barRow(lw, i == m.pickCursor, true, mark+label, state, func(int) tea.Cmd {
			m.pickCursor = i
			m.pickerKey("enter")
			return nil
		}))
	}
	virtual := "nascoste"
	if m.showVirtual {
		virtual = "visibili"
	}
	var v line
	v.put(" "+hint("Schede virtuali: "+virtual, "V"), m.press("v"))
	return append(lines, line{}, v)
}

func normalizedDNS(s string) string {
	dns, err := parseDNS(s)
	if err != nil {
		return s
	}
	return strings.Join(addrList(dns), ", ")
}

type tile struct {
	label, value string
	t            tone
	alert        bool
}

// tiles sum up the adapter: address, gateway, DHCP; red ones with a problem blink.
func tiles(n *nic) []tile {
	waited := ""
	if !n.WaitingSince.IsZero() {
		waited = fmt.Sprintf(" · %d s", int(clock().Sub(n.WaitingSince).Seconds()))
	}
	up := n.Status == "Up"
	ip := tile{"IPv4", "nessuno", fail, false}
	switch {
	case isAPIPA(n.Address):
		ip = tile{"IPv4 · APIPA", n.Address, fail, true}
	case n.Address != "" && n.DHCP:
		ip = tile{"IPv4 · DA DHCP", n.Address, fine, false}
	case n.Address != "":
		ip = tile{"IPv4 · MANUALE", n.Address, fine, false}
	case up && n.DHCP && !n.WaitingSince.IsZero():
		ip = tile{"IPv4", "in attesa" + waited, warn, false}
	case up && n.DHCP:
		ip.t = warn
	}
	gw := tile{"GATEWAY", "nessuno", calm, false}
	if n.Gateway != "" {
		gw = tile{"GATEWAY", n.Gateway, fine, false}
	}
	d := tile{"DHCP", "disattivato", calm, false}
	switch {
	case !n.DHCP:
	case !up:
		d.value = "senza link"
	case n.leased():
		d = tile{"DHCP · LEASE", "fino " + n.LeaseExpires.Local().Format("02/01 15:04"), fine, false}
	case isAPIPA(n.Address):
		d = tile{"DHCP", "nessun lease" + waited, warn, false}
	case n.WaitingSince.IsZero():
		d = tile{"DHCP", "nessuna richiesta", warn, false}
	default:
		d = tile{"DHCP", "in attesa" + waited, warn, false}
	}
	return []tile{ip, gw, d}
}

// tileLines lays the tiles side by side (label, value) or, when narrow, one per line.
func (m *model) tileLines(rw int, ts []tile) []line {
	if rw < 60 {
		var out []line
		for _, t := range ts {
			out = append(out, text(" "+m.flag(padTo(ui.Truncate(" "+t.label+"  "+t.value, rw-2), rw-1), t.t, t.alert, true)))
		}
		return out
	}
	tw := (rw - 1 - 2*(len(ts)-1)) / len(ts)
	a, b := text(" "), text(" ")
	for i, t := range ts {
		if i > 0 {
			a.put("  ", nil)
			b.put("  ", nil)
		}
		a.put(m.flag(padTo(" "+ui.Truncate(t.label, tw-2), tw), t.t, t.alert, false), nil)
		b.put(m.flag(padTo(" "+ui.Truncate(t.value, tw-2), tw), t.t, t.alert, true), nil)
	}
	return []line{a, b}
}

func (m *model) right(rw int) []line {
	n := m.sel()
	var ls []line
	add := func(l line, prio, gap int) {
		l.prio, l.gap = prio, gap
		ls = append(ls, l)
	}
	heading := func(title string, prio int, extra line) { add(band(rw, title, "", extra), prio, 1) }
	field := func(prio int, label, value string) {
		add(text(" "+ui.S.Dim.Render(fmt.Sprintf("%-11s", label))+ui.S.Text.Render(ui.Truncate(value, max(0, rw-12)))), prio, 0)
	}
	spacer := func() { add(line{}, 4, 1) }

	live := text(st.bandText.Render("aggiornato " + m.readAt.Format("15:04:05") + " "))
	if m.readErr != nil {
		live = text(paint(ui.Failure, surface, true).Render("lettura non riuscita "))
	}
	heading("STATO", 0, live)
	if n == nil {
		add(text(" "+ui.S.Error.Render(ui.Truncate("Scheda «"+m.selName()+"» non presente.", rw-1))), 0, 0)
		add(text(" "+ui.S.Text.Render(ui.Truncate("Collegarla oppure scegliere la destinazione con [F2].", rw-1))), 0, 0)
	} else {
		for _, l := range m.tileLines(rw, tiles(n)) {
			add(l, 0, 0)
		}
		ls[len(ls)-1].gap = 1
		dnsMode := " · manuali"
		if n.DNSAuto {
			dnsMode = " · automatici"
		}
		field(2, "DNS", orNone(strings.Join(n.DNS, ", "))+dnsMode)
		if n.leased() {
			field(3, "Lease", "server "+n.DHCPServer+" · ottenuto "+n.LeaseObtained.Local().Format("02/01 15:04"))
		}
		if len(n.Extra) > 0 {
			field(2, "Altri", strings.Join(n.Extra, " · "))
		}
		if len(n.Remote) > 0 {
			add(text(" "+ui.S.Accent.Render(ui.Truncate("Sessione remota su questa scheda: "+strings.Join(n.Remote, ", "), rw-1))), 1, 0)
		}
		ls[len(ls)-1].gap = 1
		toggle := "Disabilita scheda [F9]"
		if n.Status == "Disabled" {
			toggle = "Abilita scheda [F9]"
		}
		b := text(" ")
		for i, l := range []string{"Rilascia lease [F7]", "Rinnova lease [F8]", toggle} {
			c := chipOff(l)
			if n.DHCP && n.Status == "Up" || i == 2 {
				c = chip(l, false, false)
			}
			if lipgloss.Width(b.text+c) > rw && b.text != " " {
				add(b, 2, 0)
				b = text(" ")
			}
			b.put(c, m.press([]string{"f7", "f8", "f9"}[i])).put("  ", nil)
		}
		add(b, 2, 0)
	}
	spacer()

	c, _, err := m.draft()
	chMode := n != nil && m.dhcp != n.DHCP
	p, aerr := parseAddress(m.address.Value(), m.proposed)
	chAddr := n != nil && !m.dhcp && (aerr != nil || p.String() != n.Address)
	chGw := n != nil && !m.dhcp && strings.TrimSpace(m.gateway.Value()) != n.Gateway
	chDNSMode := n != nil && m.dnsAuto != n.DNSAuto
	chDNS := n != nil && !m.dnsAuto && normalizedDNS(m.dns.Value()) != strings.Join(n.DNS, ", ")
	pending := chMode || chAddr || chGw || chDNSMode || chDNS
	status := st.bandText.Render("uguale alla scheda ")
	switch {
	case n == nil:
		status = paint(ui.Failure, surface, true).Render("scheda assente ")
	case pending:
		status = paint(ui.Accent, surface, true).Render("* modifiche non applicate ")
	}
	heading("CONFIGURAZIONE DA APPLICARE", 0, text(status))

	row := func(f focus, label string, enabled, changed bool, value line) {
		var l line
		cell := fmt.Sprintf(" %-11s", label)
		var do func(int) tea.Cmd
		if enabled {
			do = func(int) tea.Cmd { m.setFocus(f); return nil }
		}
		switch {
		case m.focus != f || m.picker:
			l.put(ui.S.Dim.Render(cell), do)
		case plain():
			l.put("»"+cell[1:], do)
		default:
			l.put(st.sel.Render(cell), do)
		}
		mark := "   "
		if changed {
			mark = ui.S.Accent.Bold(true).Render(" * ")
		}
		l.put(mark, nil).join(value)
		add(l, 0, 1)
	}
	option := func(on bool, label string) string {
		if on {
			return st.primary.Render(" [x] " + label + " ")
		}
		return ui.S.Dim.Render(" [ ] " + label + " ")
	}
	toggle := func(f focus, leftOn bool, a, b string) line {
		var v line
		v.put(option(leftOn, a), func(int) tea.Cmd { m.setFocus(f); m.setOption(f, true); return nil })
		v.put("  ", nil)
		v.put(option(!leftOn, b), func(int) tea.Cmd { m.setFocus(f); m.setOption(f, false); return nil })
		return v
	}
	box := func(f focus, t *textinput.Model, hint string) line {
		var v line
		v.put(fieldView(t), m.clickField(f)).put(ui.S.Dim.Render(hint), nil)
		return v
	}
	fromDHCP := text(ui.S.Dim.Render(" da DHCP"))

	loaded := ui.S.Dim.Render(" valori della scheda o inseriti")
	switch {
	case m.fresh:
		loaded = ui.S.Accent.Render(" + nuovo profilo") + ui.S.Dim.Render(" · salvarlo con ") + kbd("Ctrl+S")
	case m.loaded >= 0:
		loaded = ui.S.Accent.Render(" ■ ") + ui.S.Text.Render(ui.Truncate(m.profiles[m.loaded].Name, max(0, rw-32)))
		if m.edited {
			loaded += ui.S.Dim.Render(" · modificato")
		}
	}
	add(text(ui.S.Dim.Render(fmt.Sprintf(" %-11s", "Profilo"))+"   "+loaded), 2, 1)
	row(fMode, "IPv4", true, chMode, toggle(fMode, m.dhcp, "DHCP", "Manuale"))
	if m.dhcp {
		row(fAddress, "Indirizzo", false, false, fromDHCP)
		row(fGateway, "Gateway", false, false, fromDHCP)
	} else {
		hint := ""
		if !strings.Contains(m.address.Value(), "/") {
			hint = fmt.Sprintf("  /%d se omesso", m.proposed)
		}
		row(fAddress, "Indirizzo", true, chAddr, box(fAddress, &m.address, hint))
		row(fGateway, "Gateway", true, chGw, box(fGateway, &m.gateway, ""))
	}
	row(fDNSMode, "DNS", true, chDNSMode, toggle(fDNSMode, m.dnsAuto, "Automatici", "Manuali"))
	if m.dnsAuto {
		row(fDNS, "Server DNS", false, false, fromDHCP)
	} else {
		row(fDNS, "Server DNS", true, chDNS, box(fDNS, &m.dns, ""))
	}
	switch {
	case err != nil:
		add(text(" "+ui.S.Error.Render(ui.Truncate("Da correggere · "+err.Error(), rw-1))), 0, 0)
	case c.DHCP:
		add(text(" "+ui.S.OK.Render("Valida")), 0, 0)
	default:
		add(text(" "+ui.S.OK.Render("Valida")+ui.S.Dim.Render(ui.Truncate(" · maschera "+mask(c.Address.Bits())+" · rete "+c.Address.Masked().String(), rw-8))), 0, 0)
	}
	spacer()
	heading("AZIONI", 3, line{})
	labels := []string{"Applica a «" + m.selName() + "» [F10]", "Salva profilo [Ctrl+S]", actions[2]}
	b := text(" ")
	for i, lbl := range labels {
		c := chip(lbl, m.focus == fActions && m.action == i && !m.picker, i == 0 && pending && err == nil)
		if lipgloss.Width(b.text+c) > rw && b.text != " " {
			add(b, 0, 1)
			b = text(" ")
		}
		b.put(c, func(int) tea.Cmd { m.setFocus(fActions); m.action = i; return m.runAction() }).put("  ", nil)
	}
	add(b, 0, 0)
	return ls
}

// keys is the line of the keys valid for the active field, as description and key pairs;
// the longest prefix that fits.
func (m *model) keys(cw int, pairs ...string) line {
	for n := len(pairs); n >= 2; n -= 2 {
		var l line
		for i := 0; i+1 < n; i += 2 {
			if i > 0 {
				l.put("   ", nil)
			}
			if pairs[i+1] == "" {
				l.put(ui.S.Dim.Render(pairs[i]), nil)
			} else {
				l.put(hint(pairs[i], pairs[i+1]), m.keyHint(pairs[i+1]))
			}
		}
		if lipgloss.Width(l.text) <= cw || n == 2 {
			return l
		}
	}
	return line{}
}

// fkeys is the bar of function keys, always the same and clickable.
func (m *model) fkeys(cw int) line {
	// F9 (enable/disable) stays a button of the status: it cuts the connection, and the bar keeps Applica on 120 columns.
	pairs := [][2]string{{"Scheda", "F2"}, {"Elenco", "F3"}, {"Aggiorna", "F5"}, {"DHCP", "F6"}, {"Rilascia", "F7"}, {"Rinnova", "F8"}, {"Applica", "F10"}}
	var l line
	for i, p := range pairs {
		s := p[0] + " [" + p[1] + "]"
		if !plain() {
			s = st.idle.Render(" "+p[0]+" ") + paint(ui.Accent, surface, true).Render("["+p[1]+"] ")
		}
		if lipgloss.Width(l.text)+1+lipgloss.Width(s) > cw {
			break
		}
		if i > 0 {
			l.put(" ", nil)
		}
		l.put(s, m.press(strings.ToLower(p[1])))
	}
	return l
}

// keyHint makes a key of the footer clickable when it is a single key.
func (m *model) keyHint(key string) func(int) tea.Cmd {
	name := map[string]string{"Invio": "enter", "Spazio": "space", "Canc": "delete"}[key]
	if name == "" {
		name = strings.ToLower(key)
	}
	if _, ok := keyTypes[name]; ok || name == "/" || name == "p" || name == "v" {
		return m.press(name)
	}
	return nil
}

// question is the first footer line while a confirmation is open: amber, with its buttons.
func (m *model) question(cw int, q string, yes, yesKey string) line {
	var b line
	if plain() {
		b.put("< "+yes+" >", m.press(yesKey)).put("  ", nil).put("< Annulla [Esc] >", m.press("esc"))
	} else {
		b.put(paint(ui.Accent, ui.Background, true).Render(" "+yes+" "), m.press(yesKey)).
			put(st.sel.Render("  "), nil).
			put(paint(ui.Text, surface, false).Render(" Annulla [Esc] "), m.press("esc"))
	}
	b.put(st.sel.Render(" "), nil)
	l := text(st.sel.Render(" " + ui.Truncate(q, max(4, cw-lipgloss.Width(b.text)-3)) + " "))
	l.put(st.sel.Render(strings.Repeat(" ", max(1, cw-lipgloss.Width(l.text)-lipgloss.Width(b.text)))), nil)
	return *l.join(b)
}

// footer: the last outcome (or the pending question), the keys of the active field, the function keys.
func (m *model) footer(cw int) []line {
	if q := m.q; q != nil {
		out := []line{m.question(cw, q.text, q.yes, q.key)}
		if q.input {
			return append(out, text(" "+fieldView(&m.answer)))
		}
		for _, l := range q.info {
			label := ui.S.Dim.Render(fmt.Sprintf(" %-8s", l[0]))
			style := ui.S.Bold
			if l[0] == "Rischio" || l[0] == "Rimuove" {
				style = ui.S.Accent.Bold(true)
			}
			out = append(out, text(label+style.Render(ui.Truncate(l[1], max(0, cw-10)))))
		}
		return out
	}
	msg, lv := m.result, m.resultLevel
	if m.readErr != nil {
		msg, lv = "Lettura delle schede non riuscita: "+m.readErr.Error(), bad
	}
	var outcome line
	if !m.resultAt.IsZero() {
		outcome.put(ui.S.Dim.Render(m.resultAt.Format("15:04:05")+"  "), nil)
	}
	switch lv {
	case good:
		outcome.put(m.flag(" OK ", fine, false, true)+" ", nil)
	case bad:
		outcome.put(m.flag(" ERRORE ", fail, false, true)+" ", nil)
	}
	style := map[level]lipgloss.Style{info: ui.S.Dim, note: ui.S.Accent, good: ui.S.OK, bad: ui.S.Error}[lv]
	outcome.put(style.Render(ui.Truncate(msg, max(0, cw-lipgloss.Width(outcome.text)))), nil)
	var k line
	switch {
	case m.applying:
		k = text(ui.S.Dim.Render("Attendere l'esito..."))
	case m.picker:
		k = m.keys(cw, "Scheda", "↑↓", "Usa per la sessione", "Invio", "Predefinita", "P", "Virtuali", "V", "Chiudi", "Esc")
	case m.focus == fList:
		k = m.keys(cw, "Profilo", "↑↓", "Carica", "Invio", "Modulo", "→", "Cerca", "/", "Nuovo", "Ctrl+N", "Salva", "Ctrl+S",
			"Rinomina", "Ctrl+R", "Elimina", "Canc", "Importa", "Ctrl+O", "Esporta", "Ctrl+X", "Esci", "Ctrl+C")
	case m.focus == fSearch:
		k = m.keys(cw, "Digitare per filtrare", "", "Profilo", "↑↓", "Carica", "Invio", "Svuota", "Esc", "Modulo", "Tab")
	case m.focus == fMode || m.focus == fDNSMode:
		k = m.keys(cw, "Scegli", "←→ Spazio", "Campo", "↑↓ Tab", "Salva", "Ctrl+S", "Nuovo", "Ctrl+N", "Elenco", "Esc")
	case m.focus == fActions:
		k = m.keys(cw, "Azione", "←→", "Esegui", "Invio", "Campo", "↑↓ Tab", "Elenco", "Esc")
	default:
		k = m.keys(cw, "Campo", "↑↓ Tab", "Salva", "Ctrl+S", "Nuovo", "Ctrl+N", "Elenco", "Esc")
	}
	// The build version closes the function-key bar; appended text leaves the click spans in place.
	fk := m.fkeys(cw - ui.VersionWidth())
	fk.text = ui.WithVersion(fk.text, cw)
	return []line{outcome, k, fk}
}
