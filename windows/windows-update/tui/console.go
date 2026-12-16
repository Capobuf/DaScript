package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32                        = windows.NewLazySystemDLL("kernel32.dll")
	user32                          = windows.NewLazySystemDLL("user32.dll")
	procGetConsoleWindow            = kernel32.NewProc("GetConsoleWindow")
	procSetConsoleTitleW            = kernel32.NewProc("SetConsoleTitleW")
	procGetLargestConsoleWindowSize = kernel32.NewProc("GetLargestConsoleWindowSize")
	procSetConsoleScreenBufferSize  = kernel32.NewProc("SetConsoleScreenBufferSize")
	procSetConsoleWindowInfo        = kernel32.NewProc("SetConsoleWindowInfo")
	procGetSystemMenu               = user32.NewProc("GetSystemMenu")
	procEnableMenuItem              = user32.NewProc("EnableMenuItem")
)

const (
	scClose     = 0xF060 // SC_CLOSE
	mfByCommand = 0x0
	mfEnabled   = 0x0
	mfGrayed    = 0x1
)

var errMonitorBusy = errors.New("monitor gia' aperto per questa esecuzione")

// enableVT turns on virtual terminal processing; it fails on consoles without VT
// support (for example the legacy console), where the TUI cannot render.
// DISABLE_NEWLINE_AUTO_RETURN defers the wrap after the last column, so full-width
// lines followed by CR LF do not produce blank lines.
func enableVT(f *os.File) (func(), error) {
	h := windows.Handle(f.Fd())
	var mode uint32
	if err := windows.GetConsoleMode(h, &mode); err != nil {
		return nil, err
	}
	vt := mode | windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING | windows.ENABLE_PROCESSED_OUTPUT | windows.DISABLE_NEWLINE_AUTO_RETURN
	if err := windows.SetConsoleMode(h, vt); err != nil {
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

// setupConsole sets the title (Windows restores the previous one when the process exits).
// In a classic console window it also enlarges the window to the reference size and greys
// out the close command until the returned function runs. Pseudoconsoles such as Windows
// Terminal own their window: there only the title applies. Their placeholder window
// (class PseudoConsoleWindow) can report itself visible, so the class is what tells them apart.
func setupConsole(out *os.File, title string) func() {
	if t, err := windows.UTF16PtrFromString(title); err == nil {
		procSetConsoleTitleW.Call(uintptr(unsafe.Pointer(t)))
	}
	hwnd, _, _ := procGetConsoleWindow.Call()
	class := make([]uint16, 64)
	if hwnd == 0 || !windows.IsWindowVisible(windows.HWND(hwnd)) {
		return func() {}
	}
	if n, err := windows.GetClassName(windows.HWND(hwnd), &class[0], int32(len(class))); err != nil || windows.UTF16ToString(class[:n]) != "ConsoleWindowClass" {
		return func() {}
	}
	growWindow(windows.Handle(out.Fd()), 110, 35)
	menu, _, _ := procGetSystemMenu.Call(hwnd, 0)
	if menu == 0 {
		return func() {}
	}
	procEnableMenuItem.Call(menu, scClose, mfByCommand|mfGrayed)
	return func() { procEnableMenuItem.Call(menu, scClose, mfByCommand|mfEnabled) }
}

// growWindow enlarges the console window to at least cols x rows cells, within what the
// screen can show. It never shrinks the window and does not touch saved console settings.
func growWindow(h windows.Handle, cols, rows int16) {
	var info windows.ConsoleScreenBufferInfo
	if windows.GetConsoleScreenBufferInfo(h, &info) != nil {
		return
	}
	largest, _, _ := procGetLargestConsoleWindowSize.Call(uintptr(h))
	win := info.Window
	curW, curH := win.Right-win.Left+1, win.Bottom-win.Top+1
	w := max(curW, min(cols, int16(largest&0xFFFF)))
	ht := max(curH, min(rows, int16(largest>>16&0xFFFF)))
	if w == curW && ht == curH {
		return
	}
	size := info.Size
	if size.X < w || size.Y < ht {
		size = windows.Coord{X: max(size.X, w), Y: max(size.Y, ht)}
		// COORD is passed by value: X in the low word, Y in the high word.
		if r, _, _ := procSetConsoleScreenBufferSize.Call(uintptr(h), uintptr(uint16(size.X))|uintptr(uint16(size.Y))<<16); r == 0 {
			return
		}
	}
	left, top := min(win.Left, size.X-w), min(win.Top, size.Y-ht)
	rect := windows.SmallRect{Left: left, Top: top, Right: left + w - 1, Bottom: top + ht - 1}
	procSetConsoleWindowInfo.Call(uintptr(h), 1, uintptr(unsafe.Pointer(&rect)))
}

// windowSize is the visible console area in cells.
func windowSize(out *os.File) (int, int) {
	var info windows.ConsoleScreenBufferInfo
	if windows.GetConsoleScreenBufferInfo(windows.Handle(out.Fd()), &info) != nil {
		return 80, 24
	}
	return int(info.Window.Right-info.Window.Left) + 1, int(info.Window.Bottom-info.Window.Top) + 1
}

// claimMonitor opens monitor.lock without sharing and keeps it open for the life of the
// process, however it ends. The worker treats a lock it can open as a monitor that is gone.
func claimMonitor(path string) error {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	for i := 0; ; i++ {
		_, err = windows.CreateFile(name, windows.GENERIC_READ, 0, nil, windows.OPEN_ALWAYS, windows.FILE_ATTRIBUTE_NORMAL, 0)
		if err == nil {
			return nil
		}
		if !errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
			return err
		}
		if i == 20 {
			return errMonitorBusy
		}
		time.Sleep(100 * time.Millisecond) // the worker probes the lock for a moment
	}
}

// saveCategories atomically replaces categories.json with the operator's choice.
// Only the worker applies it (Sync-Categories in WindowsUpdate.ps1).
func saveCategories(dir string, keys []string) error {
	if keys == nil {
		keys = []string{}
	}
	data, err := json.Marshal(struct{ Categories []string }{keys})
	if err != nil {
		return err
	}
	suffix := make([]byte, 16)
	if _, err := rand.Read(suffix); err != nil {
		return err
	}
	tmp := filepath.Join(dir, "categories."+hex.EncodeToString(suffix)+".tmp")
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	from, _ := windows.UTF16PtrFromString(tmp)
	to, _ := windows.UTF16PtrFromString(filepath.Join(dir, "categories.json"))
	for i := 0; i < 10; i++ {
		if err = windows.MoveFileEx(from, to, windows.MOVEFILE_REPLACE_EXISTING|windows.MOVEFILE_WRITE_THROUGH); err == nil {
			return nil
		}
		time.Sleep(50 * time.Millisecond) // the worker may be reading the previous choice
	}
	os.Remove(tmp)
	return err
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

// waitEnter blocks until Enter is pressed on the console.
func waitEnter() {
	in := windows.Handle(os.Stdin.Fd())
	var mode uint32
	if windows.GetConsoleMode(in, &mode) != nil {
		return
	}
	windows.SetConsoleMode(in, mode&^(windows.ENABLE_LINE_INPUT|windows.ENABLE_ECHO_INPUT))
	defer windows.SetConsoleMode(in, mode)
	windows.FlushConsoleInputBuffer(in)
	buf := make([]byte, 64)
	for {
		n, err := os.Stdin.Read(buf)
		if err != nil || bytes.ContainsAny(buf[:n], "\r\n") {
			return
		}
	}
}
