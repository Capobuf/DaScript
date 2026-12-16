package ui

import (
	"strings"

	"github.com/charmbracelet/lipgloss"
)

// Version is the DaScript release that built this executable, set by tools/build.ps1 with
// -ldflags "-X github.com/Capobuf/DaScript/ui.Version=0.0.N". Empty in local builds.
var Version string

// VersionWidth is the room a footer leaves free for the version at its right end.
func VersionWidth() int {
	if Version == "" {
		return 0
	}
	return len("v"+Version) + 2
}

// WithVersion right-aligns the version, dimmed, on a footer line of width cells. The line
// is laid out within width-VersionWidth() first, so the version never covers a key; when
// even that does not fit, or in local builds, the line is returned unchanged.
func WithVersion(line string, width int) string {
	v := "v" + Version
	gap := width - lipgloss.Width(line) - len(v)
	if Version == "" || gap < 2 {
		return line
	}
	return line + strings.Repeat(" ", gap) + S.Dim.Render(v)
}
