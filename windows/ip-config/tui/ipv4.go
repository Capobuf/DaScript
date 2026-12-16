package main

import (
	"errors"
	"fmt"
	"math/bits"
	"net/netip"
	"strconv"
	"strings"
	"time"
)

// nic is one network interface as the backend reports it. Address is the IPv4 in CIDR
// form, "" when the interface has none.
type nic struct {
	ID, Name, Description, MAC, Speed string
	Virtual, Wireless                 bool
	Status                            string // Up, Disconnected, Disabled, Unknown
	DHCP                              bool
	Address, Gateway                  string
	Extra                             []string // further addresses and gateways: a manual apply replaces them
	DNSAuto                           bool
	DNS                               []string
	DHCPServer                        string
	LeaseObtained, LeaseExpires       time.Time
	WaitingSince                      time.Time // DHCP enabled with link up and no lease yet
	Remote                            []string  // inbound remote sessions through this adapter, e.g. "RDP 192.0.2.5"
}

type snapshot struct {
	Host     string
	Elevated bool      // changes are possible
	ReadAt   time.Time // zero: now
	Adapters []nic
}

// config is a validated configuration ready to be applied to one interface.
type config struct {
	DHCP    bool
	Address netip.Prefix // manual only
	Gateway netip.Addr   // optional: invalid when there is none
	DNSAuto bool
	DNS     []netip.Addr
}

// profile is an entry of the list. A template holds only the start of an address
// and the prefix proposed when the operator does not type one.
type profile struct {
	Name     string   `json:"name"`
	Template bool     `json:"template,omitempty"`
	DHCP     bool     `json:"dhcp,omitempty"`
	Address  string   `json:"address,omitempty"`
	Prefix   int      `json:"prefix,omitempty"`
	Gateway  string   `json:"gateway,omitempty"`
	DNSAuto  bool     `json:"dnsAuto,omitempty"`
	DNS      []string `json:"dns,omitempty"`
}

var apipa = netip.MustParsePrefix("169.254.0.0/16")

func isAPIPA(cidr string) bool {
	p, err := netip.ParsePrefix(cidr)
	return err == nil && apipa.Contains(p.Addr())
}

// parseIPv4 accepts a dotted IPv4 that can be configured on an interface or used as DNS
// server; loopback is left to the caller (valid for DNS, not for an interface).
func parseIPv4(s string) (netip.Addr, error) {
	a, err := netip.ParseAddr(strings.TrimSpace(s))
	if err != nil || !a.Is4() {
		return netip.Addr{}, fmt.Errorf("«%s» non è un indirizzo IPv4", strings.TrimSpace(s))
	}
	switch first := a.As4()[0]; {
	case first == 0:
		return netip.Addr{}, fmt.Errorf("%s: 0.x.x.x è riservato", a)
	case a.IsMulticast():
		return netip.Addr{}, fmt.Errorf("%s è multicast", a)
	case first >= 240:
		return netip.Addr{}, fmt.Errorf("%s è riservato", a)
	}
	return a, nil
}

// parsePrefixLength reads "24" or a contiguous mask such as "255.255.255.0".
func parsePrefixLength(s string) (int, error) {
	if !strings.Contains(s, ".") {
		n, err := strconv.Atoi(s)
		if err != nil || n < 1 || n > 32 {
			return 0, fmt.Errorf("prefisso «/%s» non valido: 1-32", s)
		}
		return n, nil
	}
	a, err := netip.ParseAddr(s)
	if err != nil || !a.Is4() {
		return 0, fmt.Errorf("maschera «%s» non valida", s)
	}
	b := a.As4()
	m := uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
	n := bits.LeadingZeros32(^m)
	if n == 0 || bits.TrailingZeros32(m) != 32-n {
		return 0, fmt.Errorf("maschera «%s» non valida", s)
	}
	return n, nil
}

// parseAddress reads "a.b.c.d", "a.b.c.d/24" or "a.b.c.d/255.255.255.0"; without a
// suffix the proposed prefix applies.
func parseAddress(s string, proposed int) (netip.Prefix, error) {
	host, suffix, hasSuffix := strings.Cut(strings.TrimSpace(s), "/")
	if host == "" {
		return netip.Prefix{}, errors.New("indirizzo mancante")
	}
	ip, err := parseIPv4(host)
	if err != nil {
		return netip.Prefix{}, err
	}
	if ip.IsLoopback() {
		return netip.Prefix{}, fmt.Errorf("%s è loopback", ip)
	}
	n := proposed
	if hasSuffix {
		if n, err = parsePrefixLength(suffix); err != nil {
			return netip.Prefix{}, err
		}
	}
	if n < 1 || n > 32 {
		return netip.Prefix{}, errors.New("prefisso mancante: aggiungere ad esempio /24")
	}
	p := netip.PrefixFrom(ip, n)
	if n <= 30 { // /31 and /32 have no network or broadcast address
		switch ip {
		case p.Masked().Addr():
			return netip.Prefix{}, fmt.Errorf("%s è l'indirizzo di rete di %s", ip, p.Masked())
		case broadcast(p):
			return netip.Prefix{}, fmt.Errorf("%s è l'indirizzo di broadcast di %s", ip, p.Masked())
		}
	}
	return p, nil
}

func broadcast(p netip.Prefix) netip.Addr {
	b := p.Masked().Addr().As4()
	host := ^uint32(0) >> p.Bits()
	for i := range 4 {
		b[i] |= byte(host >> (24 - 8*i))
	}
	return netip.AddrFrom4(b)
}

func mask(bits int) string {
	m := ^uint32(0) << (32 - bits)
	return netip.AddrFrom4([4]byte{byte(m >> 24), byte(m >> 16), byte(m >> 8), byte(m)}).String()
}

// parseGateway: empty means no gateway (direct link).
func parseGateway(s string, p netip.Prefix) (netip.Addr, error) {
	if strings.TrimSpace(s) == "" {
		return netip.Addr{}, nil
	}
	gw, err := parseIPv4(s)
	switch {
	case err != nil:
		return netip.Addr{}, err
	case gw.IsLoopback():
		return netip.Addr{}, fmt.Errorf("%s è loopback", gw)
	case !p.Contains(gw):
		return netip.Addr{}, fmt.Errorf("%s è fuori da %s", gw, p.Masked())
	case gw == p.Addr():
		return netip.Addr{}, errors.New("coincide con l'indirizzo")
	case p.Bits() <= 30 && (gw == p.Masked().Addr() || gw == broadcast(p)):
		return netip.Addr{}, fmt.Errorf("%s è l'indirizzo di rete o di broadcast", gw)
	}
	return gw, nil
}

// parseDNS reads servers separated by commas, semicolons or spaces.
func parseDNS(s string) ([]netip.Addr, error) {
	var out []netip.Addr
	for _, f := range strings.FieldsFunc(s, func(r rune) bool { return r == ',' || r == ';' || r == ' ' }) {
		a, err := parseIPv4(f)
		if err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, nil
}

func addrList(as []netip.Addr) []string {
	out := make([]string, len(as))
	for i, a := range as {
		out[i] = a.String()
	}
	return out
}

// describe is the one-line summary used to compare the adapter with the draft.
func describe(dhcp bool, addr, gw string, dnsAuto bool, dns []string) string {
	ip := "DHCP"
	if !dhcp {
		ip = "manuale " + orNone(addr)
	} else if addr != "" {
		ip += " (" + addr + ")"
	}
	d := "DNS automatici"
	if !dnsAuto {
		d = "DNS " + orNone(strings.Join(dns, ", "))
	}
	if dhcp {
		return ip + " · " + d
	}
	return ip + " · gateway " + orNone(gw) + " · " + d
}

func (c config) describe() string {
	gw := ""
	if c.Gateway.IsValid() {
		gw = c.Gateway.String()
	}
	addr := ""
	if !c.DHCP {
		addr = c.Address.String()
	}
	return describe(c.DHCP, addr, gw, c.DNSAuto, addrList(c.DNS))
}

func (n *nic) describe() string {
	return describe(n.DHCP, n.Address, n.Gateway, n.DNSAuto, n.DNS)
}

func orNone(s string) string {
	if s == "" {
		return "nessuno"
	}
	return s
}

func (n *nic) leased() bool {
	return n.DHCP && n.DHCPServer != "" && n.Address != "" && !isAPIPA(n.Address)
}
