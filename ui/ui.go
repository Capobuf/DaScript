// Package ui holds the few DaScript TUI pieces shared by utilities:
// theme, header (logo and ghost), checklist, progress bar and footer.
package ui

import (
	"io"
	"strings"

	"github.com/charmbracelet/bubbles/progress"
	"github.com/charmbracelet/lipgloss"
	"github.com/muesli/termenv"
)

// Limited palette: dark terminal, amber accent, semantic colors for outcomes.
const (
	Amber  = lipgloss.Color("#FFB000")
	Orange = lipgloss.Color("#FF7A1A")
	Rust   = lipgloss.Color("#D9480F")
	Bone   = lipgloss.Color("#EDE6D3")
	Text   = lipgloss.Color("#D8D2C2")
	Dim    = lipgloss.Color("#7C7566")
	Green  = lipgloss.Color("#7BD88F")
	Red    = lipgloss.Color("#FF5F56")
	Cyan   = lipgloss.Color("#5FD7D7")
)

// Styles is the shared set of text styles, bound to the output terminal by Init.
type Styles struct {
	Text, Dim, Accent, Title, Key, OK, Warn, Error, Info lipgloss.Style
}

var (
	S        Styles
	renderer *lipgloss.Renderer
)

// Init binds lipgloss to the terminal that is actually drawn on (it may not be stdout).
func Init(out io.Writer) {
	renderer = lipgloss.NewRenderer(out)
	lipgloss.SetDefaultRenderer(renderer)
	S = Styles{
		Text:   lipgloss.NewStyle().Foreground(Text),
		Dim:    lipgloss.NewStyle().Foreground(Dim),
		Accent: lipgloss.NewStyle().Foreground(Amber),
		Title:  lipgloss.NewStyle().Foreground(Amber).Bold(true),
		Key:    lipgloss.NewStyle().Foreground(Bone).Bold(true),
		OK:     lipgloss.NewStyle().Foreground(Green),
		Warn:   lipgloss.NewStyle().Foreground(Orange),
		Error:  lipgloss.NewStyle().Foreground(Red).Bold(true),
		Info:   lipgloss.NewStyle().Foreground(Cyan),
	}
}

// Profile is the detected color profile (Ascii when colors are unavailable or NO_COLOR is set).
func Profile() termenv.Profile {
	if renderer == nil {
		return termenv.Ascii
	}
	return renderer.ColorProfile()
}

// Bar renders a static bar for a real percentage (0-100); no animation, no estimate.
func Bar(percent float64, width int) string {
	bar := progress.New(progress.WithGradient(string(Rust), string(Amber)), progress.WithColorProfile(Profile()), progress.WithWidth(width))
	bar.PercentageStyle = S.Title
	return bar.ViewAs(percent / 100)
}

// Rule is a dim horizontal separator, optionally with a label.
func Rule(label string, width int) string {
	if label == "" {
		return S.Dim.Render(strings.Repeat("─", max(0, width)))
	}
	head := S.Dim.Render("── ") + S.Title.Render(label) + " "
	return head + S.Dim.Render(strings.Repeat("─", max(0, width-lipgloss.Width(head))))
}

// Footer renders key hints as "key action" pairs, wrapping between pairs to fit width.
func Footer(width int, pairs ...string) string {
	var lines []string
	line := ""
	for i := 0; i+1 < len(pairs); i += 2 {
		part := S.Key.Render(pairs[i]) + " " + S.Dim.Render(pairs[i+1])
		switch {
		case line == "":
			line = part
		case lipgloss.Width(line)+3+lipgloss.Width(part) < width:
			line += S.Dim.Render(" · ") + part
		default:
			lines = append(lines, line)
			line = part
		}
	}
	return strings.Join(append(lines, line), "\n")
}

// Banner is a bold, reversed outcome title.
func Banner(text string, color lipgloss.Color) string {
	if Profile() == termenv.Ascii {
		return "== " + text + " =="
	}
	return lipgloss.NewStyle().Bold(true).Foreground(lipgloss.Color("#0B0B0B")).Background(color).Padding(0, 2).Render(text)
}

// Truncate shortens a plain single line to width cells. Glyphs stay within
// code page 437 so legacy console raster fonts can draw them.
func Truncate(s string, width int) string {
	if width <= 3 || lipgloss.Width(s) <= width {
		return s
	}
	r := []rune(s)
	for len(r) > 0 && lipgloss.Width(string(r))+3 > width {
		r = r[:len(r)-1]
	}
	return string(r) + "..."
}
