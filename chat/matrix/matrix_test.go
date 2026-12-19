package matrix

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"github.com/tootio/waterhole/chat/netguard"
	"github.com/tootio/waterhole/chat/service"
)

func (f *fixture) ok(err error) {
	f.Helper()
	if err != nil {
		f.Fatal(err)
	}
}

func kind(t *testing.T, err error, kind, says string) {
	t.Helper()
	if !service.Is(err, kind) || !strings.Contains(err.Error(), says) {
		t.Fatalf("expected %s %q, got %v", kind, says, err)
	}
}

// --- finding the homeserver --------------------------------------------------

func TestBaseURL(t *testing.T) {
	online, local := New("", false, zerolog.Nop()), New("", true, zerolog.Nop())
	for input, want := range map[string]string{
		"https://Matrix.Example.org/": "https://matrix.example.org", "https://example.org:443": "https://example.org",
		"https://example.org:8448": "https://example.org:8448", "https://example.org:22": "", "http://example.org": "",
		"https://example.org/path": "", "https://me@example.org": "", "https://10.0.0.1": "", "https://localhost": "", "http://localhost:8008": "",
		"https://example.org?x": "", "https://": "", "https://exa mple.org": "", "": "",
	} {
		if got := online.baseURL(input); got != want {
			t.Errorf("%q: got %q, want %q", input, got, want)
		}
	}
	if got := local.baseURL("http://localhost:8008"); got != "http://localhost:8008" {
		t.Errorf("got %q", got)
	}
}

func TestNoHomeserver(t *testing.T) {
	f := setUp(t)
	f.status["GET /_matrix/client/versions"] = 404
	_, err := f.provider.Begin(t.Context(), service.LoginRequest{Server: f.url})
	kind(t, err, service.Refused, "There is no Matrix homeserver at "+f.url)
}

func TestLookingWhereTheDomainSendsUs(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/once":
			http.Redirect(w, r, "/here", http.StatusMovedPermanently)
		case "/here":
			io.WriteString(w, `{"found": true}`)
		default:
			http.Redirect(w, r, r.URL.Path, http.StatusFound)
		}
	}))
	defer server.Close()
	p := New("http://waterhole.example", true, zerolog.Nop())
	var answer struct{ Found bool }
	if err := p.lookup(t.Context(), p.following(), server.URL+"/once", &answer); err != nil || !answer.Found {
		t.Error(err)
	}
	if err := p.lookup(t.Context(), p.following(), server.URL+"/forever", &answer); err == nil {
		t.Error("should give up")
	}
	// Only there: elsewhere, tokens would go along.
	if err := p.lookup(t.Context(), p.http, server.URL+"/once", &answer); err == nil {
		t.Error("should not follow")
	}
	// The way there is as guarded as ever.
	p = New("http://waterhole.example", false, zerolog.Nop())
	if err := p.lookup(t.Context(), p.following(), server.URL+"/once", &answer); !errors.Is(err, netguard.ErrBlocked) {
		t.Error(err)
	}
}

// --- signing in --------------------------------------------------------------

func TestSigningInWithTheBrowser(t *testing.T) {
	f := setUp(t)
	challenge := f.begin("http://waterhole.example/back")
	page, err := url.Parse(challenge.URL)
	f.ok(err)
	q := page.Query()
	if challenge.Method != service.MethodBrowser || q.Get("state") != challenge.State || len(challenge.State) != 32 || strings.Contains(challenge.State, "_") ||
		q.Get("redirect_uri") != "http://waterhole.example/back" || q.Get("code_challenge_method") != "S256" {
		t.Errorf("%+v", challenge)
	}
	signedIn, err := f.finish(challenge, service.Answer{Code: "code"})
	f.ok(err)
	if signedIn.Name != bot || signedIn.Server != f.url {
		t.Errorf("%+v", signedIn)
	}
	f.ok(f.provider.SignOut(t.Context(), signedIn.Secret))
	if len(f.revoked) != 1 || f.revoked[0] != "refresh-1" {
		t.Error(f.revoked)
	}

	_, err = f.finish(f.begin("http://waterhole.example/back"), service.Answer{Code: "wrong"})
	kind(t, err, service.Refused, "declined")
}

func TestSigningInWithADeviceCode(t *testing.T) {
	f := setUp(t)
	challenge := f.begin("")
	if challenge.Method != service.MethodDevice || challenge.Code != "ABCD" || challenge.URL != f.url+"/link" {
		t.Errorf("%+v", challenge)
	}
	if _, err := f.finish(challenge, service.Answer{}); !errors.Is(err, service.ErrWaiting) {
		t.Fatal(err)
	}
	signedIn, err := f.finish(challenge, service.Answer{})
	f.ok(err)
	if signedIn.Name != bot {
		t.Errorf("%+v", signedIn)
	}
}

func TestSigningInWithoutTheNewLogin(t *testing.T) {
	f := setUp(t)
	f.oauth = false
	challenge := f.begin("http://waterhole.example/back?x=1")
	if challenge.Method != service.MethodPassword || !strings.Contains(challenge.URL, "/login/sso/redirect?redirectUrl=") {
		t.Errorf("%+v", challenge)
	}
	page, _ := url.Parse(challenge.URL)
	back, _ := url.Parse(page.Query().Get("redirectUrl"))
	if back.Query().Get("state") != challenge.State || back.Query().Get("x") != "1" {
		t.Error(back)
	}
	signedIn, err := f.finish(challenge, service.Answer{User: bot, Password: "password"})
	f.ok(err)
	if signedIn.Name != bot {
		t.Errorf("%+v", signedIn)
	}
	if strings.Contains(string(signedIn.Secret), "password") {
		t.Error("the password must not be kept")
	}
	f.status["POST /v3/login"] = 403
	_, err = f.finish(challenge, service.Answer{User: bot, Password: "wrong"})
	kind(t, err, service.Refused, "user name and password")
}

func TestAnAccountSomeoneUsesIsRefused(t *testing.T) {
	f := setUp(t)
	f.person(bot, "ELEMENT")
	_, err := f.finish(f.begin("http://waterhole.example/back"), service.Answer{Code: "code"})
	kind(t, err, service.Refused, "already used in an app")
	if len(f.revoked) != 1 {
		t.Error("should be signed out again")
	}
}

// --- encryption --------------------------------------------------------------

func TestTheBotVouchesForItselfOnce(t *testing.T) {
	f := setUp(t)
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	s.close()
	if f.asked("device_signing/upload") != 1 || f.asked("signatures/upload") != 2 {
		t.Error(f.requests)
	}
	s = f.open()
	f.ok(s.Prepare(t.Context()))
	s.close()
	if f.asked("device_signing/upload") != 1 || f.asked("signatures/upload") != 2 {
		t.Error("should not do it again")
	}

	// Signed in anew, on a new device. The account has an identity now, and it's ours.
	f.ok(f.vault.store.DeleteAccount(t.Context(), f.vault.id))
	s = f.signIn()
	f.ok(s.Prepare(t.Context()))
	s.close()
	if f.asked("device_signing/upload") != 1 || f.asked("signatures/upload") != 4 {
		t.Error("should sign the new device with the old identity")
	}
}

func TestTheBotHasAPicture(t *testing.T) {
	const mammoth, own = "mxc://example.org/mammoth", "mxc://example.org/own"
	for name, test := range map[string]struct {
		before, after string
		fixed         bool
		status        int
		uploads       int
	}{
		"none yet":       {after: mammoth, uploads: 1},
		"has its own":    {before: own, after: own},
		"not allowed":    {fixed: true},
		"refused anyway": {status: 403, uploads: 1},
	} {
		t.Run(name, func(t *testing.T) {
			f := setUp(t)
			f.avatar, f.fixed = test.before, test.fixed
			if test.status != 0 {
				f.status["PUT /avatar_url"] = test.status
			}
			s := f.signIn()
			f.ok(s.Prepare(t.Context()))
			// As often as the hub has to start it again.
			for _, next := range []string{"1", "2"} {
				stop := f.run(s)
				// It goes to work either way.
				f.syncs <- entering(next)
				if got := f.heard.next(t); got != "joined "+room {
					t.Fatal(got)
				}
				stop()
			}
			f.with(func() {
				if f.avatar != test.after {
					t.Errorf("got %q", f.avatar)
				}
			})
			if got := f.asked("media/v3/upload"); got != test.uploads {
				t.Errorf("uploaded %d times", got)
			}
		})
	}
}

func TestNewTokensAreSavedBeforeTheyAreUsed(t *testing.T) {
	f := setUp(t)
	f.lifetime = 1 // due at once
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	s.close()
	if f.tokens < 2 {
		t.Fatal("should have renewed them")
	}
	if last := f.vault.saved[len(f.vault.saved)-1]; !strings.Contains(last, f.refresh) {
		t.Errorf("the latest is %s, saved was %s", f.refresh, last)
	}
	// With the stored ones, it goes on.
	s = f.open()
	f.ok(s.Prepare(t.Context()))
	s.close()

	f.with(func() { f.refresh = "revoked" })
	kind(t, f.open().Run(t.Context()), service.SignedOut, "Sign it in again")
}

func TestTalkingInAnEncryptedRoom(t *testing.T) {
	f := setUp(t)
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	_, machine := f.person(alice, "PHONE")
	f.run(s)

	_, err := s.Send(t.Context(), room, "early", service.Message{Text: "hi"})
	kind(t, err, service.Unavailable, "caught up")

	f.syncs <- entering("1")
	if got := f.heard.next(t); got != "joined "+room {
		t.Fatal(got)
	}
	messageID, err := s.Send(t.Context(), room, "card-1", service.Message{Card: &service.Card{Title: "New registration", URL: "https://x"}})
	f.ok(err)
	if messageID != "$card-1" {
		t.Error(messageID)
	}
	if body := string(f.bodies["card-1"]); !strings.Contains(body, "ciphertext") || strings.Contains(body, "registration") {
		t.Error("should be encrypted:", body)
	}
	reaction, err := s.React(t.Context(), room, "card-1-approve", messageID, "✅")
	f.ok(err)
	if body := string(f.bodies["card-1-approve"]); reaction != "$card-1-approve" ||
		body != `{"m.relates_to":{"rel_type":"m.annotation","event_id":"$card-1","key":"✅"}}` {
		t.Error(reaction, body)
	}

	f.with(func() {
		f.events = map[string]any{
			"$there": map[string]any{"type": "m.reaction", "event_id": "$there", "sender": alice, "content": map[string]any{"m.relates_to": map[string]any{"key": "✅"}}},
			"$empty": map[string]any{"type": "m.reaction", "event_id": "$empty", "sender": alice, "content": map[string]any{}},
			"$gone": map[string]any{"type": "m.reaction", "event_id": "$gone", "sender": alice, "content": map[string]any{"x": 1},
				"unsigned": map[string]any{"redacted_because": map[string]any{"type": "m.room.redaction", "event_id": "$x"}}},
		}
		f.status["GET /event/$down"] = 502
	})
	for eventID, want := range map[string]bool{"$there": true, "$empty": false, "$gone": false, "$never": false} {
		if exists, err := s.Exists(t.Context(), room, eventID); err != nil || exists != want {
			t.Error(eventID, exists, err)
		}
	}
	_, err = s.Exists(t.Context(), room, "$down")
	kind(t, err, service.Unavailable, "")

	// Alice answers. The key comes after the message, as it may.
	f.ok(machine.ShareGroupSession(t.Context(), room, []id.UserID{bot}))
	encrypted, err := machine.EncryptMegolmEvent(t.Context(), room, event.EventMessage, &event.MessageEventContent{
		MsgType: event.MsgText, Body: "approve", RelatesTo: (&event.RelatesTo{}).SetReplyTo("$card-1")})
	f.ok(err)
	f.syncs <- saying("2", false, map[string]any{"type": "m.room.encrypted", "event_id": "$2", "sender": alice, "origin_server_ts": time.Now().UnixMilli(), "content": encrypted})
	f.heard.nothing(t)
	var keys []any
	f.with(func() {
		for _, e := range f.DeviceInbox[bot][f.deviceID()] {
			keys = append(keys, map[string]any{"type": e.Type.Type, "sender": e.Sender, "content": &e.Content})
		}
	})
	if len(keys) == 0 {
		t.Fatal("Alice sent no keys")
	}
	f.syncs <- map[string]any{"next_batch": "3", "to_device": timeline(keys...)}
	if got := f.heard.next(t); got != "text "+alice+" $card-1 approve protected=true reply=$card-1" {
		t.Error(got)
	}
}

// --- what happens ------------------------------------------------------------

func text(eventID, sender, body string) map[string]any {
	return map[string]any{"type": "m.room.message", "event_id": eventID, "sender": sender, "origin_server_ts": time.Now().UnixMilli(),
		"content": map[string]any{"msgtype": "m.text", "body": body}}
}

func TestWhatIsHeard(t *testing.T) {
	f := setUp(t)
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	stop := f.run(s)
	first := entering("1")
	first["rooms"].(map[string]any)["join"].(map[string]any)[room].(map[string]any)["timeline"] = timeline(member(bot, "join"), text("$0", alice, "old news"))
	f.syncs <- first
	if got := f.heard.next(t); got != "joined "+room {
		t.Fatal(got)
	}

	reaction := map[string]any{"type": "m.reaction", "event_id": "$r", "sender": alice, "origin_server_ts": time.Now().UnixMilli(),
		"content": map[string]any{"m.relates_to": map[string]any{"rel_type": "m.annotation", "event_id": "$card", "key": "✅"}}}
	edit := text("$ed", alice, "* approve")
	edit["content"].(map[string]any)["m.relates_to"] = map[string]any{"rel_type": "m.replace", "event_id": "$1"}
	thread := text("$t", alice, "reject")
	thread["content"].(map[string]any)["m.relates_to"] = map[string]any{"rel_type": "m.thread", "event_id": "$card", "m.in_reply_to": map[string]any{"event_id": "$latest"}}
	// Clients mark a thread's messages as answers to its latest one, so that older
	// clients show them in context. Those aren't answers.
	inThread := text("$th", alice, "spam, I think")
	inThread["content"].(map[string]any)["m.relates_to"] = map[string]any{"rel_type": "m.thread", "event_id": "$card",
		"is_falling_back": true, "m.in_reply_to": map[string]any{"event_id": "$latest"}}
	reply := text("$re", alice, "> <@bot> card\n\nlater")
	reply["content"].(map[string]any)["m.relates_to"] = map[string]any{"m.in_reply_to": map[string]any{"event_id": "$card"}}
	// From before we were down for days.
	late := text("$late", alice, "approve")
	late["origin_server_ts"] = time.Now().Add(-25 * time.Hour).UnixMilli()
	f.syncs <- saying("2", false, text("$own", bot, "mine"), late, edit, map[string]any{"type": "m.room.message", "event_id": "$bad", "sender": alice, "content": map[string]any{"body": 1}},
		text("$1", alice, "> <@bot> card\n> more\n\nlink 1-ABC"), reaction, thread, inThread, reply)
	for _, want := range []string{
		"text " + alice + "  link 1-ABC protected=false",
		"reaction " + alice + " $card ✅ protected=true",
		"text " + alice + " $card reject protected=false reply=$latest",
		"text " + alice + " $card spam, I think protected=false",
		"text " + alice + " $card later protected=false reply=$card",
	} {
		if got := f.heard.next(t); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}

	// Tapped again. Rooms differ in where they say what is gone; the bot's own don't count.
	redaction := func(id, sender string, content map[string]any) map[string]any {
		return map[string]any{"type": "m.room.redaction", "event_id": id, "sender": sender, "origin_server_ts": time.Now().UnixMilli(), "content": content}
	}
	old := redaction("$x1", alice, map[string]any{})
	old["redacts"] = "$r"
	gone := map[string]any{"type": "m.reaction", "event_id": "$r3", "sender": alice, "origin_server_ts": time.Now().UnixMilli(), "content": map[string]any{}}
	f.syncs <- saying("2b", false, old, redaction("$x2", bot, map[string]any{"redacts": "$button"}), gone, redaction("$x3", alice, map[string]any{"redacts": "$r2"}))
	for _, want := range []string{"taken back " + room + " $r", "reaction " + alice + "   protected=true", "taken back " + room + " $r2"} {
		if got := f.heard.next(t); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}

	// More than fits in a sync. The homeserver has a moment.
	f.with(func() { f.messages, f.failures = []any{text("$missed", alice, "missed")}, 1 })
	f.syncs <- saying("3", true, text("$latest", alice, "latest"))
	if a, b := f.heard.next(t), f.heard.next(t); !strings.Contains(a+b, "latest") || !strings.Contains(a+b, "missed") {
		t.Error(a, b)
	}

	f.syncs <- map[string]any{"next_batch": "4", "rooms": map[string]any{
		"invite": map[string]any{"!new:x": map[string]any{"invite_state": timeline(member(bot, "invite"))}},
		"leave":  map[string]any{room: map[string]any{"timeline": timeline(member(bot, "leave"))}}}}
	if a, b := f.heard.next(t), f.heard.next(t); a != "invited !new:x" || b != "left "+room {
		t.Error(a, b)
	}
	f.heard.nothing(t)

	// Goes on from there after a restart.
	stop()
	s = f.open()
	f.ok(s.Prepare(t.Context()))
	if next, err := s.client.Store.LoadNextBatch(t.Context(), bot); err != nil || next != "4" {
		t.Error(next, err)
	}
	s.close()
}

type stopping struct {
	heard
	stop func()
}

func (l stopping) Happened(ctx context.Context, e service.Event) {
	l.stop()
	l.heard.Happened(ctx, e)
}

func TestWhatWasCutOffComesAgain(t *testing.T) {
	f := setUp(t)
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	ctx, stop := context.WithCancel(t.Context())
	s.listener = stopping{f.heard, stop}
	f.syncs <- entering("1")
	f.syncs <- saying("2", false, text("$1", alice, "approve"))
	s.Run(ctx)

	s = f.open()
	f.ok(s.Prepare(t.Context()))
	defer s.close()
	if next, err := s.client.Store.LoadNextBatch(t.Context(), bot); err != nil || next != "1" {
		t.Errorf("should go on from 1, not %q: %v", next, err)
	}
}

// --- rooms -------------------------------------------------------------------

func TestSuitableRooms(t *testing.T) {
	f := setUp(t)
	s := f.signIn()
	f.ok(s.Prepare(t.Context()))
	defer s.close()
	found, err := s.Check(t.Context(), room)
	f.ok(err)
	if found.Name != "Moderators" {
		t.Errorf("%+v", found)
	}
	for _, c := range []struct {
		kind    string
		content map[string]any
		says    string
	}{
		{"m.room.encryption", nil, "not encrypted"},
		{"m.room.encryption", map[string]any{"algorithm": "other"}, "doesn't know"},
		{"m.room.join_rules", map[string]any{"join_rule": "public"}, "invite-only"},
		{"m.room.join_rules", map[string]any{"join_rule": "restricted"}, "invite-only"},
		{"m.room.join_rules", map[string]any{"join_rule": "knock"}, ""},
		{"m.room.join_rules", nil, ""},
		{"m.room.history_visibility", map[string]any{"history_visibility": "world_readable"}, "read its history"},
		{"m.room.tombstone", map[string]any{"body": "moved"}, "replaced"},
		{"m.room.power_levels", map[string]any{"events_default": 50}, "send and delete"},
		{"m.room.power_levels", map[string]any{"events": map[string]any{"m.room.redaction": 50}}, "send and delete"},
		{"m.room.power_levels", map[string]any{"events_default": 50, "users": map[string]any{bot: 50}}, ""},
		{"m.room.power_levels", nil, ""},
	} {
		before, had := f.state[c.kind]
		f.with(func() {
			if c.content == nil {
				delete(f.state, c.kind)
			} else {
				f.state[c.kind] = c.content
			}
		})
		_, err := s.Check(t.Context(), room)
		if c.says == "" && err != nil {
			t.Errorf("%s %v: %v", c.kind, c.content, err)
		} else if c.says != "" {
			kind(t, err, service.Refused, c.says)
		}
		f.with(func() {
			if had {
				f.state[c.kind] = before
			} else {
				delete(f.state, c.kind)
			}
		})
	}

	for status, want := range map[int]string{403: service.Refused, 429: service.RateLimited, 500: service.Unavailable} {
		f.with(func() { f.status["POST /join"] = status })
		_, err := s.Check(t.Context(), room)
		kind(t, err, want, "")
		var e *service.Error
		if errors.As(err, &e); status == 429 && e.RetryAfter != 7*time.Second {
			t.Error(e.RetryAfter)
		}
	}
}

// --- format ------------------------------------------------------------------

func TestFormat(t *testing.T) {
	card := format(service.Message{Card: &service.Card{Title: "New <b>", Rows: [][2]string{{"Reason", "a\n<i>b"}}, URL: "https://x/?a&b", Notes: []string{"Note."}}})
	if card.Body != "New <b>\nReason: a\n<i>b\nhttps://x/?a&b\nNote.\n"+hint {
		t.Error(card.Body)
	}
	if want := `<strong>New &lt;b&gt;</strong><br>Reason: a<br>&lt;i&gt;b<br><a href="https://x/?a&amp;b">Open in Waterhole</a><br><em>Note.</em><br><em>` + hint + `</em>`; card.FormattedBody != want {
		t.Error(card.FormattedBody)
	}
	data, _ := json.Marshal(card)
	if !strings.Contains(string(data), `"m.mentions":{}`) {
		t.Error("should say that nobody is mentioned:", string(data))
	}

	reply := format(service.Message{Text: "Done.", ReplyTo: &service.ReplyTo{EventID: "$1", Sender: alice, Thread: "$card"}})
	if reply.MsgType != event.MsgNotice || reply.Body != alice+": Done." || reply.Mentions.UserIDs[0] != alice || reply.RelatesTo.GetThreadParent() != "$card" {
		t.Errorf("%+v", reply)
	}
	if plain := format(service.Message{Text: "Many", URL: "https://x"}); plain.Body != "Many https://x" || plain.FormattedBody != `Many<br><a href="https://x">Open in Waterhole</a>` {
		t.Errorf("%+v", plain)
	}
	if plain := format(service.Message{Text: "Many"}); plain.Body != "Many" || plain.FormattedBody != "" {
		t.Errorf("%+v", plain)
	}
}

func TestFormatEdit(t *testing.T) {
	const text, url = "✅ @someone_with_a_long_name@social.example was approved directly in Mastodon.", "https://waterhole.example/requests/1234"
	edit := formatEdit("$card", service.Message{Text: text, URL: url})
	if edit.RelatesTo.GetReplaceID() != "$card" || edit.NewContent.Body != text+" "+url || !strings.Contains(edit.NewContent.FormattedBody, `href="`+url+`"`) {
		t.Errorf("%+v", edit)
	}
	if want := "* " + text + " " + url; edit.Body != want {
		t.Errorf("got %q", edit.Body)
	}
}

func TestWithoutQuote(t *testing.T) {
	for body, want := range map[string]string{
		"approve": "approve", "> a\n> b\n\napprove": "approve", "> a\napprove": "approve", "> only": "> only", "x\n> y": "x\n> y", "": "",
	} {
		if got := withoutQuote(body); got != want {
			t.Errorf("%q: got %q", body, got)
		}
	}
}
