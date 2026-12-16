package main

import (
	"errors"
	"slices"
	"sync"
	"time"
)

// Preview: the real screen fed by simulated interfaces. Nothing is elevated, changed or
// written. Addresses and MACs are documentation values (RFC 5737, RFC 7042); the 172.16
// profile only exists to try the search.

// clock is replaced by the tests.
var clock = time.Now

const (
	leaseAfter = 3 * time.Second // a DHCP server answers
	apipaAfter = 8 * time.Second // no answer: Windows autoconfigures 169.254.x.x
)

func previewSettings() settings {
	return settings{Preferred: "usb", Profiles: append(defaultProfiles(),
		profile{Name: "Ufficio (demo)", Address: "198.51.100.20/24", Gateway: "198.51.100.1", DNS: []string{"198.51.100.53", "192.0.2.53"}},
		profile{Name: "Switch (demo)", Address: "172.16.0.10/24"},
		profile{Name: "Stampante (demo)", Address: "192.0.2.10/24"},
	)}
}

type sim struct {
	mu       sync.Mutex
	nics     []nic
	usb      *nic              // the USB adapter while it is unplugged
	server   map[string]string // DHCP server on each link, "" when nobody answers
	lease    map[string]string
	failNext bool
	delay    time.Duration
}

func newPreview() (backend, *sim) {
	now := clock()
	s := &sim{
		delay:  700 * time.Millisecond,
		server: map[string]string{"eth": "192.0.2.1", "wifi": "198.51.100.1"},
		lease:  map[string]string{"eth": "192.0.2.57/24", "wifi": "198.51.100.23/24"},
		nics: []nic{
			{ID: "eth", Name: "Ethernet", Description: "Intel(R) Ethernet Connection I219-LM", MAC: "00-00-5E-00-53-01",
				Speed: "1 Gbps", Status: "Up", DHCP: true, DNSAuto: true, WaitingSince: now.Add(-leaseAfter)},
			{ID: "usb", Name: "Ethernet USB", Description: "Realtek USB GbE Family Controller", MAC: "00-00-5E-00-53-02",
				Speed: "1 Gbps", Status: "Up", DHCP: true, DNSAuto: true, WaitingSince: now},
			{ID: "wifi", Name: "Wi-Fi", Description: "Intel(R) Wi-Fi 6 AX201 160MHz", MAC: "00-00-5E-00-53-03", Wireless: true,
				Speed: "866,7 Mbps", Status: "Up", DHCP: true, DNSAuto: true, WaitingSince: now.Add(-leaseAfter),
				Remote: []string{"RDP 198.51.100.77"}},
			{ID: "eth2", Name: "Ethernet 2", Description: "Intel(R) PRO/1000 PT Dual Port", MAC: "00-00-5E-00-53-04",
				Status: "Disabled", DHCP: true, DNSAuto: true},
			{ID: "vswitch", Name: "vEthernet (Default Switch)", Description: "Hyper-V Virtual Ethernet Adapter", MAC: "00-00-5E-00-53-05",
				Speed: "10 Gbps", Virtual: true, Status: "Up", Address: "203.0.113.1/28"},
			{ID: "vpn", Name: "VPN", Description: "TAP-Windows Adapter V9", MAC: "00-00-5E-00-53-06",
				Virtual: true, Status: "Disconnected", DHCP: true, DNSAuto: true},
		},
	}
	return backend{load: s.load, apply: s.apply, release: s.release, renew: s.renew, enable: s.enable, simulate: s.simulate}, s
}

func (s *sim) load() (snapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.advance(clock())
	out := snapshot{Host: "PC-DEMO", Elevated: true}
	for _, n := range s.nics {
		n.DNS = slices.Clone(n.DNS)
		out.Adapters = append(out.Adapters, n)
	}
	return out, nil
}

// advance plays DHCP on every link that is waiting: a lease where a server answers,
// otherwise an APIPA address while Windows keeps asking.
func (s *sim) advance(now time.Time) {
	for i := range s.nics {
		n := &s.nics[i]
		if n.Status != "Up" || !n.DHCP || n.WaitingSince.IsZero() {
			continue
		}
		waited := now.Sub(n.WaitingSince)
		if srv := s.server[n.ID]; srv != "" && waited >= leaseAfter {
			n.Address, n.Gateway, n.DHCPServer = s.lease[n.ID], srv, srv
			n.LeaseObtained, n.LeaseExpires, n.WaitingSince = now, now.Add(8*time.Hour), time.Time{}
			if n.DNSAuto {
				n.DNS = []string{srv}
			}
		} else if srv == "" && n.Address == "" && waited >= apipaAfter {
			n.Address = "169.254.83.17/16"
		}
	}
}

func (s *sim) find(id string) *nic {
	for i := range s.nics {
		if s.nics[i].ID == id {
			return &s.nics[i]
		}
	}
	return nil
}

// start waits like a real call, then returns the interface or the reason it cannot be changed.
func (s *sim) start(id string) (*nic, error) {
	time.Sleep(s.delay)
	s.mu.Lock()
	n := s.find(id)
	switch {
	case n == nil:
		return nil, errors.New("scheda non presente")
	case n.Status == "Disabled":
		return nil, errors.New("scheda disabilitata")
	case s.failNext:
		s.failNext = false
		return nil, errors.New("errore simulato (Alt+3): nessuna modifica")
	}
	return n, nil
}

func (s *sim) apply(id string, c config) error {
	n, err := s.start(id)
	defer s.mu.Unlock()
	if err != nil {
		return err
	}
	n.DHCP, n.DNSAuto, n.DNS, n.Extra = c.DHCP, c.DNSAuto, addrList(c.DNS), nil
	n.DHCPServer, n.LeaseObtained, n.LeaseExpires, n.WaitingSince = "", time.Time{}, time.Time{}, time.Time{}
	if c.DHCP {
		n.Address, n.Gateway = "", ""
		if n.Status == "Up" {
			n.WaitingSince = clock()
		}
		return nil
	}
	n.Address, n.Gateway = c.Address.String(), ""
	if c.Gateway.IsValid() {
		n.Gateway = c.Gateway.String()
	}
	return nil
}

// release drops the lease: the adapter stays without IPv4 and does not ask again until a renew.
func (s *sim) release(id string) error {
	n, err := s.start(id)
	defer s.mu.Unlock()
	if err != nil {
		return err
	}
	n.Address, n.Gateway, n.DHCPServer = "", "", ""
	n.LeaseObtained, n.LeaseExpires, n.WaitingSince = time.Time{}, time.Time{}, time.Time{}
	if n.DNSAuto {
		n.DNS = nil
	}
	return nil
}

// renew waits for an answer: a lease where a server answers, otherwise an error and APIPA.
func (s *sim) renew(id string) error {
	n, err := s.start(id)
	defer s.mu.Unlock()
	if err != nil {
		return err
	}
	now := clock()
	if s.server[n.ID] == "" {
		n.WaitingSince = now.Add(-apipaAfter)
		s.advance(now)
		return errors.New("nessuna risposta DHCP entro il tempo di attesa")
	}
	n.WaitingSince = now.Add(-leaseAfter)
	s.advance(now)
	return nil
}

// enable turns the adapter on (link up) or off; disabled, it loses what DHCP gave it.
func (s *sim) enable(id string, on bool) error {
	time.Sleep(s.delay)
	s.mu.Lock()
	defer s.mu.Unlock()
	n := s.find(id)
	switch {
	case n == nil:
		return errors.New("scheda non presente")
	case s.failNext:
		s.failNext = false
		return errors.New("errore simulato (Alt+3): nessuna modifica")
	case !on:
		n.Status = "Disabled"
		n.DHCPServer, n.LeaseObtained, n.LeaseExpires, n.WaitingSince = "", time.Time{}, time.Time{}, time.Time{}
		if n.DHCP {
			n.Address, n.Gateway, n.DNS = "", "", nil
		}
	default:
		n.Status = "Up"
		if n.DHCP {
			n.WaitingSince = clock()
		}
	}
	return nil
}

// simulate handles the preview-only keys: Alt+1 cable, Alt+2 USB adapter, Alt+3 next operation fails.
func (s *sim) simulate(key, id string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch key {
	case "alt+1":
		n := s.find(id)
		switch {
		case n == nil:
			return "Simulazione: la scheda selezionata non è presente."
		case n.Status == "Up":
			n.Status = "Disconnected"
			n.DNS, n.DHCPServer, n.LeaseObtained, n.LeaseExpires, n.WaitingSince = nil, "", time.Time{}, time.Time{}, time.Time{}
			if n.DHCP {
				n.Address, n.Gateway = "", ""
			}
			return "Simulazione: cavo scollegato da «" + n.Name + "»."
		case n.Status == "Disconnected":
			n.Status = "Up"
			if n.DHCP {
				n.WaitingSince = clock()
			}
			return "Simulazione: cavo collegato a «" + n.Name + "»."
		}
		return "Simulazione: «" + n.Name + "» è disabilitata."
	case "alt+2":
		if s.usb != nil {
			s.nics = slices.Insert(s.nics, 1, *s.usb)
			s.usb = nil
			if n := &s.nics[1]; n.Status == "Up" && n.DHCP {
				n.Address, n.WaitingSince = "", clock()
			}
			return "Simulazione: scheda USB inserita."
		}
		if i := slices.IndexFunc(s.nics, func(n nic) bool { return n.ID == "usb" }); i >= 0 {
			n := s.nics[i]
			s.usb = &n
			s.nics = slices.Delete(s.nics, i, i+1)
		}
		return "Simulazione: scheda USB rimossa."
	case "alt+3":
		s.failNext = !s.failNext
		if s.failNext {
			return "Simulazione: la prossima operazione fallirà."
		}
		return "Simulazione: errore annullato."
	}
	return ""
}
