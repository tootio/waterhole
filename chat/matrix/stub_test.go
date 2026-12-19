package matrix

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/rs/zerolog"
	globallog "github.com/rs/zerolog/log"
	"go.mau.fi/util/dbutil"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/crypto"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
	"maunium.net/go/mautrix/mockserver"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
	"github.com/tootio/waterhole/chat/store/storetest"
)

const (
	bot   = "@bot:example.org"
	alice = "@alice:example.org"
	room  = "!room:example.org"
)

// The mock server logs everything there.
func init() { globallog.Logger = zerolog.Nop() }

// homeserver is the library's mock server for keys, and the rest of what the bot
// needs. One request at a time, apart from syncs.
type homeserver struct {
	*testing.T
	*mockserver.MockServer
	url string

	mu       sync.Mutex
	tokens   int
	lifetime int // seconds
	refresh  string
	oauth    bool
	revoked  []string
	state    map[string]any // of every room, by type
	status   map[string]int // answers by "METHOD path suffix" instead
	requests []string
	bodies   map[string]json.RawMessage
	syncs    chan any
	messages []any
	events   map[string]any // by id
	avatar   string
	fixed    bool // avatars can't be changed
	failures int  // of reading messages, before it works
}

func newHomeserver(t *testing.T) *homeserver {
	h := &homeserver{T: t, MockServer: mockserver.Create(t), lifetime: 300, oauth: true, status: map[string]int{},
		bodies: map[string]json.RawMessage{}, syncs: make(chan any, 10), state: map[string]any{
			"m.room.encryption":         map[string]any{"algorithm": "m.megolm.v1.aes-sha2"},
			"m.room.join_rules":         map[string]any{"join_rule": "invite"},
			"m.room.history_visibility": map[string]any{"history_visibility": "shared"},
			"m.room.power_levels":       map[string]any{},
			"m.room.name":               map[string]any{"name": "Moderators"},
		}}
	router := h.Router
	answer := func(w http.ResponseWriter, body any) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(body)
	}
	route := func(pattern string, body func(r *http.Request) any) {
		router.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) { answer(w, body(r)) })
	}
	route("GET /.well-known/matrix/client", func(*http.Request) any {
		return map[string]any{"m.homeserver": map[string]any{"base_url": h.url}}
	})
	route("GET /_matrix/client/versions", func(*http.Request) any { return map[string]any{"versions": []string{"v1.11"}} })
	router.HandleFunc("GET /_matrix/client/v1/auth_metadata", func(w http.ResponseWriter, r *http.Request) {
		if !h.oauth {
			w.WriteHeader(404)
			answer(w, map[string]any{"errcode": "M_UNRECOGNIZED"})
			return
		}
		answer(w, map[string]any{"issuer": h.url, "authorization_endpoint": h.url + "/authorize", "registration_endpoint": h.url + "/register",
			"token_endpoint": h.url + "/token", "revocation_endpoint": h.url + "/revoke", "device_authorization_endpoint": h.url + "/device"})
	})
	route("GET /_matrix/client/v3/login", func(*http.Request) any {
		return map[string]any{"flows": []any{map[string]any{"type": "m.login.sso"}, map[string]any{"type": "m.login.password"}}}
	})
	route("POST /register", func(*http.Request) any { return map[string]any{"client_id": "client"} })
	route("POST /device", func(*http.Request) any {
		return map[string]any{"device_code": "dc", "user_code": "ABCD", "verification_uri": h.url + "/link", "expires_in": 900}
	})
	router.HandleFunc("POST /token", func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		given := r.Form.Get("code") + r.Form.Get("device_code") + r.Form.Get("refresh_token")
		if given == "pending" || given == "dc" && h.tokens == 0 && h.status["device"] == 0 {
			h.status["device"] = 1
			w.WriteHeader(400)
			answer(w, map[string]any{"error": "authorization_pending"})
			return
		} else if r.Form.Get("grant_type") == "refresh_token" && given != h.refresh || given == "wrong" {
			w.WriteHeader(400)
			answer(w, map[string]any{"error": "invalid_grant"})
			return
		}
		h.tokens++
		h.refresh = fmt.Sprintf("refresh-%d", h.tokens)
		access := fmt.Sprintf("access-%d", h.tokens)
		h.login(access, bot, h.deviceID())
		answer(w, map[string]any{"access_token": access, "refresh_token": h.refresh, "expires_in": h.lifetime, "token_type": "Bearer"})
	})
	route("POST /revoke", func(r *http.Request) any {
		r.ParseForm()
		h.revoked = append(h.revoked, r.Form.Get("token"))
		return map[string]any{}
	})
	route("GET /_matrix/client/v3/account/whoami", func(r *http.Request) any {
		who := h.AccessTokenToUserID[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]
		return map[string]any{"user_id": who.UserID, "device_id": who.DeviceID}
	})
	route("GET /_matrix/client/v3/profile/{user}/avatar_url", func(*http.Request) any { return map[string]any{"avatar_url": h.avatar} })
	route("PUT /_matrix/client/v3/profile/{user}/avatar_url", func(r *http.Request) any {
		var body struct {
			URL string `json:"avatar_url"`
		}
		json.NewDecoder(r.Body).Decode(&body)
		h.avatar = body.URL
		return map[string]any{}
	})
	route("GET /_matrix/client/v3/capabilities", func(*http.Request) any {
		if !h.fixed {
			return map[string]any{"capabilities": map[string]any{}}
		}
		return map[string]any{"capabilities": map[string]any{"m.set_avatar_url": map[string]any{"enabled": false}}}
	})
	route("POST /_matrix/media/v3/upload", func(*http.Request) any { return map[string]any{"content_uri": "mxc://example.org/mammoth"} })
	route("POST /_matrix/client/v3/user/{user}/filter", func(*http.Request) any { return map[string]any{"filter_id": "1"} })
	route("POST /_matrix/client/v3/rooms/{room}/join", func(*http.Request) any { return map[string]any{"room_id": room} })
	route("POST /_matrix/client/v3/rooms/{room}/leave", func(*http.Request) any { return map[string]any{} })
	router.HandleFunc("GET /_matrix/client/v3/rooms/{room}/state/{type}/", func(w http.ResponseWriter, r *http.Request) {
		if content, ok := h.state[r.PathValue("type")]; ok {
			answer(w, content)
			return
		}
		w.WriteHeader(404)
		answer(w, map[string]any{"errcode": "M_NOT_FOUND"})
	})
	route("PUT /_matrix/client/v3/rooms/{room}/send/{type}/{key}", func(r *http.Request) any { return map[string]any{"event_id": "$" + r.PathValue("key")} })
	route("PUT /_matrix/client/v3/rooms/{room}/redact/{event}/{key}", func(r *http.Request) any { return map[string]any{"event_id": "$" + r.PathValue("key")} })
	router.HandleFunc("GET /_matrix/client/v3/rooms/{room}/event/{event}", func(w http.ResponseWriter, r *http.Request) {
		if found, ok := h.events[r.PathValue("event")]; ok {
			answer(w, found)
			return
		}
		w.WriteHeader(404)
		answer(w, map[string]any{"errcode": "M_NOT_FOUND"})
	})
	router.HandleFunc("GET /_matrix/client/v3/rooms/{room}/messages", func(w http.ResponseWriter, r *http.Request) {
		if h.failures > 0 {
			h.failures--
			w.WriteHeader(502)
			return
		}
		answer(w, map[string]any{"chunk": h.messages, "start": "x"})
	})

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/_matrix/client/v3/sync" {
			select {
			case body := <-h.syncs:
				answer(w, body)
			case <-r.Context().Done():
			case <-time.After(20 * time.Second):
			}
			return
		}
		h.mu.Lock()
		defer h.mu.Unlock()
		name := r.Method + " " + r.URL.Path
		h.requests = append(h.requests, name)
		for suffix, status := range h.status {
			if method, path, _ := strings.Cut(suffix, " "); path != "" && method == r.Method && strings.HasSuffix(r.URL.Path, path) {
				if status == 429 {
					w.Header().Set("Retry-After", "7")
				}
				w.WriteHeader(status)
				answer(w, map[string]any{"errcode": "M_TEST"})
				return
			}
		}
		if r.Method == "PUT" && strings.Contains(r.URL.Path, "/send/") {
			var body json.RawMessage
			json.NewDecoder(r.Body).Decode(&body)
			h.bodies[r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]] = body
		}
		router.ServeHTTP(w, r)
	}))
	t.Cleanup(server.Close)
	h.url = server.URL
	return h
}

func (h *homeserver) login(token string, user id.UserID, device id.DeviceID) {
	entry := h.AccessTokenToUserID[token]
	entry.UserID, entry.DeviceID = user, device
	h.AccessTokenToUserID[token] = entry
}

// deviceID is what the bot asked for; whoever tests sets it.
func (h *homeserver) deviceID() id.DeviceID { return id.DeviceID(h.bodies["device"]) }

func (h *homeserver) asked(request string) (n int) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, r := range h.requests {
		if strings.Contains(r, request) {
			n++
		}
	}
	return
}

func (h *homeserver) with(do func()) {
	h.mu.Lock()
	defer h.mu.Unlock()
	do()
}

// person is someone with an app.
func (h *homeserver) person(user id.UserID, device id.DeviceID) (*mautrix.Client, *crypto.OlmMachine) {
	h.Helper()
	client, _ := h.Login(h, h.Context(), user, device)
	client.HomeserverURL.Host = strings.TrimPrefix(h.url, "http://")
	machine := client.Crypto.(interface{ Machine() *crypto.OlmMachine }).Machine()
	if _, err := machine.GenerateAndVerifyWithRecoveryKey(h.Context()); err != nil {
		h.Fatal(err)
	}
	return client, machine
}

func member(user id.UserID, membership string) map[string]any {
	return map[string]any{"type": "m.room.member", "state_key": user, "sender": user, "event_id": "$m" + string(user), "content": map[string]any{"membership": membership}}
}

func timeline(events ...any) map[string]any { return map[string]any{"events": events} }

// entering is the sync that follows joining an encrypted room with Alice.
func entering(next string) map[string]any {
	return map[string]any{"next_batch": next, "rooms": map[string]any{"join": map[string]any{room: map[string]any{
		"state": timeline(
			map[string]any{"type": "m.room.encryption", "state_key": "", "sender": alice, "event_id": "$e", "content": map[string]any{"algorithm": "m.megolm.v1.aes-sha2"}},
			member(alice, "join")),
		"timeline": timeline(member(bot, "join")),
	}}}}
}

func saying(next string, limited bool, events ...any) map[string]any {
	return map[string]any{"next_batch": next, "rooms": map[string]any{"join": map[string]any{room: map[string]any{
		"timeline": map[string]any{"events": events, "limited": limited, "prev_batch": "before"},
	}}}}
}

// vault keeps an account in a real database.
type vault struct {
	store *storetest.Store
	id    store.ID
	mu    sync.Mutex
	saved []string
}

func (v *vault) Save(ctx context.Context, data []byte) error {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.saved = append(v.saved, string(data))
	return v.store.SaveSecret(ctx, v.id, data)
}
func (v *vault) Identity(ctx context.Context) ([]byte, error) {
	return v.store.Identity(ctx, "matrix", bot)
}
func (v *vault) SaveIdentity(ctx context.Context, data []byte) error {
	return v.store.SaveIdentity(ctx, "matrix", bot, data)
}
func (v *vault) Database(ctx context.Context) (*dbutil.Database, error) {
	return v.store.Database(ctx, v.id)
}
func (v *vault) Key() []byte { return v.store.Keys.Account(v.id) }

type heard chan string

func (l heard) Invited(_ context.Context, room string) { l <- "invited " + room }
func (l heard) Joined(_ context.Context, room string)  { l <- "joined " + room }
func (l heard) Left(_ context.Context, room string)    { l <- "left " + room }
func (l heard) Happened(_ context.Context, e service.Event) {
	line := strings.TrimSpace(fmt.Sprintf("%s %s %s %s protected=%v", e.Kind, e.Sender, e.Target, e.Text, e.Protected))
	if e.ReplyTo != "" {
		line += " reply=" + e.ReplyTo
	}
	l <- line
}

func (l heard) TakenBack(_ context.Context, room, eventID string) {
	l <- "taken back " + room + " " + eventID
}

func (l heard) next(t *testing.T) string {
	t.Helper()
	select {
	case line := <-l:
		return line
	case <-time.After(15 * time.Second):
		t.Fatal("heard nothing")
		return ""
	}
}

func (l heard) nothing(t *testing.T) {
	t.Helper()
	select {
	case line := <-l:
		t.Fatalf("heard %q", line)
	case <-time.After(200 * time.Millisecond):
	}
}

type fixture struct {
	*homeserver
	provider *Provider
	vault    *vault
	heard    heard
	account  store.Account
}

func setUp(t *testing.T) *fixture {
	h := newHomeserver(t)
	f := &fixture{homeserver: h, provider: New("http://waterhole.example", true, zerolog.New(zerolog.NewTestWriter(t)).Level(zerolog.WarnLevel)), heard: make(heard, 100)}
	f.vault = &vault{store: storetest.Open(t)}
	return f
}

func (f *fixture) begin(redirect string) service.Challenge {
	f.Helper()
	challenge, err := f.provider.Begin(f.Context(), service.LoginRequest{Server: f.url, RedirectURI: redirect})
	if err != nil {
		f.Fatal(err)
	}
	var p pending
	json.Unmarshal(challenge.Pending, &p)
	f.with(func() { f.bodies["device"] = json.RawMessage(p.DeviceID) })
	return challenge
}

func (f *fixture) finish(challenge service.Challenge, answer service.Answer) (service.SignedIn, error) {
	return f.provider.Finish(f.Context(), challenge.Pending, answer, func(ctx context.Context, name string) ([]byte, error) {
		return f.vault.store.Identity(ctx, "matrix", name)
	})
}

// signIn takes the whole way and returns a session that isn't running.
func (f *fixture) signIn() *Session {
	f.Helper()
	signedIn, err := f.finish(f.begin("http://waterhole.example/back"), service.Answer{Code: "code"})
	if err != nil {
		f.Fatal(err)
	}
	if f.account, err = f.vault.store.CreateAccount(f.Context(), "matrix", signedIn); err != nil {
		f.Fatal(err)
	}
	f.vault.id = f.account.ID
	return f.open()
}

// open as after a restart.
func (f *fixture) open() *Session {
	f.Helper()
	account, err := f.vault.store.Account(f.Context(), f.vault.id)
	if err != nil {
		f.Fatal(err)
	}
	session, err := f.provider.Open(service.Account{Name: account.Name, Server: account.Server, Secret: account.Secret}, f.vault, f.heard)
	if err != nil {
		f.Fatal(err)
	}
	return session.(*Session)
}

// run until the returned function is called.
func (f *fixture) run(s *Session) (stop func() error) {
	ctx, cancel := context.WithCancel(f.Context())
	done := make(chan error, 1)
	go func() { done <- s.Run(ctx) }()
	stop = sync.OnceValue(func() error { cancel(); return <-done })
	f.Cleanup(func() { stop() })
	return stop
}

func mustParse(t *testing.T, content any) event.Content {
	t.Helper()
	data, err := json.Marshal(content)
	if err != nil {
		t.Fatal(err)
	}
	var c event.Content
	if err := json.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	return c
}
