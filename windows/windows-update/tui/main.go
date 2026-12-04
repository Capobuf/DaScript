// DaScript-WindowsUpdate.exe: console UI for WindowsUpdate.ps1. It never touches
// Windows Update itself: it returns the operator's choices and displays state.json.
//
//	select  --host H --os O --available a,b --defaults a,b [--server]
//	        exit 0 = choice on stdout (categories, then "AllowServerReboot"), 3 = cancelled
//	monitor --state PATH --worker PATH
//	        exit 0 = run ended (summary printed), 5 = monitor closed by the operator
//	preview [--scenario client|win10|server|errors|blocked]
//	        simulated data only: no elevation, WUA, tasks or restarts
//
// Exit 4 means the console cannot host the TUI; the caller falls back to text mode.
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	tea "github.com/charmbracelet/bubbletea"
	"golang.org/x/sys/windows"

	"github.com/Capobuf/DaScript/ui"
)

const (
	exitOK          = 0
	exitError       = 1
	exitCancelled   = 3
	exitUnsupported = 4
	exitDetached    = 5
)

func main() { os.Exit(run(os.Args[1:])) }

func run(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "uso: select | monitor | preview")
		return exitError
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	host := fs.String("host", "", "")
	osName := fs.String("os", "", "")
	available := fs.String("available", "", "")
	defaults := fs.String("defaults", "", "")
	server := fs.Bool("server", false, "")
	statePath := fs.String("state", "", "")
	worker := fs.String("worker", "", "")
	scenario := fs.String("scenario", "client", "")
	if err := fs.Parse(args[1:]); err != nil {
		return exitError
	}

	var m *model
	switch args[0] {
	case "select":
		if *available == "" {
			fmt.Fprintln(os.Stderr, "select: --available obbligatorio")
			return exitError
		}
		m = newSelectModel(*host, *osName, split(*available), split(*defaults), *server)
	case "monitor":
		if *statePath == "" || *worker == "" {
			fmt.Fprintln(os.Stderr, "monitor: --state e --worker obbligatori")
			return exitError
		}
		m = newRunModel(func() (*wuState, error) { return readState(*statePath) }, func() (string, error) { return requestStop(*worker) })
	case "preview":
		var err error
		if m, err = newPreview(*scenario); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return exitError
		}
	default:
		fmt.Fprintln(os.Stderr, "comando sconosciuto:", args[0])
		return exitError
	}

	// Draw on the console device: in select mode stdout is captured by PowerShell.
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
	if err := consoleStdin(); err != nil {
		return exitUnsupported
	}
	ui.Init(conout)

	final, err := tea.NewProgram(m, tea.WithAltScreen(), tea.WithOutput(conout)).Run()
	if err != nil {
		fmt.Fprintln(os.Stderr, "TUI:", err)
		return exitError
	}
	m = final.(*model)
	switch {
	case m.mode == modeSelect:
		if !m.chosen {
			return exitCancelled
		}
		fmt.Println(strings.Join(m.categories(), ","))
		if m.consent() {
			fmt.Println("AllowServerReboot")
		}
		return exitOK
	case m.detached:
		return exitDetached
	case m.st == nil:
		fmt.Fprintln(conout, "Stato dell'esecuzione non piu' disponibile.")
		return exitOK
	default:
		fmt.Fprintln(conout, summary(m.st, m.width))
		return exitOK
	}
}

func split(s string) []string {
	var out []string
	for _, v := range strings.Split(s, ",") {
		if v = strings.TrimSpace(v); v != "" {
			out = append(out, v)
		}
	}
	return out
}

// enableVT turns on virtual terminal processing; it fails on consoles without VT
// support (for example the legacy console), where the TUI cannot render.
func enableVT(f *os.File) (func(), error) {
	h := windows.Handle(f.Fd())
	var mode uint32
	if err := windows.GetConsoleMode(h, &mode); err != nil {
		return nil, err
	}
	if err := windows.SetConsoleMode(h, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING|windows.ENABLE_PROCESSED_OUTPUT); err != nil {
		return nil, err
	}
	return func() { windows.SetConsoleMode(h, mode) }, nil
}

// consoleStdin makes the console the process standard input. Bubble Tea polls (and can
// cancel) console input only there; a blocking read on another CONIN$ handle keeps the
// program from exiting until a key is pressed, which would stall the automatic exit.
func consoleStdin() error {
	var mode uint32
	if windows.GetConsoleMode(windows.Handle(os.Stdin.Fd()), &mode) == nil {
		return nil
	}
	f, err := os.OpenFile("CONIN$", os.O_RDWR, 0)
	if err != nil {
		return err
	}
	if err := windows.SetStdHandle(windows.STD_INPUT_HANDLE, windows.Handle(f.Fd())); err != nil {
		f.Close()
		return err
	}
	os.Stdin = f
	return nil
}

// requestStop runs the worker's own cooperative Stop. Its full path comes from
// WindowsUpdate.ps1 and lives in the SYSTEM/Administrators-only runtime folder.
func requestStop(worker string) (string, error) {
	ps := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
	cmd := exec.Command(ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", worker, "-Action", "Stop")
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
	out, err := cmd.CombinedOutput()
	lines := strings.Split(strings.TrimSpace(strings.ReplaceAll(string(out), "\r", "")), "\n")
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) && lines[0] != "" {
		return "", errors.New(lines[0]) // PowerShell prints the thrown message first
	}
	return strings.TrimSpace(lines[len(lines)-1]), err
}
