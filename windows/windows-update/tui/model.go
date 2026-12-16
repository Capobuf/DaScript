package main

import (
	"errors"
	"fmt"
	"io/fs"
	"slices"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"

	"github.com/Capobuf/DaScript/ui"
)

// backend connects the screen to the worker, or to the preview simulation.
type backend struct {
	load  func() (*wuState, error)
	stop  func() (string, error)
	save  func([]string) error // the operator's category choice
	claim func() error         // optional: register this as the run's monitor
}

const tickEvery = 200 * time.Millisecond

// Short notes next to a category; firmware inside ordinary driver packages cannot be told apart.
var categoryNote = map[string]string{
	"Drivers":   "può includere firmware",
	"Firmware":  "solo pacchetti firmware dedicati",
	"Windows11": "cambio di versione di Windows",
}

var phaseLabel = map[string]string{
	"Queued": "AVVIO", "Scan": "SCANSIONE", "Verify": "VERIFICA", "Download": "DOWNLOAD",
	"Install": "INSTALLAZIONE", "Restart": "RIAVVIO", "Resume": "RIPRESA", "Retry": "IN ATTESA",
	"Cancelling": "ANNULLAMENTO", "OperationStillRunning": "ERRORE",
}

type tickMsg time.Time

type stopMsg struct {
	text string
	err  error
}

type savedMsg struct{ err error }

type model struct {
	b             backend
	pollTicks     int
	width, height int
	tick          int

	st      *wuState
	readErr error
	claimed bool
	busy    bool // another monitor is open for this run
	done    bool // terminal state: the TUI ends and leaves the final screen

	// Every event seen, also those the worker has already dropped from its bounded list.
	events  []wuEvent
	lastSeq int
	scroll  int // activity lines back from the newest; 0 follows new events

	list          ui.Checklist
	wanted        map[string]bool
	saving, dirty bool
	saveErr       error

	confirm, stopping, stopSent bool
	notice                      string
	flash                       string
	flashUntil                  int
}

func newModel(b backend, preview bool) *model {
	m := &model{b: b, pollTicks: 5} // state read every second
	if preview {
		m.pollTicks = 2
	}
	return m
}

func tick() tea.Cmd {
	return tea.Tick(tickEvery, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m *model) Init() tea.Cmd { return tick() }

func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
	case tickMsg:
		m.tick++
		if (m.tick-1)%m.pollTicks != 0 {
			return m, tick()
		}
		if m.poll() {
			return m, tea.Quit
		}
		return m, tea.Batch(tick(), m.flush())
	case stopMsg:
		m.stopping = false
		if msg.err != nil {
			m.notice = "Arresto non riuscito: " + msg.err.Error()
		} else {
			m.stopSent, m.notice = true, msg.text
		}
	case savedMsg:
		m.saving, m.saveErr = false, msg.err
		if msg.err != nil {
			m.dirty = true // written again at the next state read
			return m, nil
		}
		return m, m.flush()
	case tea.KeyMsg:
		return m, m.key(msg.String())
	}
	return m, nil
}

// poll reads the worker state; it reports true when the TUI should end.
func (m *model) poll() bool {
	st, err := m.b.load()
	if errors.Is(err, fs.ErrNotExist) {
		m.st = nil // removed by the worker: nothing reliable left to show
		return true
	}
	if err != nil {
		m.readErr = err // transient while the worker replaces the file; keep the last state
		return false
	}
	m.st, m.readErr = st, nil
	for _, e := range st.Events {
		if e.Seq > m.lastSeq {
			m.events, m.lastSeq = append(m.events, e), e.Seq
			if m.scroll > 0 {
				m.scroll++ // keep the lines being read in place
			}
		}
	}
	m.done = terminalStates[st.Status]
	m.syncList()
	if !m.done && !m.claimed && m.b.claim != nil {
		m.claimed = true
		if err := m.b.claim(); err != nil {
			m.busy = errors.Is(err, errMonitorBusy)
			m.notice = "Monitor non registrato presso il worker: " + err.Error()
			return m.busy
		}
	}
	return m.done
}

// syncList shows the operator's choice; a choice the worker has not applied yet is pending.
func (m *model) syncList() {
	st := m.st
	if m.wanted == nil {
		m.wanted = map[string]bool{}
		for _, k := range st.Categories {
			m.wanted[k] = true
		}
	}
	items := make([]ui.Item, len(st.AvailableCategories))
	for i, c := range st.AvailableCategories {
		active := slices.Contains(st.Categories, c.Key)
		it := ui.Item{Key: c.Key, Label: c.Label, Checked: m.wanted[c.Key], Note: categoryNote[c.Key], Alert: c.Key == "Windows11"}
		if m.done {
			it.Checked = active
		} else if m.wanted[c.Key] != active {
			it.Note, it.Alert = "in attesa", true
		}
		items[i] = it
	}
	m.list.Items = items
	m.list.Cursor = min(m.list.Cursor, max(0, len(items)-1))
}

func (m *model) key(k string) tea.Cmd {
	if m.confirm {
		m.confirm = false
		if k == "s" || k == "S" {
			m.stopping, m.notice = true, "Richiesta di arresto in corso..."
			stop := m.b.stop
			return func() tea.Msg { text, err := stop(); return stopMsg{text, err} }
		}
		m.say("Arresto annullato.")
		return nil
	}
	switch k {
	case "up":
		if len(m.list.Items) > 0 {
			m.list.Up()
		}
	case "down":
		if len(m.list.Items) > 0 {
			m.list.Down()
		}
	case " ":
		return m.toggle()
	case "pgup":
		m.scroll = min(m.scroll+m.page(), max(0, len(m.events)-1))
	case "pgdown":
		m.scroll = max(0, m.scroll-m.page())
	case "home":
		m.scroll = max(0, len(m.events)-1)
	case "end":
		m.scroll = 0
	case "s", "S":
		switch {
		case m.st == nil || m.done:
		case m.stopping || m.stopSent || m.st.StopRequested:
			m.say("Arresto già richiesto.")
		default:
			m.confirm = true
		}
	case "esc", "ctrl+c", "q", "Q":
		m.say("Il monitor resta aperto fino al termine. Per interrompere usare S.")
	}
	return nil
}

func (m *model) page() int { return max(1, m.height/4) }

func (m *model) say(s string) { m.flash, m.flashUntil = s, m.tick+20 }

func (m *model) toggle() tea.Cmd {
	if m.done || len(m.list.Items) == 0 {
		return nil
	}
	key := m.list.Items[m.list.Cursor].Key
	m.wanted[key] = !m.wanted[key]
	m.dirty = true
	m.syncList()
	return m.flush()
}

// flush writes the latest choice; one write at a time, so quick toggles coalesce.
func (m *model) flush() tea.Cmd {
	if m.saving || !m.dirty || m.done || m.st == nil {
		return nil
	}
	keys := []string{}
	for _, c := range m.st.AvailableCategories {
		if m.wanted[c.Key] {
			keys = append(keys, c.Key)
		}
	}
	m.saving, m.dirty = true, false
	save := m.b.save
	return func() tea.Msg { return savedMsg{save(keys)} }
}

func (m *model) View() string {
	if m.width <= 0 || m.height <= 0 {
		return ""
	}
	return strings.Join(m.screen(m.width, m.height), "\n")
}

// frame returns the content width and the margin that centers it in w cells.
func frame(w int) (int, string) {
	cw := min(116, max(1, w-4))
	return cw, strings.Repeat(" ", max(0, (w-cw)/2))
}

func center(s string, w int) string {
	return strings.Repeat(" ", max(0, (w-lipgloss.Width(s))/2)) + s
}

// screen renders exactly h painted lines of w cells. Header, status, counters and footer
// stay in place; the activity list takes the remaining rows.
func (m *model) screen(w, h int) []string {
	cw, pad := frame(w)
	var body []string
	add := func(lines ...string) {
		for _, l := range lines {
			body = append(body, ui.Paint(pad+l))
		}
	}
	footer := ui.Paint(pad + m.footer(cw))
	if m.st == nil {
		add("", "", center(ui.S.Dim.Render("Lettura dello stato dell'esecuzione..."), cw))
		if m.readErr != nil {
			add(center(ui.S.Accent.Render(ui.Truncate(m.readErr.Error(), cw)), cw))
		}
		return fill(body, footer, w, h)
	}
	head := m.header(cw)
	avail := h - len(head) - 13 // rows left once the fixed lines are placed
	gaps := min(5, max(0, avail-6))
	gap := func(priority int) {
		if gaps >= priority {
			add("")
		}
	}
	label, style := m.status()
	text := ui.Spaced(label)
	if lipgloss.Width(text) > cw {
		text = label
	}
	primary, secondary := m.detail(cw)
	bar, info := m.progress(cw, style)
	nums, names := m.counters(cw)

	gap(4)
	add(head...)
	add(m.noticeLine(cw))
	gap(1)
	add(center(style.Bold(true).Render(text), cw))
	gap(2)
	add(primary, secondary)
	gap(3)
	add(bar, info)
	gap(5)
	add(ui.Rule(cw), nums, names, ui.Rule(cw))
	add(m.activity(cw, max(0, avail-gaps))...)
	add(ui.Rule(cw))
	return fill(body, footer, w, h)
}

// fill returns exactly h lines: the body, cut or padded, then the footer.
func fill(body []string, footer string, w, h int) []string {
	body = body[:min(len(body), max(0, h-1))]
	for len(body) < h-1 {
		body = append(body, ui.Paint(""))
	}
	return append(body, footer)
}

// header: categories on the left, the machine on the right.
func (m *model) header(cw int) []string {
	mc := m.st.Machine
	value := func(v string) string {
		if v == "" {
			return "n/d"
		}
		return v
	}
	right := [][2]string{
		{"", value(mc.Host)},
		{"IPv4 ", value(mc.IPv4)},
		{"MAC ", value(mc.MAC)},
		{"", value(mc.Edition)},
		{"", value(mc.Release) + " · build " + value(mc.Build)},
	}
	rw := 0
	for _, r := range right {
		rw = max(rw, lipgloss.Width(r[0]+r[1]))
	}
	rw = min(rw, max(12, cw/2-2), max(0, cw-10)) // the checklist needs 8 cells
	lw := max(0, cw-rw-2)
	left := m.list.View(lw, !m.done)
	var lines []string
	for i := 0; i < max(len(left), len(right)); i++ {
		l, r := "", ""
		if i < len(left) {
			l = left[i]
		}
		if i < len(right) {
			style := ui.S.Text
			if i == 0 {
				style = ui.S.Bold
			}
			r = ui.S.Dim.Render(right[i][0]) + style.Render(ui.Truncate(right[i][1], rw-lipgloss.Width(right[i][0])))
		}
		lines = append(lines, l+strings.Repeat(" ", max(0, cw-lipgloss.Width(l)-lipgloss.Width(r)))+r)
	}
	return lines
}

func (m *model) noticeLine(cw int) string {
	text, style := "", ui.S.Accent
	switch {
	case m.done:
	case m.readErr != nil:
		text = "Lettura dello stato non riuscita, nuovo tentativo: " + m.readErr.Error()
	case m.saveErr != nil:
		text, style = "Scelta delle categorie non salvata, nuovo tentativo: "+m.saveErr.Error(), ui.S.Error
	case m.notice != "":
		text = m.notice
	default:
		text = "Riavvii automatici: le applicazioni aperte possono essere chiuse senza preavviso."
	}
	return style.Render(ui.Truncate(text, cw))
}

func (m *model) status() (string, lipgloss.Style) {
	st := m.st
	switch st.Status {
	case "Completed":
		return "COMPLETATO", ui.S.OK
	case "CompletedWithExclusions":
		return "COMPLETATO CON ESCLUSIONI", ui.S.Accent
	case "CompletedWithErrors":
		return "COMPLETATO CON ERRORI", ui.S.Error
	case "Stopped":
		return "INTERROTTO", ui.S.Accent
	case "Blocked":
		return "ERRORE", ui.S.Error
	}
	if st.StopRequested || m.stopSent {
		return "ARRESTO IN CORSO", ui.S.Accent
	}
	if st.Phase == "Scan" && st.EmptyScans > 0 {
		return "VERIFICA", ui.S.Accent
	}
	if l, ok := phaseLabel[st.Phase]; ok {
		if st.Phase == "OperationStillRunning" {
			return l, ui.S.Error
		}
		return l, ui.S.Accent
	}
	return strings.ToUpper(st.Phase), ui.S.Accent
}

// detail is the two lines under the status: the current update, or the worker's message.
func (m *model) detail(cw int) (string, string) {
	if p := m.st.Progress; p != nil && !m.done {
		title := strings.TrimSuffix(p.Title, " ("+p.KB+")")
		pos := fmt.Sprintf("Aggiornamento %d di %d", p.Index, p.Count)
		if p.KB != "" {
			pos = p.KB + " · " + pos
		}
		return center(ui.S.Bold.Render(ui.Truncate(title, cw)), cw), center(ui.S.Dim.Render(ui.Truncate(pos, cw)), cw)
	}
	lines := append(wrap(m.st.Message, cw, 2), "", "")
	return center(ui.S.Text.Render(lines[0]), cw), center(ui.S.Text.Render(lines[1]), cw)
}

// progress: the bar with WUA's real percentage, or a sliding segment when there is none;
// below it, what the bar measures and the elapsed time.
func (m *model) progress(cw int, style lipgloss.Style) (string, string) {
	st := m.st
	barW := max(1, cw-6)
	bar, caption := "", ""
	switch p := st.Progress; {
	case m.done:
		percent := 0.0
		if strings.HasPrefix(st.Status, "Completed") {
			percent = 100
		}
		bar = ui.Bar(percent, barW, style)
	case p != nil && p.Percent != nil:
		bar = ui.Bar(*p.Percent, barW, ui.S.Accent) + ui.S.Bold.Render(fmt.Sprintf("%5.0f%%", *p.Percent))
		caption = "avanzamento dell'aggiornamento corrente"
	default:
		bar = ui.Indeterminate(m.tick*2, barW, ui.S.Accent)
		caption = "avanzamento non disponibile"
	}
	label, end := "Tempo trascorso ", time.Now()
	if m.done {
		label = "Durata totale "
		end, _ = parseTime(st.UpdatedUtc)
	}
	right := ui.S.Dim.Render(label) + ui.S.Text.Render(elapsed(st.StartedUtc, end))
	room := max(0, cw-lipgloss.Width(right)-2)
	if lipgloss.Width(caption) > room {
		caption = strings.TrimPrefix(caption, "avanzamento dell'") // still says what the bar measures
	}
	left := ui.S.Dim.Render(ui.Truncate(caption, room))
	return bar, left + strings.Repeat(" ", max(0, cw-lipgloss.Width(left)-lipgloss.Width(right))) + right
}

func elapsed(from string, to time.Time) string {
	start, ok := parseTime(from)
	if !ok || to.Before(start) {
		return "--:--:--"
	}
	s := int(to.Sub(start).Seconds())
	return fmt.Sprintf("%02d:%02d:%02d", s/3600, s/60%60, s%60)
}

func (m *model) counters(cw int) (string, string) {
	st := m.st
	items := []struct {
		label string
		n     int
		style lipgloss.Style
	}{
		{"INSTALLATI", len(st.Installed), ui.S.OK},
		{"IN CODA", len(st.Queue), ui.S.Text},
		{"ESCLUSI", len(st.Skipped), ui.S.Text},
		{"ERRORI", len(st.openFailures()), ui.S.Error},
		{"RIAVVII", st.Reboots, ui.S.Text},
	}
	col := cw / len(items)
	cell := func(s string) string {
		left := max(0, (col-lipgloss.Width(s))/2)
		return strings.Repeat(" ", left) + s + strings.Repeat(" ", max(0, col-left-lipgloss.Width(s)))
	}
	var nums, names string
	for _, it := range items {
		style := it.style
		if it.n == 0 {
			style = ui.S.Dim
		}
		nums += cell(style.Bold(true).Render(fmt.Sprint(it.n)))
		names += cell(ui.S.Dim.Render(ui.Truncate(it.label, col)))
	}
	return nums, names
}

// activity is the heading and rows lines of events, following the newest unless scrolled back.
func (m *model) activity(cw, rows int) []string {
	total := len(m.events)
	end := total - min(m.scroll, max(0, total-rows))
	start := max(0, end-rows)
	head := ui.S.Dim.Render("ATTIVITÀ")
	if total > 0 {
		span := fmt.Sprintf("%d-%d di %d", start+1, end, total)
		if m.scroll > 0 {
			span = "Fine: torna alle ultime  ·  " + span
		}
		head += strings.Repeat(" ", max(1, cw-8-lipgloss.Width(span))) + ui.S.Dim.Render(span)
	}
	lines := []string{head}
	for _, e := range m.events[start:end] {
		lines = append(lines, eventLine(e, cw))
	}
	for len(lines) < rows+1 {
		lines = append(lines, "")
	}
	return lines
}

func tagStyle(tag string) lipgloss.Style {
	switch tag {
	case "OK":
		return ui.S.OK
	case "ERROR":
		return ui.S.Error
	case "WARN", "BOOT", "STOP":
		return ui.S.Accent
	case "SCAN", "DL", "INST":
		return ui.S.Text
	}
	return ui.S.Dim
}

func eventLine(e wuEvent, cw int) string {
	text := ui.S.Text
	if e.Level == "ERROR" {
		text = ui.S.Error
	}
	return ui.S.Dim.Render(localTime(e.Time, "15:04:05")) + "  " + tagStyle(e.Level).Render(fmt.Sprintf("%-5s", e.Level)) + "  " +
		text.Render(ui.Truncate(e.Message, max(0, cw-17)))
}

// footer is the key line with the build version at its right end.
func (m *model) footer(cw int) string {
	return ui.WithVersion(m.keyLine(cw-ui.VersionWidth()), cw)
}

func (m *model) keyLine(cw int) string {
	keys := func(pairs ...string) string {
		var parts []string
		for i := 0; i+1 < len(pairs); i += 2 {
			parts = append(parts, ui.S.Bold.Render(pairs[i])+" "+ui.S.Dim.Render(pairs[i+1]))
		}
		return strings.Join(parts, "   ")
	}
	var variants []string
	switch {
	case m.confirm:
		variants = []string{
			ui.S.Accent.Render("Confermare l'arresto?") + "   " + keys("S", "Conferma", "altro tasto", "Annulla"),
			keys("S", "Conferma arresto", "altro tasto", "Annulla"),
		}
	case m.tick < m.flashUntil:
		return ui.S.Accent.Render(ui.Truncate(m.flash, cw))
	case m.done:
		variants = []string{
			keys("Invio", "Chiudi") + "   " + ui.S.Dim.Render("Cronologia completa: scorrere la console verso l'alto"),
			keys("Invio", "Chiudi"),
		}
	default:
		variants = []string{
			keys("↑↓", "Categoria", "Spazio", "Attiva/disattiva", "PgSu/PgGiù", "Attività", "S", "Arresta"),
			keys("↑↓ Spazio", "Categorie", "PgSu/PgGiù", "Attività", "S", "Arresta"),
			keys("S", "Arresta"),
		}
	}
	for _, v := range variants {
		if lipgloss.Width(v) <= cw {
			return v
		}
	}
	return variants[len(variants)-1]
}

// wrap splits text into lines of at most width cells; with limit > 0 the last line is cut.
func wrap(s string, width, limit int) []string {
	var lines []string
	for _, word := range strings.Fields(s) {
		last := len(lines) - 1
		if last >= 0 && (lipgloss.Width(lines[last])+1+lipgloss.Width(word) <= width || (limit > 0 && len(lines) == limit)) {
			lines[last] += " " + word
		} else {
			lines = append(lines, word)
		}
	}
	for i := range lines {
		lines[i] = ui.Truncate(lines[i], width)
	}
	return lines
}

func localTime(s, layout string) string {
	if t, ok := parseTime(s); ok {
		return t.Local().Format(layout)
	}
	return strings.Repeat("-", len(layout))
}

var stageLabel = map[string]string{"EULA": "licenza", "Download": "download", "Install": "installazione"}

// finalOutput stays on the console after the TUI: the full record of the run, then the
// final screen sized to the window. Nothing is kept on disk; scrolling back shows the record.
func (m *model) finalOutput(w, h int) string {
	if m.st == nil {
		return "Stato dell'esecuzione non più disponibile.\r\n"
	}
	cw, pad := frame(w)
	st := m.st
	var out []string
	add := func(s string) { out = append(out, ui.Paint(pad+s)) }
	section := func(name string, n int) {
		add("")
		add(ui.S.Bold.Render(fmt.Sprintf("%s (%d)", name, n)))
		add(ui.Rule(cw))
	}
	item := func(style lipgloss.Style, text string) {
		for i, l := range wrap(text, max(10, cw-2), 0) {
			lead := "- "
			if i > 0 {
				lead = "  "
			}
			add(ui.S.Dim.Render(lead) + style.Render(l))
		}
	}
	add("")
	add(ui.S.Bold.Render("WINDOWS UPDATE") + ui.S.Dim.Render(" · "+st.Machine.Host+" · avvio "+localTime(st.StartedUtc, "2006-01-02 15:04")))
	section("ATTIVITÀ", len(m.events))
	for _, e := range m.events {
		for i, l := range wrap(e.Message, max(10, cw-28), 0) {
			lead := strings.Repeat(" ", 28)
			if i == 0 {
				lead = ui.S.Dim.Render(localTime(e.Time, "2006-01-02 15:04:05")) + "  " + tagStyle(e.Level).Render(fmt.Sprintf("%-5s", e.Level)) + "  "
			}
			add(lead + ui.S.Text.Render(l))
		}
	}
	section("INSTALLATI", len(st.Installed))
	for _, it := range st.Installed {
		item(ui.S.OK, strings.TrimSpace(it.KB+" "+strings.TrimSuffix(it.Title, " ("+it.KB+")")))
	}
	if len(st.Queue) > 0 {
		section("NON INSTALLATI (ANCORA IN CODA)", len(st.Queue))
		for _, it := range st.Queue {
			item(ui.S.Text, it.Title)
		}
	}
	section("ESCLUSI", len(st.Skipped))
	for _, it := range st.Skipped {
		item(ui.S.Text, it.Title+" · "+it.Reason)
	}
	open := st.openFailures()
	section("ERRORI", len(open))
	for _, f := range open {
		item(ui.S.Error, fmt.Sprintf("%s · %s: %s (tentativi: %d)", f.Title, stageLabel[f.Stage], f.Reason, f.Attempts))
	}
	add("")
	return strings.Join(append(out, m.screen(w, h)...), "\r\n") + "\x1b[0m\x1b[?25l"
}
