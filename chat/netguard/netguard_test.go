package netguard

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"testing"
)

func TestAllowed(t *testing.T) {
	// The same list as in test/clients/ssrf_guard_test.rb.
	data, err := os.ReadFile("../../test/fixtures/files/addresses.json")
	if err != nil {
		t.Fatal(err)
	}
	var lists struct{ Allowed, Refused []string }
	if err := json.Unmarshal(data, &lists); err != nil {
		t.Fatal(err)
	}
	if len(lists.Allowed) == 0 || len(lists.Refused) == 0 {
		t.Fatal("the lists are empty")
	}
	for _, address := range lists.Allowed {
		if !Allowed(netip.MustParseAddr(address)) {
			t.Errorf("%s should be allowed", address)
		}
	}
	for _, address := range lists.Refused {
		if Allowed(netip.MustParseAddr(address)) {
			t.Errorf("%s should be refused", address)
		}
	}
	if Allowed(netip.Addr{}) {
		t.Error("no address should be refused")
	}
	if Allowed(netip.MustParseAddr("fe80::1%eth0")) {
		t.Error("a zone should not help")
	}
}

func TestControlChecksThePort(t *testing.T) {
	for address, ok := range map[string]bool{"8.8.8.8:443": true, "8.8.8.8:8448": true, "8.8.8.8:22": false, "10.0.0.1:443": false, "[::1]:443": false} {
		if err := control("tcp", address, nil); (err == nil) != ok {
			t.Errorf("%s: %v", address, err)
		}
	}
}

func TestClient(t *testing.T) {
	server := httptest.NewTLSServer(http.NotFoundHandler())
	defer server.Close()
	if _, err := Client(false).Get(server.URL); !errors.Is(err, ErrBlocked) {
		t.Errorf("a server on this machine should be blocked, got %v", err)
	}
	if _, err := Client(false).Get("http://example.org/"); !errors.Is(err, ErrBlocked) {
		t.Errorf("http should be blocked, got %v", err)
	}
	redirecting := httptest.NewServer(http.RedirectHandler("http://127.0.0.1:1/", http.StatusFound))
	defer redirecting.Close()
	res, err := Client(true).Get(redirecting.URL)
	if err != nil || res.StatusCode != http.StatusFound {
		t.Errorf("redirects should not be followed, got %v %v", res, err)
	}
}
