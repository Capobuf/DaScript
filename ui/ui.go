// Package ui holds the TUI pieces shared by DaScript utilities: palette, styles,
// full-width background, progress bars, separators, text fields and key hints.
package ui

import (
	"io"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/muesli/termenv"
)

// Palette: dark background, one accent, semantic colors for outcomes.
const (
	Background = lipgloss.Color("#111315")
	Text       = lipgloss.Color("#DCE0E5")
	Secondary  = lipgloss.Color("#929BA6")
	Separator  = lipgloss.Color("#34383D")
	Accent     = lipgloss.Color("#E7B45B")
	Success    = lipgloss.Color("#82C9A0")
	Failure    = lipgloss.Color("#E77A72")
	// A shade apart from the background: sections and selections, and text fields.
	Surface = lipgloss.Color("#2B3036")
	FieldBg = lipgloss.Color("#1E2226")
)

// Styles is the shared set of text styles, bound to the output terminal by Init.
// They set the foreground only: Paint gives every line the background. Field and FieldDim
// are the text and the placeholder of a text field, on FieldBg.
type Styles struct {
	Text, Bold, Dim, Rule, Accent, OK, Error lipgloss.Style
	Field, FieldDim                          lipgloss.Style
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
		Text:     lipgloss.NewStyle().Foreground(Text),
		Bold:     lipgloss.NewStyle().Foreground(Text).Bold(true),
		Dim:      lipgloss.NewStyle().Foreground(Secondary),
		Rule:     lipgloss.NewStyle().Foreground(Separator),
		Accent:   lipgloss.NewStyle().Foreground(Accent),
		OK:       lipgloss.NewStyle().Foreground(Success),
		Error:    lipgloss.NewStyle().Foreground(Failure),
		Field:    lipgloss.NewStyle().Foreground(Text).Background(FieldBg),
		FieldDim: lipgloss.NewStyle().Foreground(Secondary).Background(FieldBg),
	}
}

// Profile is the detected color profile (Ascii when colors are unavailable or NO_COLOR is set).
func Profile() termenv.Profile {
	if renderer == nil {
		return termenv.Ascii
	}
	return renderer.ColorProfile()
}

// Paint puts a rendered line on the theme background up to the right edge: every
// style reset re-applies the background and the closing erase-in-line fills the rest
// of the row with it. No padding is written up to the last column, so the row never
// depends on how the terminal wraps there.
func Paint(line string) string {
	p := Profile()
	if p == termenv.Ascii {
		return line
	}
	bg := termenv.CSI + p.Color(string(Background)).Sequence(true) + "m"
	return bg + strings.ReplaceAll(line, "\x1b[0m", "\x1b[0m"+bg) + "\x1b[K"
}

// Bar renders a real percentage (0-100) as a bar of width cells.
func Bar(percent float64, width int, fill lipgloss.Style) string {
	n := int(float64(width)*min(max(percent, 0), 100)/100 + 0.5)
	return fill.Render(strings.Repeat("█", n)) + S.Rule.Render(strings.Repeat("░", width-n))
}

// Indeterminate renders a segment sliding across the bar: work is in progress,
// but no percentage is available.
func Indeterminate(step, width int, fill lipgloss.Style) string {
	seg := max(2, width/8)
	start := step%(width+seg) - seg
	a, b := min(max(start, 0), width), min(max(start+seg, 0), width)
	return S.Rule.Render(strings.Repeat("░", a)) + fill.Render(strings.Repeat("█", b-a)) + S.Rule.Render(strings.Repeat("░", width-b))
}

// Rule is a horizontal separator.
func Rule(width int) string { return S.Rule.Render(strings.Repeat("─", max(0, width))) }

// Spaced letter-spaces a label: "IN CORSO" becomes "I N   C O R S O".
func Spaced(s string) string {
	words := strings.Fields(s)
	for i, w := range words {
		words[i] = strings.Join(strings.Split(w, ""), " ")
	}
	return strings.Join(words, "   ")
}

// Truncate shortens a plain single line to width cells. Glyphs stay within
// code page 437 so legacy console raster fonts can draw them.
func Truncate(s string, width int) string {
	if lipgloss.Width(s) <= width {
		return s
	}
	if width <= 3 {
		return string([]rune(s)[:max(0, width)])
	}
	r := []rune(s)
	for len(r) > 0 && lipgloss.Width(string(r))+3 > width {
		r = r[:len(r)-1]
	}
	return string(r) + "..."
}
