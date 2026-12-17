// Package netguard keeps connections to hosts that instance owners name out of
// this deployment's own network. The Go twin of app/clients/ssrf_guard.rb; both
// are tested with test/fixtures/files/addresses.json.
package netguard

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"syscall"
	"time"
)

var ErrBlocked = errors.New("not on the public internet")

// See the Ruby side for what each of them is.
var reserved = prefixes(
	"0.0.0.0/8", "100.64.0.0/10", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24",
	"198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",

	"::/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001::/32", "2001:10::/28", "2001:20::/28",
	"2001:db8::/32", "2002::/16", "fc00::/7", "3fff::/20", "ff00::/8",
)

var nat64 = netip.MustParsePrefix("64:ff9b::/96")

func prefixes(list ...string) []netip.Prefix {
	out := make([]netip.Prefix, len(list))
	for i, s := range list {
		out[i] = netip.MustParsePrefix(s)
	}
	return out
}

// Allowed tells whether address is on the public internet.
func Allowed(address netip.Addr) bool {
	address = address.WithZone("").Unmap()
	// NAT64 carries an IPv4 address in its last four bytes.
	if nat64.Contains(address) {
		b := address.As16()
		address = netip.AddrFrom4([4]byte(b[12:]))
	}
	if !address.IsValid() || address.IsPrivate() || address.IsLoopback() || address.IsLinkLocalUnicast() {
		return false
	}
	for _, prefix := range reserved {
		if prefix.Contains(address) {
			return false
		}
	}
	return true
}

// Ports a homeserver and its login service are at. Probing others for people is
// not a service we offer.
func portAllowed(port uint16) bool { return port == 443 || port == 8448 }

// control runs once the name is resolved and right before connecting, so a name
// can't resolve to something else in between.
func control(_, address string, _ syscall.RawConn) error {
	target, err := netip.ParseAddrPort(address)
	if err != nil {
		return err
	}
	if !Allowed(target.Addr()) || !portAllowed(target.Port()) {
		return fmt.Errorf("%s: %w", target, ErrBlocked)
	}
	return nil
}

type httpsOnly struct{ next http.RoundTripper }

func (t httpsOnly) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.URL.Scheme != "https" {
		return nil, fmt.Errorf("%s: not https: %w", req.URL.Host, ErrBlocked)
	}
	return t.next.RoundTrip(req)
}

// Client follows no redirects. local allows everything, for a homeserver on
// one's own machine in development and tests.
func Client(local bool) *http.Client {
	dialer := &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}
	if !local {
		dialer.Control = control
	}
	transport := &http.Transport{
		// No Proxy: it would connect for us, past the check.
		DialContext:            dialer.DialContext,
		TLSHandshakeTimeout:    10 * time.Second,
		ForceAttemptHTTP2:      true,
		MaxIdleConnsPerHost:    4,
		IdleConnTimeout:        90 * time.Second,
		MaxResponseHeaderBytes: 64 << 10,
	}
	client := &http.Client{
		Transport: transport,
		// A long poll takes 30 seconds. This is for a server that keeps trickling.
		Timeout:       90 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	if !local {
		client.Transport = httpsOnly{transport}
	}
	return client
}
