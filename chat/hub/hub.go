// Package hub runs the accounts and knows what belongs to whom: logins, accounts,
// channels, messages and events. Independent of the chat service, like Rails.
package hub

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"go.mau.fi/util/dbutil"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

// How long someone has to finish and confirm a sign-in.
const loginTTL = 15 * time.Minute

// How long Rails has to change its mind about an account that went missing there,
// say because a backup is being restored.
const missingGrace = time.Hour

// After this, an account goes even if its homeserver can't be told.
const missingAtMost = 7 * 24 * time.Hour

// How long removing an account may take. It leaves one room after the other.
const removeWithin = 10 * time.Minute

// News tells Rails where to look. Nothing more: it asks for the rest.
type News struct {
	Account store.ID `json:"account,omitzero"`
	Channel store.ID `json:"channel,omitzero"`
	// The account is not in the channel's room any more.
	Lost bool `json:"lost,omitempty"`
}

type Hub struct {
	store     *store.Store
	providers map[string]service.Provider
	news      func(News)
	log       *slog.Logger

	// How long a reaction can be taken back before it decides. Set it before Start.
	UndoWithin time.Duration

	// Ends with the process.
	ctx  context.Context
	stop context.CancelFunc
	work sync.WaitGroup

	mu      sync.Mutex
	running map[store.ID]*runner
	locks   locks
}

// runner is one account at work.
type runner struct {
	session service.Session
	turns   *turns
	// Only one thing at a time that isn't important.
	spare  sync.Mutex
	cancel context.CancelFunc
	done   chan struct{}
}

func New(s *store.Store, providers map[string]service.Provider, news func(News), log *slog.Logger) *Hub {
	ctx, stop := context.WithCancel(context.Background())
	return &Hub{store: s, providers: providers, news: news, log: log, UndoWithin: undoWithin, ctx: ctx, stop: stop, running: map[store.ID]*runner{}}
}

// Start brings back all accounts. It doesn't wait for them to connect.
func (h *Hub) Start(ctx context.Context) error {
	accounts, err := h.store.Accounts(ctx)
	if err != nil {
		return err
	}
	for _, account := range accounts {
		if account.SignedOut {
			continue
		}
		if err := h.run(account); err != nil {
			h.log.Error("can't start account", "account", account.ID, "error", err)
		}
		// What was held when we stopped. It takes a moment to connect, too.
		h.releaseLater(account.ID)
	}
	h.work.Go(h.housekeeping)
	return nil
}

func (h *Hub) Stop() {
	h.stop()
	h.work.Wait()
}

func (h *Hub) lockLogin(id string) func() { return h.locks.lock("login " + id) }
func (h *Hub) lockAccount(provider, name string) func() {
	return h.locks.lock("account " + provider + " " + name)
}

func (h *Hub) Ping(ctx context.Context) error { return h.store.Ping(ctx) }

// --- signing in --------------------------------------------------------------

type Login struct {
	ID        string    `json:"id"`
	Method    string    `json:"method"`
	URL       string    `json:"url,omitempty"`
	State     string    `json:"state,omitempty"`
	Code      string    `json:"code,omitempty"`
	ExpiresAt time.Time `json:"expires_at"`
}

// BeginLogin starts a sign-in. With accountID, it is to sign that one in again.
func (h *Hub) BeginLogin(ctx context.Context, provider string, accountID store.ID, req service.LoginRequest) (Login, error) {
	p, ok := h.providers[provider]
	if !ok {
		return Login{}, service.NewError(service.NotFound, "This chat service is not supported.")
	}
	if !accountID.IsZero() {
		account, err := h.store.Account(ctx, accountID)
		if err != nil {
			return Login{}, gone(err, "This account")
		}
		req.Server = account.Server
	}
	challenge, err := p.Begin(ctx, req)
	if err != nil {
		return Login{}, err
	}
	login := Login{ID: rand.Text(), Method: challenge.Method, URL: challenge.URL, State: challenge.State, Code: challenge.Code,
		ExpiresAt: time.Now().Add(loginTTL).UTC().Truncate(time.Second)}
	return login, h.store.CreateLogin(ctx, store.Login{ID: login.ID, Provider: provider, AccountID: accountID,
		Secret: challenge.Pending, ExpiresAt: login.ExpiresAt})
}

// FinishLogin returns the account's name, for the person to confirm.
// service.ErrWaiting: not there yet.
func (h *Hub) FinishLogin(ctx context.Context, id string, answer service.Answer) (string, error) {
	defer h.lockLogin(id)()
	login, err := h.store.Login(ctx, id)
	if err != nil {
		return "", gone(err, "This sign-in")
	}
	if login.Name != "" {
		return login.Name, nil // asked again, the answer got lost
	}
	provider := h.providers[login.Provider]
	signedIn, err := provider.Finish(ctx, login.Secret, answer, func(ctx context.Context, name string) ([]byte, error) {
		// First, since the advice for an account of an app is to make a new one.
		// Whoever signs a bot in again has only picked the wrong one.
		if err := h.acceptable(ctx, login, name); err != nil {
			return nil, err
		}
		return h.store.Identity(ctx, login.Provider, name)
	})
	if err != nil {
		return "", err
	}
	if err := h.acceptable(ctx, login, signedIn.Name); err != nil {
		h.signOut(login.Provider, signedIn.Secret)
		return "", err
	}
	if err := h.store.FinishLogin(ctx, id, signedIn); err != nil {
		h.signOut(login.Provider, signedIn.Secret)
		return "", err
	}
	return signedIn.Name, nil
}

func (h *Hub) acceptable(ctx context.Context, login store.Login, name string) error {
	if !login.AccountID.IsZero() {
		account, err := h.store.Account(ctx, login.AccountID)
		if err != nil {
			return gone(err, "This account")
		} else if account.Name != name {
			return service.NewError(service.Refused, fmt.Sprintf("This is %s. The bot is %s, so sign in as that.", name, account.Name))
		}
		return nil
	}
	other, err := h.store.AccountNamed(ctx, login.Provider, name)
	if errors.Is(err, store.ErrNotFound) {
		return nil
	} else if err != nil {
		return err
	}
	// One that Rails no longer has is only waiting to be cleared away.
	if other.MissingSince.IsZero() {
		return service.NewError(service.Refused, fmt.Sprintf("%s is already a bot here. Use another account.", name))
	}
	return nil
}

type AccountInfo struct {
	ID        store.ID `json:"id"`
	Name      string   `json:"name"`
	Server    string   `json:"server"`
	SignedOut bool     `json:"signed_out"`
}

func info(a store.Account) AccountInfo {
	return AccountInfo{ID: a.ID, Name: a.Name, Server: a.Server, SignedOut: a.SignedOut}
}

// ConfirmLogin puts the account to work.
func (h *Hub) ConfirmLogin(ctx context.Context, id string) (AccountInfo, error) {
	defer h.lockLogin(id)()
	login, err := h.store.Login(ctx, id)
	if err != nil {
		return AccountInfo{}, gone(err, "This sign-in")
	} else if login.Name == "" {
		return AccountInfo{}, service.NewError(service.Refused, "This sign-in is not finished.")
	}
	defer h.lockAccount(login.Provider, login.Name)()
	signedIn := service.SignedIn{Name: login.Name, Server: login.Server, Secret: login.Secret}

	var account store.Account
	if !login.AccountID.IsZero() {
		account, err = h.renew(ctx, login, signedIn)
	} else {
		account, err = h.create(ctx, login, signedIn)
	}
	if err != nil {
		return AccountInfo{}, err
	}
	// The secret is the account's now, and must not be signed out with the login.
	if err := h.store.DeleteLogin(ctx, id); err != nil {
		return AccountInfo{}, err
	}
	if err := h.prepare(ctx, account); err != nil {
		// Nobody knows the new account yet. The old one has its channels, and can be
		// signed in once more.
		if login.AccountID.IsZero() {
			h.remove(h.ctx, account, true)
		} else if service.Is(err, service.SignedOut, service.Refused) {
			h.signedOut(account.ID)
		} else if latest, e := h.store.Account(h.ctx, account.ID); e == nil {
			h.run(latest) // keeps trying, with the tokens it may have renewed just now
		}
		return AccountInfo{}, err
	}
	return info(account), nil
}

func (h *Hub) create(ctx context.Context, login store.Login, signedIn service.SignedIn) (store.Account, error) {
	if err := h.acceptable(ctx, login, signedIn.Name); err != nil {
		return store.Account{}, err
	}
	if old, err := h.store.AccountNamed(ctx, login.Provider, signedIn.Name); err == nil {
		if err := h.remove(ctx, old, true); err != nil {
			return store.Account{}, err
		}
	}
	return h.store.CreateAccount(ctx, login.Provider, signedIn)
}

func (h *Hub) renew(ctx context.Context, login store.Login, signedIn service.SignedIn) (store.Account, error) {
	// First, since it may be renewing its tokens, and the old ones sign nobody out.
	h.halt(login.AccountID)
	old, err := h.store.Account(ctx, login.AccountID)
	if err != nil {
		return old, gone(err, "This account")
	}
	h.signOut(old.Provider, old.Secret)
	if err := h.store.Renew(ctx, old.ID, signedIn); err != nil {
		return old, err
	}
	return h.store.Account(ctx, old.ID)
}

// CancelLogin signs out again, if it came that far.
func (h *Hub) CancelLogin(ctx context.Context, id string) error {
	defer h.lockLogin(id)()
	login, err := h.store.Login(ctx, id)
	if errors.Is(err, store.ErrNotFound) {
		return nil
	} else if err != nil {
		return err
	}
	return h.discard(ctx, login)
}

func (h *Hub) discard(ctx context.Context, login store.Login) error {
	if login.Name != "" {
		h.signOut(login.Provider, login.Secret)
	}
	return h.store.DeleteLogin(ctx, login.ID)
}

// signOut as well as we can: what it is for is gone already.
func (h *Hub) signOut(provider string, secret []byte) error {
	ctx, cancel := context.WithTimeout(h.ctx, 15*time.Second)
	defer cancel()
	err := h.providers[provider].SignOut(ctx, secret)
	if err != nil {
		h.log.Warn("can't sign out", "error", err)
	}
	return err
}

// --- accounts ----------------------------------------------------------------

func (h *Hub) Account(ctx context.Context, id store.ID) (AccountInfo, error) {
	account, err := h.store.Account(ctx, id)
	return info(account), gone(err, "This account")
}

// RemoveAccount at once, for the operator.
func (h *Hub) RemoveAccount(ctx context.Context, id store.ID) error {
	account, err := h.store.Account(ctx, id)
	if errors.Is(err, store.ErrNotFound) {
		return nil
	} else if err != nil {
		return err
	}
	defer h.lockAccount(account.Provider, account.Name)()
	// Whoever asked may give up waiting. But once signed out, it could never leave the
	// rooms it is still in.
	ctx, cancel := context.WithTimeout(h.ctx, removeWithin)
	defer cancel()
	return h.remove(ctx, account, true)
}

// remove leaves all rooms and signs out. Without `anyway`, that has to work.
func (h *Hub) remove(ctx context.Context, account store.Account, anyway bool) error {
	if r := h.runner(account.ID); r != nil {
		rooms, _ := h.store.Rooms(ctx, account.ID)
		visits, _ := h.store.Visits(ctx, account.ID)
		for _, visit := range visits {
			rooms = append(rooms, visit.Room)
		}
		for _, room := range rooms {
			if err := r.session.Leave(ctx, room); err != nil {
				h.log.Warn("can't leave a room", "account", account.ID, "error", err)
			}
		}
	}
	h.halt(account.ID)
	// It may have renewed its tokens since, and the old ones sign nobody out.
	if latest, err := h.store.Account(ctx, account.ID); err == nil {
		account = latest
	}
	if err := h.signOut(account.Provider, account.Secret); err != nil && !anyway {
		h.run(account)
		return err
	}
	return h.store.DeleteAccount(ctx, account.ID)
}

// Inventory is what Rails still has. The rest goes: channels at once, accounts
// after a while (housekeeping).
func (h *Hub) Inventory(ctx context.Context, accounts, channels []store.ID) error {
	return h.store.Inventory(ctx, accounts, channels)
}

// session of an account at work.
func (h *Hub) session(ctx context.Context, accountID store.ID) (*runner, error) {
	if r := h.runner(accountID); r != nil {
		return r, nil
	}
	account, err := h.store.Account(ctx, accountID)
	if err != nil {
		return nil, gone(err, "This account")
	} else if account.SignedOut {
		return nil, service.NewError(service.SignedOut, "The bot was signed out. Sign it in again.")
	}
	return nil, service.NewError(service.Unavailable, "The bot is starting.")
}

func (h *Hub) runner(accountID store.ID) *runner {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.running[accountID]
}

func (h *Hub) open(account store.Account) (service.Session, error) {
	return h.providers[account.Provider].Open(
		service.Account{Name: account.Name, Server: account.Server, Secret: account.Secret},
		vault{h.store, account}, listener{h, account.ID})
}

// prepare a new account while someone waits for the result, then run it.
func (h *Hub) prepare(ctx context.Context, account store.Account) error {
	session, err := h.open(account)
	if err != nil {
		return err
	}
	if err := session.Prepare(ctx); err != nil {
		return err
	}
	h.supervise(account.ID, session)
	return nil
}

func (h *Hub) run(account store.Account) error {
	session, err := h.open(account)
	if err != nil {
		return err
	}
	h.supervise(account.ID, session)
	return nil
}

func (h *Hub) supervise(id store.ID, session service.Session) {
	ctx, cancel := context.WithCancel(h.ctx)
	r := &runner{session: session, turns: newTurns(), cancel: cancel, done: make(chan struct{})}
	h.mu.Lock()
	h.running[id] = r
	h.mu.Unlock()
	h.work.Go(func() {
		defer close(r.done)
		const longest = 5 * time.Minute
		wait := time.Second
		for {
			started := time.Now()
			err := session.Run(ctx)
			if ctx.Err() != nil {
				return
			}
			if service.Is(err, service.SignedOut) {
				h.log.Warn("account was signed out", "account", id, "error", err)
				h.forget(id, r)
				h.signedOut(id)
				return
			}
			if time.Since(started) > longest {
				wait = time.Second
			}
			h.log.Warn("account stopped, trying again", "account", id, "error", err, "in", wait)
			select {
			case <-ctx.Done():
				return
			case <-time.After(wait):
			}
			wait = min(2*wait, longest)
		}
	})
}

// signedOut lets Rails know now rather than when it has something to post.
func (h *Hub) signedOut(id store.ID) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(h.ctx), 10*time.Second)
	defer cancel()
	if err := h.store.MarkSignedOut(ctx, id); err != nil {
		h.log.Error("can't note that an account was signed out", "account", id, "error", err)
	}
	h.news(News{Account: id})
}

func (h *Hub) halt(id store.ID) {
	if r := h.runner(id); r != nil {
		r.cancel()
		<-r.done
		h.forget(id, r)
	}
}

func (h *Hub) forget(id store.ID, r *runner) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.running[id] == r {
		delete(h.running, id)
	}
}

type vault struct {
	store   *store.Store
	account store.Account
}

func (v vault) Save(ctx context.Context, secret []byte) error {
	return v.store.SaveSecret(ctx, v.account.ID, secret)
}
func (v vault) Identity(ctx context.Context) ([]byte, error) {
	return v.store.Identity(ctx, v.account.Provider, v.account.Name)
}
func (v vault) SaveIdentity(ctx context.Context, identity []byte) error {
	return v.store.SaveIdentity(ctx, v.account.Provider, v.account.Name, identity)
}
func (v vault) Database(ctx context.Context) (*dbutil.Database, error) {
	return v.store.Database(ctx, v.account.ID)
}
func (v vault) Key() []byte { return v.store.Keys.Account(v.account.ID) }

// --- cleaning up -------------------------------------------------------------

func (h *Hub) housekeeping() {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-h.ctx.Done():
			return
		case <-ticker.C:
			h.CleanUp(h.ctx)
		}
	}
}

// CleanUp does what is due: sign-ins nobody finished, accounts and rooms nobody
// needs, events nobody reads.
func (h *Hub) CleanUp(ctx context.Context) {
	check := func(what string, err error) {
		if err != nil && ctx.Err() == nil {
			h.log.Warn("can't clean up "+what, "error", err)
		}
	}
	check("events", h.store.ForgetOldEvents(ctx))
	h.releaseAll()
	check("sign-ins", h.cleanLogins(ctx))
	check("accounts", h.cleanAccounts(ctx))
}

func (h *Hub) cleanLogins(ctx context.Context) error {
	ids, err := h.store.ExpiredLogins(ctx)
	for _, id := range ids {
		err = errors.Join(err, h.cleanLogin(ctx, id))
	}
	return err
}

func (h *Hub) cleanLogin(ctx context.Context, id string) error {
	defer h.lockLogin(id)()
	// Only now: someone may have been finishing or confirming it this moment. Then it
	// has tokens to give back, or they are an account's and must be left alone.
	login, err := h.store.ExpiredLogin(ctx, id)
	if errors.Is(err, store.ErrNotFound) {
		return nil
	} else if err != nil {
		return err
	}
	return h.discard(ctx, login)
}

func (h *Hub) cleanAccounts(ctx context.Context) error {
	accounts, err := h.store.Accounts(ctx)
	for _, account := range accounts {
		missing := time.Since(account.MissingSince)
		if !account.MissingSince.IsZero() && missing > missingGrace {
			unlock := h.lockAccount(account.Provider, account.Name)
			err = errors.Join(err, h.remove(ctx, account, account.SignedOut || missing > missingAtMost))
			unlock()
		} else if r := h.runner(account.ID); r != nil {
			err = errors.Join(err, h.leaveUnused(ctx, r, account.ID))
		}
	}
	return err
}

// gone turns "no such row" into an answer.
// gone: whoever asks has to start over, so this is no service.NotFound.
func gone(err error, what string) error {
	if errors.Is(err, store.ErrNotFound) {
		return service.NewError(service.Refused, what+" no longer exists.")
	}
	return err
}
