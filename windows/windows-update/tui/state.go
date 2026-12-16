package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"time"

	"golang.org/x/sys/windows"
)

// wuState mirrors the state.json written by WindowsUpdate.ps1 (Save-State). Read-only here.
type wuState struct {
	RunId, Status, Phase, Message string
	UpdatedUtc, StartedUtc        string
	Machine                       wuMachine
	IsServer                      bool
	AvailableCategories           []wuCategory
	Categories                    []string
	EmptyScans, Reboots           int
	RebootCommitted               bool
	ActiveOperation               string
	Progress                      *wuProgress
	StopRequested                 bool
	StopReason                    string
	Windows11UpgradeStatus        string
	Queue, Skipped                []wuItem
	Installed, Failures           []wuItem
	Events                        []wuEvent
	LastError, CleanupError       string
}

type wuMachine struct{ Host, IPv4, MAC, Edition, Release, Build string }

type wuCategory struct{ Key, Label string }

// wuProgress is the update being downloaded or installed; Percent is WUA's own value, if any.
type wuProgress struct {
	Title, KB    string
	Index, Count int
	Percent      *float64
}

type wuItem struct {
	Id, Title, KB, Category, Reason, Stage string
	Attempts                               int
	Resolved                               bool
}

type wuEvent struct {
	Seq                  int
	Time, Level, Message string
}

var terminalStates = map[string]bool{
	"Completed": true, "CompletedWithExclusions": true, "CompletedWithErrors": true, "Blocked": true, "Stopped": true,
}

func (s *wuState) openFailures() []wuItem {
	var open []wuItem
	for _, f := range s.Failures {
		if !f.Resolved {
			open = append(open, f)
		}
	}
	return open
}

func parseTime(s string) (time.Time, bool) {
	t, err := time.Parse(time.RFC3339Nano, s)
	return t, err == nil
}

// readState opens the file with FILE_SHARE_DELETE so the worker's atomic
// File.Replace never fails because the monitor is reading.
func readState(path string) (*wuState, error) {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: path, Err: err}
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	data, err := io.ReadAll(f)
	if err != nil {
		return nil, err
	}
	var st wuState
	if err := json.Unmarshal(bytes.TrimPrefix(data, []byte("\xef\xbb\xbf")), &st); err != nil {
		return nil, err
	}
	return &st, nil
}
