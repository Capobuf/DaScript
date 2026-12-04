package ui

import (
	"strings"

	"github.com/charmbracelet/lipgloss"
)

// Ghost pixels: two pixel rows per text row, drawn with half blocks (code page 437 glyphs).
// a hood, r shadow, w skull, e glowing eyes, . empty.
var ghostFrames = [][]string{{
	"...........aaaaaa...........",
	".........aaaaaaaaaa.........",
	"........aarwwwwwwraa........",
	".a.a....arwwwwwwwwra....a.a.",
	".a.a.a.aarw..ww..wraa.a.a.a.",
	".aaaaa.aarw..ww..wraa.aaaaa.",
	"..aaaaaaaarwww.wwwraaaaaaaa.",
	"...aaaaaaarw.w.w.wraaaaaaa..",
	"....aa..aaarwwwwwraaa..aa...",
	"........aaarrrrrrraaa.......",
	".......aaaaaaaaaaaaaaa......",
	".......aa.aaa.aaa.aaa.aa....",
	".......a...a...aa..a...a....",
	"...........a........a.......",
}, {
	"...........aaaaaa...........",
	".........aaaaaaaaaa.........",
	"........aarwwwwwwraa........",
	".a.a....arwwwwwwwwra....a.a.",
	".a.a.a.aarweewweewraa.a.a.a.",
	".aaaaa.aarweewweewraa.aaaaa.",
	"..aaaaaaaarwww.wwwraaaaaaaa.",
	"...aaaaaaarw.w.w.wraaaaaaa..",
	"....aa..aaarwwwwwraaa..aa...",
	"........aaarrrrrrraaa.......",
	".......aaaaaaaaaaaaaaa......",
	"......aa.aaa.aa.aaa.aaa.....",
	"......a...a...a...aa...a....",
	"..........a.........a.......",
}}

var pixelColor = map[byte]lipgloss.Color{'a': Amber, 'r': Rust, 'w': Bone, 'e': Red}

// Logo is "DASCRIPT" in a three-row block font, colored like a copper bar.
var logo = []string{
	"█▀▀▄ ▄▀▀▄ ▄▀▀▀ ▄▀▀▀ █▀▀▄ ▀█▀ █▀▀▄ ▀█▀",
	"█  █ █▀▀█  ▀▀▄ █    █▀▀▄  █  █▀▀   █ ",
	"▀▀▀  ▀  ▀ ▀▀▀   ▀▀▀ ▀  ▀ ▀▀▀ ▀     ▀ ",
}

var logoColors = []lipgloss.Color{Amber, Orange, Rust}

// GhostFrames is the number of animation frames.
const GhostFrames = 2

// GhostWidth and GhostHeight are the rendered size in cells.
const (
	GhostWidth  = 28
	GhostHeight = 7
)

// Ghost renders one animation frame of the mascot.
func Ghost(frame int) string {
	rows := ghostFrames[frame%len(ghostFrames)]
	var out []string
	for y := 0; y+1 < len(rows); y += 2 {
		var b strings.Builder
		for x := 0; x < len(rows[y]); x++ {
			b.WriteString(halfBlock(rows[y][x], rows[y+1][x]))
		}
		out = append(out, b.String())
	}
	return strings.Join(out, "\n")
}

func halfBlock(top, bottom byte) string {
	switch {
	case top == '.' && bottom == '.':
		return " "
	case top == bottom:
		return lipgloss.NewStyle().Foreground(pixelColor[top]).Render("█")
	case bottom == '.':
		return lipgloss.NewStyle().Foreground(pixelColor[top]).Render("▀")
	case top == '.':
		return lipgloss.NewStyle().Foreground(pixelColor[bottom]).Render("▄")
	default:
		return lipgloss.NewStyle().Foreground(pixelColor[top]).Background(pixelColor[bottom]).Render("▀")
	}
}

// Logo renders the DaScript logo.
func Logo() string {
	out := make([]string, len(logo))
	for i, line := range logo {
		out[i] = lipgloss.NewStyle().Foreground(logoColors[i]).Render(line)
	}
	return strings.Join(out, "\n")
}

// Header is the common top block: ghost (when it fits), logo, utility title and context lines.
func Header(frame, width int, title string, lines ...string) string {
	right := []string{Logo(), S.Title.Render(spaced(title))}
	for _, line := range lines {
		right = append(right, S.Dim.Render(Truncate(line, width-GhostWidth-4)))
	}
	text := strings.Join(right, "\n")
	if width < GhostWidth+lipgloss.Width(logo[0])+4 {
		return text
	}
	return lipgloss.JoinHorizontal(lipgloss.Center, Ghost(frame), "  ", text)
}

// spaced writes a title in letter-spaced caps, demoscene style.
func spaced(s string) string {
	return strings.Join(strings.Split(strings.ToUpper(s), ""), " ")
}
