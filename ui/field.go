package ui

import (
	"strings"

	"github.com/charmbracelet/bubbles/cursor"
	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/lipgloss"
	"github.com/muesli/termenv"
)

// Plain tells whether colors are unavailable (or NO_COLOR is set): screens then mark
// selections and states with text instead of backgrounds.
func Plain() bool { return Profile() == termenv.Ascii }

// Kbd renders the name of a key.
func Kbd(key string) string { return S.Accent.Bold(true).Render("[" + key + "]") }

// Hint renders what a key does, followed by the key.
func Hint(desc, key string) string { return S.Dim.Render(desc+" ") + Kbd(key) }

// PadTo fills s with blanks up to w cells.
func PadTo(s string, w int) string { return s + strings.Repeat(" ", max(0, w-lipgloss.Width(s))) }

// NewInput is a text input to be drawn by FieldView. Call it after Init.
func NewInput(placeholder string) textinput.Model {
	t := textinput.New()
	t.Prompt, t.Placeholder = "", placeholder
	t.TextStyle, t.PlaceholderStyle = S.Field, S.FieldDim
	t.Cursor.Style, t.Cursor.TextStyle = S.Accent, S.Field
	t.Cursor.SetMode(cursor.CursorStatic)
	return t
}

// FieldView draws a text input as a box of constant width.
func FieldView(t *textinput.Model) string {
	w := t.Width + 1
	if t.Value() != "" {
		v := t.View()
		return S.Field.Render(" ") + v + S.Field.Render(strings.Repeat(" ", max(0, w-lipgloss.Width(v))))
	}
	caret := ""
	if t.Focused() {
		caret, w = lipgloss.NewStyle().Background(Accent).Render(" "), w-1
	}
	return S.Field.Render(" ") + caret + S.FieldDim.Render(PadTo(Truncate(t.Placeholder, w), w))
}
