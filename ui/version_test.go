package ui

import (
	"strings"
	"testing"

	"github.com/charmbracelet/lipgloss"
	"github.com/muesli/termenv"
)

func TestWithVersion(t *testing.T) {
	Init(&strings.Builder{})
	keys := S.Bold.Render("S") + " " + S.Dim.Render("Arresta")
	defer func(v string) { Version = v }(Version)

	Version = ""
	if VersionWidth() != 0 || WithVersion(keys, 80) != keys {
		t.Fatal("a local build shows a version")
	}

	for _, profile := range []termenv.Profile{termenv.TrueColor, termenv.Ascii} {
		lipgloss.DefaultRenderer().SetColorProfile(profile)
		Version = "0.0.1"
		out := WithVersion(keys, 80)
		if lipgloss.Width(out) != 80 || !strings.HasSuffix(out, S.Dim.Render("v0.0.1")) || !strings.HasPrefix(out, keys) {
			t.Fatalf("version not at the right edge of 80 cells (%d): %q", lipgloss.Width(out), out)
		}
		if VersionWidth() != len("v0.0.1")+2 {
			t.Fatalf("VersionWidth %d", VersionWidth())
		}
		// Too narrow: the keys stay, the version gives way.
		if WithVersion(keys, lipgloss.Width(keys)+7) != keys {
			t.Fatal("version squeezed against the keys")
		}
	}
}
