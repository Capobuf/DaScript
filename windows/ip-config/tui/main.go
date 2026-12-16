// DaScript-IPConfig.exe: console UI to read and change the IPv4 configuration of one network
// interface on the field. The Windows side is IPConfig.ps1, next to the executable.
//
//	(no arguments)  this PC: reading without elevation, changes only as administrator
//	preview         simulated interfaces only: no elevation, network changes or saved settings
//	version         prints the release version (empty in local builds)
package main

import (
	"fmt"
	"os"
	"path/filepath"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/Capobuf/DaScript/ui"
)

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	if len(args) == 1 && args[0] == "version" {
		fmt.Println(ui.Version)
		return 0
	}
	preview := len(args) == 1 && args[0] == "preview"
	if len(args) > 0 && !preview {
		fmt.Fprintln(os.Stderr, "uso: DaScript-IPConfig.exe [preview | version]")
		return 1
	}
	var b backend
	s := previewSettings()
	var save func(settings) error
	var problem error
	if preview {
		b, _ = newPreview()
	} else {
		exe, err := os.Executable()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		script := filepath.Join(filepath.Dir(exe), "IPConfig.ps1")
		if _, err := os.Stat(script); err != nil {
			fmt.Fprintln(os.Stderr, "IPConfig.ps1 non trovato accanto all'eseguibile:", script)
			return 1
		}
		fmt.Println("Lettura delle schede di rete...")
		l, err := newLive(script)
		if err != nil {
			fmt.Fprintln(os.Stderr, "Lettura delle schede non riuscita:", err)
			return 1
		}
		b = l.backend()
		path, err := settingsPath()
		if err != nil {
			s, problem = settings{Profiles: defaultProfiles()}, err
			save = func(settings) error { return err }
		} else {
			var st *store
			s, st, problem = loadSettings(path)
			save = st.save
		}
	}
	ui.Init(os.Stdout)
	m := newModel(b, s, preview)
	m.save = save
	if problem != nil {
		m.say(bad, "Impostazioni: "+problem.Error())
	}
	// Bubble Tea enables VT processing and mouse input on the console and fails where they are unavailable.
	if _, err := tea.NewProgram(m, tea.WithAltScreen(), tea.WithMouseCellMotion()).Run(); err != nil {
		fmt.Fprintln(os.Stderr, "TUI:", err)
		return 1
	}
	return 0
}
