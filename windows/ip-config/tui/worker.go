package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/windows"
)

const (
	readTimeout = 30 * time.Second
	opTimeout   = 3 * time.Minute // a renew waits for the DHCP server
)

// worker is IPConfig.ps1 -Serve, started once and kept: one JSON request per line on its
// standard input, one JSON answer per line on its standard output.
type worker struct {
	script string
	mu     sync.Mutex
	p      *proc
}

type proc struct {
	cmd   *exec.Cmd
	stdin io.WriteCloser
	lines chan []byte
	exit  error // why the process ended; set before lines is closed
}

type request struct {
	Op      string   `json:"op"`
	ID      string   `json:"id,omitempty"`
	MAC     string   `json:"mac"`
	DHCP    bool     `json:"dhcp"`
	Address string   `json:"address,omitempty"`
	Prefix  int      `json:"prefix,omitempty"`
	Mask    string   `json:"mask,omitempty"`
	Gateway string   `json:"gateway,omitempty"`
	DNSAuto bool     `json:"dnsAuto"`
	DNS     []string `json:"dns"`
}

func (w *worker) start() (*proc, error) {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(filepath.Join(sys, `WindowsPowerShell\v1.0\powershell.exe`),
		"-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", w.script, "-Serve")
	// Its own hidden console: nothing it prints can reach the screen, and console keys are not sent to it.
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("avvio di Windows PowerShell non riuscito: %w", err)
	}
	p := &proc{cmd: cmd, stdin: stdin, lines: make(chan []byte)}
	go func() {
		sc := bufio.NewScanner(stdout)
		sc.Buffer(nil, 16<<20)
		for sc.Scan() {
			p.lines <- bytes.Clone(sc.Bytes())
		}
		err := cmd.Wait()
		msg := strings.Join(strings.Fields(stderr.String()), " ")
		if len(msg) > 400 {
			msg = msg[:400] + "..."
		}
		p.exit = fmt.Errorf("Windows PowerShell terminato (%v) %s", err, msg)
		close(p.lines)
	}()
	return p, nil
}

func (w *worker) kill() {
	p := w.p
	w.p = nil
	_ = p.cmd.Process.Kill()
	go func() {
		for range p.lines { // lets the reader end
		}
	}()
}

// call sends one request and waits for its answer; state receives the "state" of the answer.
// A worker that ended or did not answer in time is started again by the next call.
func (w *worker) call(req request, timeout time.Duration, state any) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.p == nil {
		p, err := w.start()
		if err != nil {
			return err
		}
		w.p = p
	}
	p := w.p
	b, err := json.Marshal(req)
	if err != nil {
		return err
	}
	if _, err := p.stdin.Write(append(b, '\n')); err != nil {
		w.kill()
		return fmt.Errorf("Windows PowerShell non raggiungibile: %w", err)
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		select {
		case line, ok := <-p.lines:
			if !ok {
				w.p = nil
				return p.exit
			}
			var a struct {
				OK    bool
				Error string
				State json.RawMessage
			}
			if !bytes.HasPrefix(line, []byte(`{"ok":`)) || json.Unmarshal(line, &a) != nil {
				continue // other output of PowerShell, not an answer
			}
			if !a.OK {
				return errors.New(a.Error)
			}
			if state != nil {
				return json.Unmarshal(a.State, state)
			}
			return nil
		case <-timer.C:
			w.kill()
			return fmt.Errorf("nessuna risposta da Windows PowerShell entro %s: esito sconosciuto", timeout)
		}
	}
}

// wireState is the "read" answer of IPConfig.ps1.
type wireState struct {
	Host     string
	Elevated bool
	Adapters []wireNIC
}

type wireNIC struct {
	ID, Name, Description, MAC, Speed, Status string
	Virtual, Wireless, DHCP, DNSAuto          bool
	Addresses                                 []wireAddress
	Gateways, DNS, Remote                     []string
	DHCPServer                                string
	LeaseObtained, LeaseExpires               time.Time
}

type wireAddress struct{ CIDR, Origin string }

// live is the backend of this PC. A poller keeps the last read, so the screen never waits
// for PowerShell; every operation rereads before it returns.
type live struct {
	w        *worker
	mu       sync.Mutex
	snap     snapshot
	err      error
	since    map[string]time.Time // first read with link, DHCP on and no lease: the wait shown
	released map[string]bool      // lease released here: Windows does not ask again until a renew
	nudge    chan struct{}
}

// newLive starts the worker and reads once: without a first read there is nothing to show.
func newLive(script string) (*live, error) {
	l := &live{w: &worker{script: script}, since: map[string]time.Time{}, released: map[string]bool{}, nudge: make(chan struct{}, 1)}
	l.read()
	if l.err != nil {
		return nil, l.err
	}
	go func() {
		for {
			select {
			case <-time.After(time.Second):
			case <-l.nudge:
			}
			l.read()
		}
	}()
	return l, nil
}

func (l *live) backend() backend {
	return backend{
		load:    l.load,
		apply:   func(id string, c config) error { return l.op("apply", id, &c) },
		release: func(id string) error { return l.op("release", id, nil) },
		renew:   func(id string) error { return l.op("renew", id, nil) },
		enable: func(id string, on bool) error {
			if on {
				return l.op("enable", id, nil)
			}
			return l.op("disable", id, nil)
		},
		refresh: func() {
			select {
			case l.nudge <- struct{}{}:
			default:
			}
		},
	}
}

func (l *live) load() (snapshot, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.snap, l.err
}

func (l *live) read() {
	var w wireState
	err := l.w.call(request{Op: "read"}, readTimeout, &w)
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.err = err; err == nil {
		l.snap = l.convert(w, clock())
	}
}

// op changes the adapter identified by its GUID and by the MAC last read; the worker checks
// both again, with the rights, before any change.
func (l *live) op(op, id string, c *config) error {
	l.mu.Lock()
	var mac string
	found := false
	for _, n := range l.snap.Adapters {
		if n.ID == id {
			mac, found = n.MAC, true
		}
	}
	l.mu.Unlock()
	if !found {
		return errors.New("scheda non presente")
	}
	req := request{Op: op, ID: id, MAC: mac}
	if c != nil {
		req.DHCP, req.DNSAuto, req.DNS = c.DHCP, c.DNSAuto, addrList(c.DNS)
		if !c.DHCP {
			req.Address, req.Prefix, req.Mask = c.Address.Addr().String(), c.Address.Bits(), mask(c.Address.Bits())
			if c.Gateway.IsValid() {
				req.Gateway = c.Gateway.String()
			}
		}
	}
	err := l.w.call(req, opTimeout, nil)
	l.mu.Lock()
	if op == "release" && err == nil {
		l.released[id] = true
	} else if op != "release" {
		delete(l.released, id)
	}
	l.mu.Unlock()
	l.read()
	return err
}

// convert maps the worker answer to the adapters shown and follows the DHCP waits across reads.
func (l *live) convert(w wireState, now time.Time) snapshot {
	s := snapshot{Host: w.Host, Elevated: w.Elevated, ReadAt: now}
	seen := map[string]bool{}
	for _, a := range w.Adapters {
		n := nic{ID: a.ID, Name: a.Name, Description: a.Description, MAC: a.MAC, Speed: a.Speed,
			Virtual: a.Virtual, Wireless: a.Wireless, Status: "Unknown", DHCP: a.DHCP, DNSAuto: a.DNSAuto, DNS: a.DNS,
			DHCPServer: a.DHCPServer, LeaseObtained: a.LeaseObtained, LeaseExpires: a.LeaseExpires, Remote: a.Remote}
		switch a.Status {
		case "Up", "Disconnected", "Disabled":
			n.Status = a.Status
		}
		n.Address, n.Extra = mainAddress(a.Addresses)
		for i, g := range a.Gateways {
			if i == 0 {
				n.Gateway = g
			} else {
				n.Extra = append(n.Extra, "gateway "+g)
			}
		}
		seen[n.ID] = true
		switch {
		case n.Status != "Up" || !n.DHCP || n.leased():
			delete(l.since, n.ID)
			delete(l.released, n.ID)
		case l.released[n.ID]: // no request until a renew: no wait to show
		default:
			if _, ok := l.since[n.ID]; !ok {
				l.since[n.ID] = now
			}
			n.WaitingSince = l.since[n.ID]
		}
		s.Adapters = append(s.Adapters, n)
	}
	for id := range l.since {
		if !seen[id] {
			delete(l.since, id)
		}
	}
	for id := range l.released {
		if !seen[id] {
			delete(l.released, id)
		}
	}
	return s
}

// mainAddress picks the address shown: from DHCP, else manual, else the first (APIPA). The
// others, APIPA excluded, are extra.
func mainAddress(as []wireAddress) (string, []string) {
	rank := map[string]int{"Dhcp": 2, "Manual": 1}
	best := -1
	for i, a := range as {
		if best < 0 || rank[a.Origin] > rank[as[best].Origin] {
			best = i
		}
	}
	if best < 0 {
		return "", nil
	}
	var extra []string
	for i, a := range as {
		if i != best && !isAPIPA(a.CIDR) {
			extra = append(extra, a.CIDR)
		}
	}
	return as[best].CIDR, extra
}
