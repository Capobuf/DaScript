package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// settings are kept per user between runs: profiles, the preferred adapter and the list
// option. Nothing here touches the network or Windows priorities.
type settings struct {
	Preferred     string    `json:"preferredAdapter,omitempty"`     // interface GUID
	PreferredName string    `json:"preferredAdapterName,omitempty"` // shown while the adapter is absent
	ShowVirtual   bool      `json:"showVirtualAdapters,omitempty"`
	Profiles      []profile `json:"profiles"`
}

// defaultProfiles is the list on first use. Templates propose /24: a starting point the
// operator can change, not a constraint on the subnet.
func defaultProfiles() []profile {
	return []profile{
		{Name: "DHCP + DNS automatici", DHCP: true, DNSAuto: true},
		{Name: "192.168.x.x", Template: true, Address: "192.168.", Prefix: 24},
		{Name: "172.16.x.x", Template: true, Address: "172.16.", Prefix: 24},
		{Name: "10.0.x.x", Template: true, Address: "10.0.", Prefix: 24},
	}
}

// settingsPath is %LOCALAPPDATA%\DaScript\IPConfig\settings.json.
func settingsPath() (string, error) {
	dir, err := os.UserCacheDir() // %LocalAppData% on Windows
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "DaScript", "IPConfig", "settings.json"), nil
}

// store writes the settings file; one that could not be read at start is never overwritten.
type store struct {
	path   string
	broken error
}

// loadSettings returns the defaults when the file does not exist yet. When it exists but
// cannot be used the defaults come back with the error, and the store refuses to write.
func loadSettings(path string) (settings, *store, error) {
	st := &store{path: path}
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return settings{Profiles: defaultProfiles()}, st, nil
	}
	var s settings
	if err == nil {
		err = json.Unmarshal(b, &s)
	}
	if err == nil {
		err = checkProfiles(s.Profiles)
	}
	if err != nil {
		st.broken = fmt.Errorf("%s illeggibile (%v): non viene sovrascritto", path, err)
		return settings{Profiles: defaultProfiles()}, st, st.broken
	}
	return s, st, nil
}

func (st *store) save(s settings) error {
	if st.broken != nil {
		return st.broken
	}
	if s.Profiles == nil {
		s.Profiles = []profile{} // an empty list stays empty: deleted templates are not recreated
	}
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(st.path), 0o755); err != nil {
		return err
	}
	// Written aside and renamed, so an interrupted write never leaves a truncated file.
	tmp := st.path + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, st.path)
}

// check applies the rules of the form to a profile read from a file.
func (p profile) check() error {
	if strings.TrimSpace(p.Name) == "" {
		return errors.New("profilo senza nome")
	}
	switch {
	case p.Template:
		if p.Prefix < 1 || p.Prefix > 32 || strings.Trim(p.Address, "0123456789.") != "" {
			return fmt.Errorf("modello «%s» non valido", p.Name)
		}
	case !p.DHCP:
		a, err := parseAddress(p.Address, 0)
		if err == nil {
			_, err = parseGateway(p.Gateway, a)
		}
		if err != nil {
			return fmt.Errorf("«%s»: %w", p.Name, err)
		}
	}
	if _, err := parseDNS(strings.Join(p.DNS, ",")); err != nil {
		return fmt.Errorf("«%s»: DNS: %w", p.Name, err)
	}
	return nil
}

func checkProfiles(ps []profile) error {
	for _, p := range ps {
		if err := p.check(); err != nil {
			return err
		}
	}
	return nil
}

// exportProfiles writes the profiles to a new file; an existing file is left alone.
func exportProfiles(path string, ps []profile) error {
	b, err := json.MarshalIndent(struct {
		Profiles []profile `json:"profiles"`
	}{ps}, "", "  ")
	if err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if errors.Is(err, os.ErrExist) {
		return errors.New("il file esiste già: indicare un altro nome")
	}
	if err != nil {
		return err
	}
	_, err = f.Write(append(b, '\n'))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// importProfiles reads a file written by exportProfiles (or settings.json itself).
func importProfiles(path string) ([]profile, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var f struct {
		Profiles []profile `json:"profiles"`
	}
	if err := json.Unmarshal(b, &f); err != nil {
		return nil, fmt.Errorf("file non valido: %w", err)
	}
	return f.Profiles, nil
}
