package ui

import (
	"strings"

	"github.com/charmbracelet/lipgloss"
)

// Item is one selectable checklist row.
type Item struct {
	Key, Label string
	Checked    bool
	// Note is a short remark after the label; Alert draws it in the accent color.
	Note  string
	Alert bool
}

// Checklist is a keyboard-driven multi-select list.
type Checklist struct {
	Items  []Item
	Cursor int
}

func (c *Checklist) Up()   { c.Cursor = (c.Cursor - 1 + len(c.Items)) % len(c.Items) }
func (c *Checklist) Down() { c.Cursor = (c.Cursor + 1) % len(c.Items) }

// View renders one row per item within width cells; the cursor is drawn only when active.
func (c *Checklist) View(width int, active bool) []string {
	labelWidth := 0
	for _, it := range c.Items {
		labelWidth = max(labelWidth, lipgloss.Width(it.Label))
	}
	labelWidth = min(labelWidth, max(0, width-6))
	var rows []string
	for i, it := range c.Items {
		cursor, box, label := "  ", S.Dim.Render("[ ]"), S.Text
		if active && i == c.Cursor {
			cursor, label = S.Accent.Render("» "), S.Bold
		}
		if it.Checked {
			box = S.Accent.Render("[x]")
		}
		text := Truncate(it.Label, labelWidth)
		row := cursor + box + " " + label.Render(text)
		if room := width - 6 - labelWidth - 2; it.Note != "" && room >= 6 {
			note := S.Dim
			if it.Alert {
				note = S.Accent
			}
			row += strings.Repeat(" ", labelWidth-lipgloss.Width(text)+2) + note.Render(Truncate(it.Note, room))
		}
		rows = append(rows, row)
	}
	return rows
}
