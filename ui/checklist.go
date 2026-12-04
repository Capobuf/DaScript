package ui

import (
	"slices"
	"strings"

	"github.com/charmbracelet/lipgloss"
)

// Item is one selectable checklist row.
type Item struct {
	Key, Label, Hint string
	Checked          bool
	// Alert highlights a row that carries consent or risk.
	Alert bool
}

// Checklist is a keyboard-driven multi-select list.
type Checklist struct {
	Items  []Item
	Cursor int
}

func (c *Checklist) Up()   { c.Cursor = (c.Cursor - 1 + len(c.Items)) % len(c.Items) }
func (c *Checklist) Down() { c.Cursor = (c.Cursor + 1) % len(c.Items) }

// Toggle flips the row under the cursor.
func (c *Checklist) Toggle() { c.Items[c.Cursor].Checked = !c.Items[c.Cursor].Checked }

// Only checks exactly the given keys among rows for which keep returns false.
func (c *Checklist) Only(keys []string, keep func(Item) bool) {
	for i := range c.Items {
		if keep != nil && keep(c.Items[i]) {
			continue
		}
		c.Items[i].Checked = slices.Contains(keys, c.Items[i].Key)
	}
}

// Checked returns the keys of checked rows, in list order.
func (c *Checklist) Checked() []string {
	var keys []string
	for _, it := range c.Items {
		if it.Checked {
			keys = append(keys, it.Key)
		}
	}
	return keys
}

// View renders the list; hints are aligned after the longest label.
func (c *Checklist) View(width int) string {
	labelWidth := 0
	for _, it := range c.Items {
		labelWidth = max(labelWidth, lipgloss.Width(it.Label))
	}
	var rows []string
	for i, it := range c.Items {
		cursor, box := "  ", "[ ]"
		if i == c.Cursor {
			cursor = S.Accent.Render("» ")
		}
		if it.Checked {
			box = S.Accent.Render("[") + S.Key.Render("x") + S.Accent.Render("]")
		}
		label := S.Text.Render(it.Label)
		if it.Alert {
			label = S.Warn.Render(it.Label)
		}
		if i == c.Cursor {
			label = S.Key.Render(it.Label)
		}
		pad := strings.Repeat(" ", labelWidth-lipgloss.Width(it.Label)+3)
		hint := S.Dim.Render(Truncate(it.Hint, width-labelWidth-12))
		rows = append(rows, cursor+box+" "+label+pad+hint)
	}
	return strings.Join(rows, "\n")
}
