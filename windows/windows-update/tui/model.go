package main

import (
	"errors"
	"fmt"
	"io/fs"
	"slices"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"

	"github.com/Capobuf/DaScript/ui"
)

const title = "Windows Update"

const consentKey = "AllowServerReboot"

// Label and hint per category key used by WindowsUpdate.ps1.
var categoryInfo = map[string][2]string{
	"Ordinary":      {"Ordinari", "sicurezza, cumulativi, .NET ecc."},
	"Optional":      {"Facoltativi", "anteprime e software facoltativo"},
	"Drivers":       {"Driver", "driver offerti da Windows Update"},
	"Firmware":      {"Firmware/BIOS/UEFI", "solo pacchetti di classe Firmware (best effort)"},
	"FeatureUpdate": {"Feature update", "nuova versione, stessa famiglia Windows"},
	"Windows11":     {"Upgrade a Windows 11", "passaggio da Windows 10, se offerto"},
}

var phaseLabel = map[string]string{
	"Queued": "In coda", "Resume": "Ripresa dopo il riavvio", "Scan": "Ricerca aggiornamenti",
	"Verify": "Scansione di verifica", "Download": "Download", "Install": "Installazione",
	"Restart": "Riavvio", "Retry": "In attesa di nuovo tentativo", "Cancelling": "Annullamento",
	"OperationStillRunning": "Operazione WUA ancora attiva", "Blocked": "Bloccato", "Stopped": "Arrestato",
	"Completed": "Completato", "CompletedWithExclusions": "Completato", "CompletedWithErrors": "Completato",
}

type mode int

const (
	modeSelect mode = iota
	modeRun
	modeDetails
)

type tickMsg time.Time

type stopMsg struct {
	text string
	err  error
}

type model struct {
	mode          mode
	width, height int
	tick          int

	// Selection.
	host, osName string
	server       bool
	list         ui.Checklist
	note         string
	chosen       bool
	onChoose     func(*model) // preview: continue with a simulated run

	// Run.
	load      func() (*wuState, error)
	stop      func() (string, error)
	st        *wuState
	readErr   error
	stopArmed bool
	stopping  bool
	notice    string
	detached  bool
	details   viewport.Model
}

func newSelectModel(host, osName string, available, defaults []string, server bool) *model {
	m := &model{mode: modeSelect, host: host, osName: osName, server: server}
	for _, key := range available {
		info, ok := categoryInfo[key]
		if !ok {
			info = [2]string{key, ""}
		}
		m.list.Items = append(m.list.Items, ui.Item{Key: key, Label: info[0], Hint: info[1], Checked: slices.Contains(defaults, key), Alert: key == "Windows11"})
	}
	if server {
		m.list.Items = append(m.list.Items, ui.Item{Key: consentKey, Label: "Consenso riavvii server", Hint: "obbligatorio: riavvii automatici senza preavviso", Alert: true})
	}
	return m
}

func newRunModel(load func() (*wuState, error), stop func() (string, error)) *model {
	return &model{mode: modeRun, load: load, stop: stop, details: viewport.New(0, 0)}
}

func (m *model) categories() []string {
	var keys []string
	for _, k := range m.list.Checked() {
		if k != consentKey {
			keys = append(keys, k)
		}
	}
	return keys
}

func (m *model) consent() bool { return slices.Contains(m.list.Checked(), consentKey) }

func isConsent(it ui.Item) bool { return it.Key == consentKey }

func tick() tea.Cmd {
	return tea.Tick(250*time.Millisecond, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func (m *model) Init() tea.Cmd { return tick() }

func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
		m.details.Width, m.details.Height = msg.Width, max(1, msg.Height-2)
		return m, nil
	case tickMsg:
		m.tick++
		if m.mode != modeSelect && m.tick%4 == 1 && m.poll() {
			return m, tea.Quit
		}
		return m, tick()
	case stopMsg:
		m.stopping = false
		m.notice = msg.text
		if msg.err != nil {
			m.notice = "Stop non riuscito: " + msg.err.Error()
		}
		return m, nil
	case tea.KeyMsg:
		switch m.mode {
		case modeSelect:
			return m.updateSelect(msg)
		case modeDetails:
			return m.updateDetails(msg)
		default:
			return m.updateRun(msg)
		}
	}
	return m, nil
}

// poll reads the worker state; it reports true when the monitor should exit.
func (m *model) poll() bool {
	st, err := m.load()
	if errors.Is(err, fs.ErrNotExist) {
		m.st = nil // removed by the worker: nothing left to show
		return true
	}
	if err != nil {
		m.readErr = err // transient while the worker replaces the file; keep the last state
		return false
	}
	m.st, m.readErr = st, nil
	if m.mode == modeDetails {
		m.details.SetContent(m.detailsText())
	}
	// Exit at the end so the worker can delete this executable during cleanup.
	return terminalStates[st.Status]
}

func (m *model) updateSelect(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	m.note = ""
	switch msg.String() {
	case "up", "k":
		m.list.Up()
	case "down", "j":
		m.list.Down()
	case " ", "x":
		m.list.Toggle()
	case "t":
		var all []string
		for _, it := range m.list.Items {
			all = append(all, it.Key)
		}
		m.list.Only(all, isConsent)
	case "o":
		m.list.Only([]string{"Ordinary"}, isConsent)
	case "enter":
		switch {
		case len(m.categories()) == 0:
			m.note = "Selezionare almeno una categoria."
		case m.server && !m.consent():
			m.note = "Windows Server: per avviare spuntare il consenso ai riavvii automatici."
		default:
			m.chosen = true
			if m.onChoose == nil {
				return m, tea.Quit
			}
			m.onChoose(m)
		}
	case "esc", "q", "ctrl+c":
		return m, tea.Quit
	}
	return m, nil
}

func (m *model) updateRun(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	armed := m.stopArmed
	m.stopArmed = false
	switch msg.String() {
	case "s":
		if m.st == nil || m.stopping {
			return m, nil
		}
		if !armed {
			m.stopArmed = true
			m.notice = "Premere di nuovo s per confermare lo stop (un'installazione in corso viene completata)."
			return m, nil
		}
		m.stopping = true
		m.notice = "Richiesta di stop in corso..."
		stop := m.stop
		return m, func() tea.Msg { text, err := stop(); return stopMsg{text, err} }
	case "d":
		m.mode = modeDetails
		m.details.SetContent(m.detailsText())
		m.details.GotoTop()
	case "q", "esc", "ctrl+c":
		m.detached = true
		return m, tea.Quit
	default:
		if armed {
			m.notice = ""
		}
	}
	return m, nil
}

func (m *model) updateDetails(msg tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch msg.String() {
	case "d", "esc", "q":
		m.mode = modeRun
		return m, nil
	case "ctrl+c":
		m.detached = true
		return m, tea.Quit
	}
	var cmd tea.Cmd
	m.details, cmd = m.details.Update(msg)
	return m, cmd
}

func (m *model) View() string {
	if m.width == 0 {
		return ""
	}
	switch m.mode {
	case modeSelect:
		return m.selectView()
	case modeDetails:
		return m.detailsView()
	}
	return m.runView()
}

// frame keeps the mascot still, with a short eye glow every few seconds.
func (m *model) frame() int {
	if m.tick%16 >= 14 {
		return 1
	}
	return 0
}

func (m *model) selectView() string {
	w := m.width
	body := []string{
		ui.Header(m.frame(), w, title, m.host, m.osName),
		"",
		ui.Rule("CATEGORIE", w),
		m.list.View(w),
		"",
		ui.S.Warn.Width(w).Render("Invio avvia subito: download, installazione e riavvii automatici senza preavviso, con possibile chiusura forzata delle applicazioni."),
		ui.S.Dim.Width(w).Render("Il firmware incluso nei driver ordinari non è distinguibile: per escluderlo deselezionare anche Driver. Le esclusioni valgono solo per DaScript."),
	}
	if m.note != "" {
		body = append(body, ui.S.Error.Render(m.note))
	}
	return fit(body, ui.Footer(w, "↑↓", "muovi", "spazio", "scegli", "t", "tutti", "o", "solo ordinari", "Invio", "avvia", "Esc", "annulla"), m.height)
}

func (m *model) runView() string {
	w := m.width
	st := m.st
	if st == nil {
		return fit([]string{ui.Header(m.frame(), w, title, "Lettura dello stato...")}, ui.Footer(w, "q", "chiudi monitor"), m.height)
	}
	body := []string{
		ui.Header(m.frame(), w, title, platformLine(st), "Categorie: "+categoryList(st.Categories)),
		"",
		ui.Rule("STATO", w),
		ui.S.Title.Render(label(phaseLabel, st.Phase)) + ui.S.Dim.Render(" · aggiornato "+age(st.UpdatedUtc)),
	}
	if st.Message != "" {
		body = append(body, clamp(ui.S.Text.Width(w).Render(st.Message), 2))
	}
	body = append(body, m.progressLines(st, w)...)
	body = append(body, counts(st))
	if m.readErr != nil {
		body = append(body, ui.S.Warn.Render(ui.Truncate("Lettura stato non riuscita, riprovo: "+m.readErr.Error(), w)))
	}
	if m.notice != "" {
		body = append(body, ui.S.Info.Render(ui.Truncate(m.notice, w)))
	}
	footer := ui.Footer(w, "s", "stop", "d", "dettagli", "q", "chiudi monitor (l'esecuzione prosegue)")
	room := m.height - lipgloss.Height(strings.Join(body, "\n")) - lipgloss.Height(footer) - 2
	if n := min(room, 8, len(st.Events)); n > 0 {
		body = append(body, "", ui.Rule("ATTIVITÀ", w))
		for _, e := range st.Events[len(st.Events)-n:] {
			body = append(body, eventLine(e, w))
		}
	}
	return fit(body, footer, m.height)
}

// progressLines shows the real WUA batch percentage when present, otherwise a spinner.
func (m *model) progressLines(st *wuState, w int) []string {
	p := st.Progress
	if p == nil || p.BatchPercent == nil {
		if terminalStates[st.Status] {
			return nil
		}
		return []string{ui.S.Accent.Render(string(`|/-\`[m.tick%4])) + ui.S.Dim.Render(" in corso")}
	}
	lines := []string{ui.Bar(*p.BatchPercent, min(w, 60))}
	if p.Index != nil {
		item := fmt.Sprintf("%d/%d %s", *p.Index+1, p.Count, p.Title)
		if p.UpdatePercent != nil {
			item = fmt.Sprintf("%s (%.0f%%)", item, *p.UpdatePercent)
		}
		lines = append(lines, ui.S.Text.Render(ui.Truncate(item, w)))
	}
	return lines
}

func (m *model) detailsView() string {
	w := m.width
	return ui.Rule("DETTAGLI", w) + "\n" + m.details.View() + "\n" + ui.Footer(w, "↑↓ PgSu PgGiù", "scorri", "d", "indietro")
}

func (m *model) detailsText() string {
	st := m.st
	if st == nil {
		return ""
	}
	w := max(20, m.width)
	var b []string
	section := func(name string, n int) { b = append(b, "", ui.S.Title.Render(fmt.Sprintf("%s (%d)", name, n))) }
	item := func(s lipgloss.Style, text string) { b = append(b, s.Width(w).Render(text)) }
	section("Installati", len(st.Installed))
	for _, it := range st.Installed {
		item(ui.S.OK, "+ "+it.Title)
	}
	section("Esclusi", len(st.Skipped))
	for _, it := range st.Skipped {
		item(ui.S.Text, "- "+it.Title+" · "+it.Reason)
	}
	section("Errori", len(st.Failures))
	for _, it := range st.Failures {
		state, style := "aperto", ui.S.Error
		if it.Resolved {
			state, style = "risolto", ui.S.Dim
		}
		item(style, fmt.Sprintf("! %s · %s: %s (tentativi %d, %s)", it.Title, it.Stage, it.Reason, it.Attempts, state))
	}
	section("Attività", len(st.Events))
	for _, e := range st.Events {
		item(levelStyle(e.Level), localTime(e.Time, "2006-01-02 15:04:05")+" "+e.Message)
	}
	return strings.TrimPrefix(strings.Join(b, "\n"), "\n")
}

// summary is the final result, printed on the console after the TUI exits.
func summary(st *wuState, width int) string {
	if width <= 0 {
		width = 80
	}
	text, color := outcome(st.Status)
	b := []string{
		ui.Header(0, width, title, platformLine(st), "Categorie: "+categoryList(st.Categories)),
		"",
		ui.Banner(text, color),
		ui.S.Text.Width(width).Render(st.Message),
		counts(st) + ui.S.Dim.Render(" · durata "+duration(st.StartedUtc, st.UpdatedUtc)),
	}
	if st.ActiveOperation != "" {
		b = append(b, ui.S.Error.Width(width).Render("Operazione WUA "+st.ActiveOperation+" con esito sconosciuto: nessun altro aggiornamento o riavvio automatico. Verificare il sistema."))
	}
	switch st.Windows11UpgradeStatus {
	case "NotOffered":
		b = append(b, ui.S.Warn.Render("Windows 11: upgrade non offerto dalla sorgente configurata."))
	case "NotCompleted":
		b = append(b, ui.S.Error.Render("Windows 11: upgrade offerto ma non completato."))
	case "Completed":
		b = append(b, ui.S.OK.Render("Windows 11: sistema già su Windows 11."))
	}
	if st.Status == "Blocked" && st.LastError != "" {
		b = append(b, ui.S.Error.Width(width).Render("Ultimo errore: "+st.LastError))
	}
	if open := st.openFailures(); len(open) > 0 {
		b = append(b, "", ui.Rule("ERRORI", width))
		for _, f := range open {
			b = append(b, ui.S.Error.Width(width).Render(fmt.Sprintf("! %s · %s: %s", f.Title, f.Stage, f.Reason)))
		}
	}
	// No logs are kept on the machine: this console output is the run record.
	if len(st.Skipped) > 0 {
		b = append(b, "", ui.Rule("ESCLUSI", width))
		for _, s := range st.Skipped {
			b = append(b, ui.S.Text.Width(width).Render("- "+s.Title+" · "+s.Reason))
		}
	}
	if len(st.Installed) > 0 {
		b = append(b, "", ui.Rule("INSTALLATI", width))
		for _, s := range st.Installed {
			b = append(b, ui.S.OK.Width(width).Render("+ "+s.Title))
		}
	}
	return strings.Join(b, "\n")
}

func outcome(status string) (string, lipgloss.Color) {
	switch status {
	case "Completed":
		return "COMPLETATO", ui.Green
	case "CompletedWithExclusions":
		return "COMPLETATO CON ESCLUSIONI", ui.Amber
	case "CompletedWithErrors":
		return "COMPLETATO CON ERRORI", ui.Orange
	case "Blocked":
		return "BLOCCATO", ui.Red
	case "Stopped":
		return "ARRESTATO DALL'OPERATORE", ui.Cyan
	}
	return strings.ToUpper(status), ui.Dim
}

func counts(st *wuState) string {
	n := func(name string, v int, s lipgloss.Style) string {
		return ui.S.Dim.Render(name+" ") + s.Render(fmt.Sprint(v))
	}
	errStyle := ui.S.Text
	if len(st.openFailures()) > 0 {
		errStyle = ui.S.Error
	}
	sep := ui.S.Dim.Render(" · ")
	return n("Installati", len(st.Installed), ui.S.OK) + sep + n("Esclusi", len(st.Skipped), ui.S.Text) + sep +
		n("Errori", len(st.openFailures()), errStyle) + sep +
		ui.S.Dim.Render("Riavvii ") + ui.S.Text.Render(fmt.Sprintf("%d/%d", st.Reboots, st.MaxReboots)) + sep +
		n("Scansioni", st.Scans, ui.S.Text)
}

func platformLine(st *wuState) string {
	return strings.TrimSpace(st.Host + " · " + st.PlatformCaption + " " + st.PlatformVersion)
}

func categoryList(keys []string) string {
	var names []string
	for _, k := range keys {
		name := categoryInfo[k][0]
		if name == "" {
			name = k
		}
		names = append(names, name)
	}
	return strings.Join(names, ", ")
}

func label(labels map[string]string, key string) string {
	if v := labels[key]; v != "" {
		return v
	}
	return key
}

func eventLine(e wuEvent, w int) string {
	return ui.S.Dim.Render(localTime(e.Time, "15:04:05")+" ") + levelStyle(e.Level).Render(ui.Truncate(e.Message, w-9))
}

func levelStyle(level string) lipgloss.Style {
	switch level {
	case "ERROR":
		return ui.S.Error
	case "WARN":
		return ui.S.Warn
	}
	return ui.S.Text
}

func localTime(s, layout string) string {
	if t, ok := parseTime(s); ok {
		return t.Local().Format(layout)
	}
	return "--:--:--"
}

func age(s string) string {
	t, ok := parseTime(s)
	if !ok {
		return "-"
	}
	d := time.Since(t).Round(time.Second)
	if d < time.Minute {
		return fmt.Sprintf("%ds fa", max(0, int(d.Seconds())))
	}
	return fmt.Sprintf("%d min fa", int(d.Minutes()))
}

func duration(from, to string) string {
	a, ok1 := parseTime(from)
	b, ok2 := parseTime(to)
	if !ok1 || !ok2 || b.Before(a) {
		return "-"
	}
	d := b.Sub(a).Round(time.Minute)
	return fmt.Sprintf("%dh %02dm", int(d.Hours()), int(d.Minutes())%60)
}

// clamp keeps at most n lines of a wrapped block.
func clamp(s string, n int) string {
	lines := strings.Split(s, "\n")
	if len(lines) > n {
		lines = lines[:n]
	}
	return strings.Join(lines, "\n")
}

// fit fills the screen height: body on top (cut if needed), footer on the last line(s).
func fit(body []string, footer string, height int) string {
	lines := strings.Split(strings.Join(body, "\n"), "\n")
	room := max(0, height-lipgloss.Height(footer))
	if len(lines) > room {
		lines = lines[:room]
	}
	for len(lines) < room {
		lines = append(lines, "")
	}
	return strings.Join(append(lines, footer), "\n")
}
