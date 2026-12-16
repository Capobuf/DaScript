// DaScript-WindowsUpdate.exe: console UI for WindowsUpdate.ps1. It never calls Windows
// Update: it shows state.json, writes the operator's category choice and asks the worker
// to stop through WindowsUpdate.ps1 -Action Stop.
//
//	check                               exit 0 when this console can host the UI
//	monitor --state PATH --worker PATH  exit 0 = run ended, final screen left on the console
//	preview [--scenario client|win10|server|errors|blocked]
//	                                    simulated data only: no elevation, WUA, files, tasks or restarts
//	version                             prints the release version (empty in local builds)
//
// Exit 4: the console cannot host the UI. Exit 6: a monitor is already open for this run.
package main

import (
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"

	tea "github.com/charmbracelet/bubbletea"

	"github.com/Capobuf/DaScript/ui"
)

const (
	exitOK          = 0
	exitError       = 1
	exitUnsupported = 4
	exitBusy        = 6
)

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "uso: check | monitor | preview | version")
		return exitError
	}
	if args[0] == "version" {
		fmt.Println(ui.Version)
		return exitOK
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	statePath := fs.String("state", "", "")
	worker := fs.String("worker", "", "")
	scenario := fs.String("scenario", "client", "")
	if err := fs.Parse(args[1:]); err != nil {
		return exitError
	}

	var b backend
	preview := args[0] == "preview"
	switch args[0] {
	case "check":
	case "monitor":
		if *statePath == "" || *worker == "" {
			fmt.Fprintln(os.Stderr, "monitor: --state e --worker obbligatori")
			return exitError
		}
		dir := filepath.Dir(*statePath)
		b = backend{
			load:  func() (*wuState, error) { return readState(*statePath) },
			stop:  func() (string, error) { return requestStop(*worker) },
			save:  func(keys []string) error { return saveCategories(dir, keys) },
			claim: func() error { return claimMonitor(filepath.Join(dir, "monitor.lock")) },
		}
	case "preview":
		var err error
		if b, err = newPreview(*scenario); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return exitError
		}
	default:
		fmt.Fprintln(os.Stderr, "comando sconosciuto:", args[0])
		return exitError
	}

	// Draw on the console device even if standard output is redirected.
	conout, err := os.OpenFile("CONOUT$", os.O_RDWR, 0)
	if err != nil {
		return exitUnsupported
	}
	defer conout.Close()
	restore, err := enableVT(conout)
	if err != nil {
		return exitUnsupported
	}
	defer restore()
	if args[0] == "check" {
		return exitOK
	}
	if err := consoleStdin(); err != nil {
		return exitUnsupported
	}
	ui.Init(conout)
	defer setupConsole(conout, "Windows Update · DaScript")()
	// Ctrl+C arrives as a key in the TUI; Ctrl+Break is always a signal. Receiving it here
	// keeps it from ending the monitor (the worker would read that as a lost monitor).
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt)
	go func() {
		for range signals {
		}
	}()

	final, err := tea.NewProgram(newModel(b, preview), tea.WithAltScreen(), tea.WithOutput(conout), tea.WithoutSignalHandler()).Run()
	if err != nil {
		fmt.Fprintln(os.Stderr, "TUI:", err)
		return exitError
	}
	m := final.(*model)
	if m.busy {
		return exitBusy
	}
	fmt.Fprint(conout, m.finalOutput(windowSize(conout)))
	if preview {
		waitEnter()
		fmt.Fprint(conout, "\x1b[?25h\r\n")
	}
	return exitOK
}
