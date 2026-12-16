// DaScript-IPConfig.exe: console UI to read and change the IPv4 configuration of one
// network interface on the field.
//
//	preview   simulated interfaces only: no elevation, network changes or saved settings
//
// The real mode, with the Windows logic in PowerShell, comes in the second delivery.
package main

import (
	"fmt"
	"os"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/Capobuf/DaScript/ui"
)

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	if len(args) != 1 || args[0] != "preview" {
		fmt.Fprintln(os.Stderr, "uso: preview")
		return 1
	}
	ui.Init(os.Stdout)
	b, _ := newPreview()
	preferred, profiles := previewSettings()
	// Bubble Tea enables VT processing and mouse input on the console and fails where they are unavailable.
	if _, err := tea.NewProgram(newModel(b, preferred, profiles, true), tea.WithAltScreen(), tea.WithMouseCellMotion()).Run(); err != nil {
		fmt.Fprintln(os.Stderr, "TUI:", err)
		return 1
	}
	return 0
}
