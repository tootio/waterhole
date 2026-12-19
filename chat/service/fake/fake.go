// Package fake is a chat service for tests.
package fake

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"sync"

	"github.com/tootio/waterhole/chat/service"
)

// Provider signs in as whatever Answer.Code says.
type Provider struct {
	mu        sync.Mutex
	Sessions  map[string]*Session // by account name
	SignedOut []string            // secrets
	// For the next session that gets opened.
	PrepareError error
	SignOutError error
	// While an account is being signed out.
	SigningOut func()
}

func New() *Provider { return &Provider{Sessions: map[string]*Session{}} }

func (p *Provider) Begin(_ context.Context, req service.LoginRequest) (service.Challenge, error) {
	return service.Challenge{Method: service.MethodBrowser, URL: "https://" + req.Server + "/login", State: "state", Pending: []byte(req.Server)}, nil
}

// Finish signs in as whoever the code says. A "person" uses the account in an app.
func (p *Provider) Finish(ctx context.Context, pending []byte, answer service.Answer, identity service.IdentityFunc) (service.SignedIn, error) {
	if answer.Code == "" {
		return service.SignedIn{}, service.ErrWaiting
	}
	if strings.HasPrefix(answer.Code, "person") {
		if known, err := identity(ctx, answer.Code); err != nil {
			return service.SignedIn{}, err
		} else if known == nil {
			return service.SignedIn{}, service.NewError(service.Refused, "Already used in an app.")
		}
	}
	return service.SignedIn{Name: answer.Code, Server: string(pending), Secret: []byte("secret of " + answer.Code)}, nil
}

func (p *Provider) SignOut(_ context.Context, secret []byte) error {
	if p.SigningOut != nil {
		p.SigningOut()
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.SignOutError != nil {
		return p.SignOutError
	}
	p.SignedOut = append(p.SignedOut, string(secret))
	return nil
}

func (p *Provider) Open(account service.Account, vault service.Vault, listener service.Listener) (service.Session, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	s := &Session{Account: account, Vault: vault, Listener: listener, prepare: p.PrepareError, end: make(chan error, 1),
		Refuse: map[string]string{}, In: map[string]bool{}, Deleted: map[string]bool{}}
	p.PrepareError = nil
	p.Sessions[account.Name] = s
	return s, nil
}

func (p *Provider) Session(name string) *Session {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.Sessions[name]
}

func (p *Provider) HasSignedOut(secret string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Contains(p.SignedOut, secret)
}

type Session struct {
	Account  service.Account
	Vault    service.Vault
	Listener service.Listener
	prepare  error
	end      chan error

	mu sync.Mutex
	// Rooms by what is wrong with them.
	Refuse map[string]string
	In     map[string]bool
	Log    []string
	// While it leaves a room.
	Leaving func()
	// For the next message.
	SendError error
	// For all reactions, until it is nil again.
	ReactError error
	// Events that were deleted, and why we can't know.
	Deleted     map[string]bool
	ExistsError error
	sent        int
}

// End has Run return.
func (s *Session) End(err error) { s.end <- err }

// With is for reading and changing the fields.
func (s *Session) With(do func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	do()
}

func (s *Session) Has(line string) (found bool) {
	s.With(func() { found = slices.Contains(s.Log, line) })
	return
}

func (s *Session) note(format string, args ...any) {
	s.Log = append(s.Log, fmt.Sprintf(format, args...))
}

func (s *Session) Prepare(context.Context) error { return s.prepare }

func (s *Session) Run(ctx context.Context) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case err := <-s.end:
		return err
	}
}

func (s *Session) Check(_ context.Context, room string) (service.Room, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if problem := s.Refuse[room]; problem != "" {
		return service.Room{ID: room}, service.NewError(service.Refused, problem)
	}
	return service.Room{ID: room, Name: "Name of " + room}, nil
}

func (s *Session) Join(_ context.Context, room string) error {
	s.With(func() { s.In[room] = true; s.note("join %s", room) })
	return nil
}

func (s *Session) Leave(ctx context.Context, room string) error {
	if s.Leaving != nil {
		s.Leaving()
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	s.With(func() { delete(s.In, room); s.note("leave %s", room) })
	return nil
}

func (s *Session) Send(_ context.Context, room, key string, message service.Message) (string, error) {
	return s.send("send %s %s %s", room, key, message.Text)
}

func (s *Session) Edit(_ context.Context, room, key, messageID string, message service.Message) (string, error) {
	return s.send("edit %s %s %s", room, messageID, strings.TrimSpace(message.Text+" "+message.URL))
}

func (s *Session) React(_ context.Context, room, key, messageID, emoji string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.ReactError; err != nil {
		return "", err
	}
	s.note("react %s %s %s", room, messageID, emoji)
	return "reaction-" + key, nil
}

func (s *Session) Exists(_ context.Context, _, eventID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.Deleted[eventID], s.ExistsError
}

func (s *Session) send(format string, args ...any) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.SendError; err != nil {
		s.SendError = nil
		return "", err
	}
	s.note(format, args...)
	s.sent++
	return fmt.Sprintf("message-%d", s.sent), nil
}

func (s *Session) Remove(_ context.Context, room, _, messageID string) error {
	_, err := s.send("remove %s %s", room, messageID)
	return err
}
