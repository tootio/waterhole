package matrix

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/tootio/waterhole/chat/netguard"
	"github.com/tootio/waterhole/chat/service"
)

// The answers looked for here are a few lines long.
const maxLookup = 64 << 10

var domain = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$`)

// homeserver finds out where the API is, from what people know: "example.org", as
// in @me:example.org.
func (p *Provider) homeserver(ctx context.Context, input string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	input = strings.ToLower(strings.TrimSpace(input))
	// Someone may enter the whole account.
	if strings.HasPrefix(input, "@") {
		_, input, _ = strings.Cut(input, ":")
	}
	candidate := ""
	if strings.Contains(input, "://") {
		candidate = p.baseURL(input)
	} else if own := p.baseURL("https://" + input); own != "" {
		candidate = own
		var known struct {
			Homeserver struct {
				BaseURL string `json:"base_url"`
			} `json:"m.homeserver"`
		}
		if p.lookup(ctx, p.following(), own+"/.well-known/matrix/client", &known) == nil {
			if told := p.baseURL(known.Homeserver.BaseURL); told != "" {
				candidate = told
			}
		}
	}
	none := service.NewError(service.Refused, "There is no Matrix homeserver at "+cut(input, 100)+".")
	if candidate == "" {
		return "", none
	}
	var versions struct {
		Versions []string `json:"versions"`
	}
	err := p.lookup(ctx, p.http, candidate+"/_matrix/client/versions", &versions)
	if errors.Is(err, netguard.ErrBlocked) {
		return "", service.NewError(service.Refused, cut(input, 100)+" is not on the public internet.")
	} else if err != nil || len(versions.Versions) == 0 {
		return "", none
	}
	return candidate, nil
}

// baseURL is scheme://host[:port], if it is one we connect to.
func (p *Provider) baseURL(input string) string {
	u, err := url.Parse(strings.ToLower(strings.TrimSpace(input)))
	if err != nil || u.User != nil || strings.Trim(u.Path, "/") != "" || u.RawQuery != "" || u.Fragment != "" {
		return ""
	}
	if p.local && u.Scheme == "http" && (u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1") {
		return "http://" + u.Host
	}
	if u.Scheme != "https" || !domain.MatchString(u.Hostname()) {
		return ""
	}
	switch u.Port() {
	case "", "443":
		return "https://" + u.Hostname()
	case "8448":
		return "https://" + u.Host
	}
	return ""
}

// webURL is for pages the owner's browser is sent to. The homeserver says which,
// so it could be anything.
func (p *Provider) webURL(input string) bool {
	u, err := url.Parse(input)
	return err == nil && u.Host != "" && (u.Scheme == "https" || p.local && u.Scheme == "http")
}

// following is a client for an address that is often elsewhere: many domains send
// everything on to www. It carries no tokens, and each connection on the way is
// checked as usual (netguard).
func (p *Provider) following() *http.Client {
	client := *p.http
	client.CheckRedirect = func(_ *http.Request, via []*http.Request) error {
		if len(via) > 3 {
			return errors.New("too many redirects")
		}
		return nil
	}
	return &client
}

func (p *Provider) lookup(ctx context.Context, client *http.Client, url string, into any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", p.userAgent())
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return errors.New(res.Status)
	}
	return json.NewDecoder(io.LimitReader(res.Body, maxLookup)).Decode(into)
}

func cut(text string, length int) string {
	runes := []rune(text)
	if len(runes) <= length {
		return text
	}
	return string(runes[:length-1]) + "…"
}
