package hub_test

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/service/fake"
	"github.com/tootio/waterhole/chat/store"
	"github.com/tootio/waterhole/chat/store/storetest"
)

type world struct {
	*testing.T
	hub     *hub.Hub
	store   *storetest.Store
	service *fake.Provider

	mu   sync.Mutex
	news []hub.News
}

func setUp(t *testing.T) *world {
	w := &world{T: t, store: storetest.Open(t), service: fake.New()}
	w.hub = hub.New(w.store.Store, map[string]service.Provider{"fake": w.service}, func(n hub.News) {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.news = append(w.news, n)
	}, slog.New(slog.NewTextHandler(t.Output(), nil)))
	w.hub.UndoWithin = 100 * time.Millisecond
	t.Cleanup(w.hub.Stop)
	return w
}

func (w *world) ok(err error) {
	w.Helper()
	if err != nil {
		w.Fatal(err)
	}
}

func (w *world) kind(err error, kind string) {
	w.Helper()
	if !service.Is(err, kind) {
		w.Fatalf("expected %s, got %v", kind, err)
	}
}

func (w *world) eventually(what string, condition func() bool) {
	w.Helper()
	for range 200 {
		if condition() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	w.Fatal("never happened: " + what)
}

func (w *world) told(n hub.News) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, item := range w.news {
		if item == n {
			return true
		}
	}
	return false
}

func (w *world) login(accountID store.ID, name string) (string, error) {
	w.Helper()
	login, err := w.hub.BeginLogin(w.Context(), "fake", accountID, service.LoginRequest{Server: "example.org"})
	w.ok(err)
	_, err = w.hub.FinishLogin(w.Context(), login.ID, service.Answer{Code: name})
	return login.ID, err
}

func (w *world) account(name string) (hub.AccountInfo, *fake.Session) {
	w.Helper()
	id, err := w.login(store.ID{}, name)
	w.ok(err)
	account, err := w.hub.ConfirmLogin(w.Context(), id)
	w.ok(err)
	return account, w.service.Session(name)
}

func (w *world) connect(account store.ID, room string) store.ID {
	w.Helper()
	channel, err := w.hub.Connect(w.Context(), account, room)
	w.ok(err)
	return channel.ID
}

func (w *world) texts(list []store.Event, _ int64, err error) string {
	w.Helper()
	w.ok(err)
	texts := []string{}
	for _, e := range list {
		texts = append(texts, e.Text)
	}
	return strings.Join(texts, ", ")
}

// --- signing in --------------------------------------------------------------

func TestSigningIn(t *testing.T) {
	w := setUp(t)
	login, err := w.hub.BeginLogin(t.Context(), "fake", store.ID{}, service.LoginRequest{Server: "example.org"})
	w.ok(err)
	if _, err := w.hub.FinishLogin(t.Context(), login.ID, service.Answer{}); err != service.ErrWaiting {
		t.Fatal(err)
	}
	for range 2 { // the answer may get lost
		if name, err := w.hub.FinishLogin(t.Context(), login.ID, service.Answer{Code: "bot"}); err != nil || name != "bot" {
			t.Fatal(name, err)
		}
	}
	account, err := w.hub.ConfirmLogin(t.Context(), login.ID)
	w.ok(err)
	if account.Name != "bot" || account.Server != "example.org" || account.SignedOut {
		t.Errorf("%+v", account)
	}
	_, err = w.hub.ConfirmLogin(t.Context(), login.ID)
	w.kind(err, service.Refused)
	if w.service.HasSignedOut("secret of bot") {
		t.Error("should still be signed in")
	}

	_, err = w.login(store.ID{}, "bot")
	w.kind(err, service.Refused)
	if !w.service.HasSignedOut("secret of bot") {
		t.Error("the second sign-in should be signed out")
	}
}

func TestASignInNobodyConfirms(t *testing.T) {
	w := setUp(t)
	id, err := w.login(store.ID{}, "cancelled")
	w.ok(err)
	w.ok(w.hub.CancelLogin(t.Context(), id))
	if !w.service.HasSignedOut("secret of cancelled") {
		t.Error("should be signed out")
	}

	id, err = w.login(store.ID{}, "forgotten")
	w.ok(err)
	w.store.Age(t)
	_, err = w.hub.ConfirmLogin(t.Context(), id)
	w.kind(err, service.Refused)
	w.hub.CleanUp(t.Context())
	if !w.service.HasSignedOut("secret of forgotten") {
		t.Error("should be signed out")
	}
}

func TestAnAccountThatCannotBeUsed(t *testing.T) {
	w := setUp(t)
	id, err := w.login(store.ID{}, "bot")
	w.ok(err)
	w.service.PrepareError = service.NewError(service.Refused, "no")
	_, err = w.hub.ConfirmLogin(t.Context(), id)
	w.kind(err, service.Refused)
	if !w.service.HasSignedOut("secret of bot") {
		t.Error("should be signed out")
	}
	w.account("bot") // and can be tried again
}

func TestSigningInAgain(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")

	session.End(service.NewError(service.SignedOut, "signed out"))
	w.eventually("Rails hears of it", func() bool { return w.told(hub.News{Account: account.ID}) })
	_, err := w.hub.Send(t.Context(), channel, "key", service.Message{Text: "hi"})
	w.kind(err, service.SignedOut)
	if a, _ := w.hub.Account(t.Context(), account.ID); !a.SignedOut {
		t.Error("should be signed out")
	}

	_, err = w.login(account.ID, "someone")
	w.kind(err, service.Refused)
	// No use telling them to make a new account.
	_, err = w.login(account.ID, "person")
	if err == nil || !strings.Contains(err.Error(), "The bot is bot, so sign in as that.") {
		t.Error(err)
	}
	_, err = w.login(store.ID{}, "person")
	if err == nil || !strings.Contains(err.Error(), "in an app") {
		t.Error(err)
	}

	id, err := w.login(account.ID, "bot")
	w.ok(err)
	again, err := w.hub.ConfirmLogin(t.Context(), id)
	w.ok(err)
	if again.ID != account.ID || again.SignedOut {
		t.Errorf("%+v", again)
	}
	_, err = w.hub.Send(t.Context(), channel, "key", service.Message{Text: "hi"})
	w.ok(err)
}

// A session renews its tokens whenever it has to.
func TestSigningOutTakesTheLatestTokens(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	session.Leaving = func() { w.ok(session.Vault.Save(context.Background(), []byte("renewed"))) }
	w.connect(account.ID, "!room")
	w.ok(w.hub.RemoveAccount(t.Context(), account.ID))
	if !w.service.HasSignedOut("renewed") || w.service.HasSignedOut("secret of bot") {
		t.Error(w.service.SignedOut)
	}

	account, session = w.account("bot")
	id, err := w.login(account.ID, "bot")
	w.ok(err)
	w.ok(session.Vault.Save(t.Context(), []byte("renewed again")))
	_, err = w.hub.ConfirmLogin(t.Context(), id)
	w.ok(err)
	if !w.service.HasSignedOut("renewed again") || w.service.HasSignedOut("secret of bot") {
		t.Error(w.service.SignedOut)
	}
}

func TestASignInThatExpiresWhileItIsConfirmed(t *testing.T) {
	w := setUp(t)
	account, _ := w.account("bot")
	id, err := w.login(account.ID, "bot")
	w.ok(err)
	cleaned := make(chan struct{})
	w.service.SigningOut = sync.OnceFunc(func() { // of the old session
		w.store.Age(t)
		go func() { w.hub.CleanUp(context.Background()); close(cleaned) }()
		time.Sleep(100 * time.Millisecond)
	})
	_, err = w.hub.ConfirmLogin(t.Context(), id)
	w.ok(err)
	<-cleaned
	if len(w.service.SignedOut) != 1 {
		t.Errorf("only the old session should be signed out: %v", w.service.SignedOut)
	}
}

func TestStartingAgain(t *testing.T) {
	w := setUp(t)
	account, _ := w.account("bot")
	channel := w.connect(account.ID, "!room")
	w.hub.Stop()

	again := hub.New(w.store.Store, map[string]service.Provider{"fake": w.service}, func(hub.News) {}, slog.Default())
	defer again.Stop()
	w.ok(again.Start(t.Context()))
	_, err := again.Send(t.Context(), channel, "key", service.Message{Text: "hi"})
	w.ok(err)
}

// --- removal -----------------------------------------------------------------

func TestWhatRailsNoLongerHasGoesAway(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	shared := w.connect(account.ID, "!shared")
	w.connect(account.ID, "!shared")
	w.connect(account.ID, "!left")
	w.store.Age(t)

	w.ok(w.hub.Inventory(t.Context(), []store.ID{account.ID}, []store.ID{shared}))
	w.hub.CleanUp(t.Context())
	if !session.Has("leave !left") || session.Has("leave !shared") {
		t.Errorf("should leave the unused room only: %v", session.Log)
	}

	w.ok(w.hub.Inventory(t.Context(), nil, nil))
	w.hub.CleanUp(t.Context())
	_, err := w.hub.Account(t.Context(), account.ID)
	w.ok(err) // not at once

	w.store.Age(t)
	w.service.SignOutError = service.NewError(service.Unavailable, "down")
	w.hub.CleanUp(t.Context())
	_, err = w.hub.Account(t.Context(), account.ID)
	w.ok(err) // tries again

	w.service.SignOutError = nil
	w.hub.CleanUp(t.Context())
	_, err = w.hub.Account(t.Context(), account.ID)
	w.kind(err, service.Refused)
	if !w.service.HasSignedOut("secret of bot") {
		t.Error("should be signed out")
	}
}

func TestAnAccountRailsJustForgotCanBeSetUpAnew(t *testing.T) {
	w := setUp(t)
	old, _ := w.account("bot")
	w.store.Age(t)
	w.ok(w.hub.Inventory(t.Context(), nil, nil))
	if account, _ := w.account("bot"); account.ID == old.ID {
		t.Error("should be a new one")
	}
}

func TestRemovingAnAccountAtOnce(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	w.connect(account.ID, "!room")
	w.ok(w.hub.RemoveAccount(t.Context(), account.ID))
	if !session.Has("leave !room") || !w.service.HasSignedOut("secret of bot") {
		t.Error("should leave and sign out")
	}
	w.ok(w.hub.RemoveAccount(t.Context(), account.ID)) // gone already
}

func TestRemovingAnAccountNobodyWaitsFor(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	w.connect(account.ID, "!one")
	w.connect(account.ID, "!two")
	ctx, cancel := context.WithCancel(t.Context())
	session.Leaving = cancel
	w.ok(w.hub.RemoveAccount(ctx, account.ID))
	if !session.Has("leave !one") || !session.Has("leave !two") {
		t.Errorf("should leave all rooms: %v", session.Log)
	}
}

func TestLosingARoom(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	session.Listener.Left(t.Context(), "!elsewhere")
	session.Listener.Left(t.Context(), "!room")
	if len(w.news) != 1 || !w.told(hub.News{Channel: channel, Lost: true}) {
		t.Errorf("Rails should hear of it: %v", w.news)
	}
}

// --- connecting a room -------------------------------------------------------

func TestInvitationsOnlyCountWhileSomeoneIsConnectingARoom(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	session.Listener.Invited(t.Context(), "!early")
	time.Sleep(50 * time.Millisecond)
	if session.Has("join !early") {
		t.Fatal("nobody is waiting")
	}

	w.ok(w.hub.Expect(t.Context(), account.ID, time.Now().Add(time.Hour)))
	w.eventually("joins", func() bool { return session.Has("join !early") })
	session.Listener.Invited(t.Context(), "!now")
	w.eventually("joins", func() bool { return session.Has("join !now") })

	session.Listener.Joined(t.Context(), "!now")
	session.Listener.Joined(t.Context(), "!now")
	greetings := func() (n int) {
		session.With(func() {
			for _, line := range session.Log {
				if strings.HasPrefix(line, "send !now greeting") {
					n++
				}
			}
		})
		return
	}
	w.eventually("greets", func() bool { return greetings() > 0 })
	time.Sleep(50 * time.Millisecond)
	if greetings() != 1 {
		t.Error("one greeting is enough")
	}

	w.ok(w.hub.Expect(t.Context(), account.ID, time.Time{}))
	session.Listener.Invited(t.Context(), "!late")
	time.Sleep(50 * time.Millisecond)
	if session.Has("join !late") {
		t.Error("nobody is waiting any more")
	}

	w.store.Age(t)
	w.hub.CleanUp(t.Context())
	if !session.Has("leave !now") || !session.Has("leave !early") {
		t.Error("should not stay where nobody posts a code")
	}
}

func TestTheGreetingSaysWhatIsWrongWithTheRoom(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	session.With(func() { session.Refuse["!public"] = "It is public." })
	w.ok(w.hub.Expect(t.Context(), account.ID, time.Now().Add(time.Hour)))
	session.Listener.Invited(t.Context(), "!public")
	w.eventually("joins", func() bool { return session.Has("join !public") })
	session.Listener.Joined(t.Context(), "!public")
	w.eventually("greets", func() (found bool) {
		session.With(func() {
			for _, line := range session.Log {
				found = found || strings.Contains(line, "It is public.")
			}
		})
		return
	})
	_, err := w.hub.Connect(t.Context(), account.ID, "!public")
	w.kind(err, service.Refused)
}

func TestNotInMoreThanSoManyRooms(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	w.ok(w.hub.Expect(t.Context(), account.ID, time.Now().Add(time.Hour)))
	for i := range 20 {
		room := fmt.Sprintf("!%d", i)
		session.Listener.Invited(t.Context(), room)
		w.eventually("joins", func() bool { return session.Has("join " + room) })
		w.eventually("notes it", func() bool {
			v, err := w.store.Visit(t.Context(), account.ID, room)
			return err == nil && !v.JoinedAt.IsZero()
		})
	}
	session.Listener.Invited(t.Context(), "!more")
	time.Sleep(50 * time.Millisecond)
	if session.Has("join !more") {
		t.Error("the others should get time to post their code")
	}
	w.store.Age(t)
	session.Listener.Invited(t.Context(), "!more")
	w.eventually("makes room", func() bool { return session.Has("leave !0") && session.Has("join !more") })
}

func TestConnectCodes(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!used")
	say := func(id, room, text string, protected bool) {
		session.Listener.Happened(t.Context(), service.Event{ID: id, Room: room, Sender: "@me", Kind: service.Text, Text: text, Protected: protected})
	}
	say("$1", "!new", " connect 12-ABCD1234 ", true)
	say("$2", "!unencrypted", "connect 13-ABCD1234", false)
	say("$3", "!used", "connect 14-ABCD1234", true) // another instance's bot
	say("$4", "!new", "please connect 12-ABCD1234", true)
	say("$5", "!new", "link 12-ABCD1234", true)

	if got := w.texts(w.hub.Codes(t.Context(), account.ID, 0)); got != "connect 12-ABCD1234, connect 13-ABCD1234, connect 14-ABCD1234" {
		t.Error(got)
	}
	if !w.told(hub.News{Account: account.ID}) {
		t.Error("Rails should hear of it")
	}
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "" {
		t.Error(got)
	}
	w.ok(w.hub.Answer(t.Context(), account.ID, "key", "!new", service.ReplyTo{EventID: "$1", Sender: "@me"}, "Not valid."))
	if !session.Has("send !new key Not valid.") {
		t.Error("should answer")
	}
}

// --- events ------------------------------------------------------------------

func TestOnlyWhatIsMeantForABotIsKept(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	one, two := w.connect(account.ID, "!room"), w.connect(account.ID, "!room")
	elsewhere := w.connect(account.ID, "!elsewhere")
	card, err := w.hub.Send(t.Context(), one, "card-1", service.Message{Text: "card"})
	w.ok(err)

	n := 0
	happens := func(kind, target, text string, protected bool) {
		n++
		session.Listener.Happened(t.Context(), service.Event{ID: fmt.Sprintf("$%d", n), Room: "!room", Sender: fmt.Sprintf("@%d", n), Kind: kind, Target: target, Text: text, Protected: protected})
	}
	happens(service.Text, "", "Has anyone seen the new one?", true)
	happens(service.Text, "", "approve", true)
	happens(service.Text, card, "don't approve yet", true)
	happens(service.Text, "$other", "approve", true)
	happens(service.Text, card, "approve", false) // forged
	happens(service.Text, "", "link 1-ABC", false)
	happens(service.Reaction, "$other", "✅", true)
	happens(service.Reaction, "$other", "👍", true)
	if got := w.texts(w.hub.Events(t.Context(), one, 0)); got != "" {
		t.Fatal(got)
	}

	happens(service.Reaction, card, "✅️", true)
	happens(service.Text, card, "Reject", true)
	happens(service.Text, "", "link 1-ABC", true)
	happens(service.Reaction, card, "👍🏽", true)
	happens(service.Reaction, card, "👎️", true)
	if got := w.texts(w.hub.Events(t.Context(), one, 0)); got != "Reject, link 1-ABC" {
		t.Error("reactions can still be taken back, got", got)
	}
	w.becomes(one, "Reject, link 1-ABC, ✅, 👍, 👎")
	// Another instance's bot in the same room gets codes, but not what was said to
	// the first one's cards.
	if got := w.texts(w.hub.Events(t.Context(), two, 0)); got != "link 1-ABC" {
		t.Error(got)
	}
	if got := w.texts(w.hub.Events(t.Context(), elsewhere, 0)); got != "" {
		t.Error(got)
	}
	if !w.told(hub.News{Channel: one}) || w.told(hub.News{Channel: elsewhere}) {
		t.Error("Rails should hear of the right one")
	}
}

// The bot says it didn't understand, but nothing of what was said is kept.
func TestWhatTheBotDoesNotUnderstandIsKeptWithoutItsText(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)

	n := 0
	happens := func(kind, target, replyTo, text string, protected bool) {
		n++
		session.Listener.Happened(t.Context(), service.Event{ID: fmt.Sprintf("$%d", n), Room: "!room", Sender: "@me",
			Kind: kind, Target: target, ReplyTo: replyTo, Text: text, Protected: protected})
	}
	happens(service.Text, card, "", "Looks like spam to me", true)       // talking in its thread
	happens(service.Text, card, "$colleague", "Agreed, it's spam", true) // answering someone else there
	happens(service.Text, card, card, "maybe later", false)              // forged
	happens(service.Reaction, "", "", "👍", true)
	happens(service.Text, card, card, "maybe later", true)
	happens(service.Reaction, card, "", "🎉", true)

	list, _, err := w.hub.Events(t.Context(), channel, 0)
	w.ok(err)
	got := []string{}
	for _, e := range list {
		got = append(got, e.ID+" "+e.Kind+" "+e.Target+" "+e.Text)
	}
	if want := "$5 unclear " + card + " |$6 unclear " + card + " "; strings.Join(got, "|") != want {
		t.Errorf("got %q, want %q", strings.Join(got, "|"), want)
	}
}

func TestAReactionFasterThanTheHomeserversAnswer(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	session.With(func() { session.SendError = service.NewError(service.Unavailable, "no answer") })
	_, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.kind(err, service.Unavailable)
	session.Listener.Happened(t.Context(), service.Event{ID: "$1", Room: "!room", Sender: "@me", Kind: service.Reaction, Target: "message-1", Text: "✅"})
	w.becomes(channel, "✅") // it may have been posted after all
}

func (w *world) becomes(channel store.ID, want string) {
	w.Helper()
	got := ""
	for range 200 {
		if got = w.texts(w.hub.Events(w.Context(), channel, 0)); got == want {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	w.Fatalf("got %q, want %q", got, want)
}

func TestReactionsCanBeTakenBack(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)
	react := func(id, sender, emoji string) {
		session.Listener.Happened(t.Context(), service.Event{ID: id, Room: "!room", Sender: sender, Kind: service.Reaction, Target: card, Text: emoji, Protected: true})
	}

	react("$1", "@slip", "❌")
	react("$2", "@sure", "👍")
	session.Listener.TakenBack(t.Context(), "!room", "$1")
	session.Listener.TakenBack(t.Context(), "!elsewhere", "$2")
	session.Listener.TakenBack(t.Context(), "!room", "$unknown")
	w.becomes(channel, "👍")
	if !w.told(hub.News{Channel: channel}) {
		t.Error("Rails should hear of it")
	}

	// Both ways: neither, until only one is left. Others aren't held up.
	react("$3", "@torn", "✅")
	react("$4", "@torn", "❌")
	react("$5", "@sure", "👎")
	w.becomes(channel, "👍, 👎")
	time.Sleep(3 * w.hub.UndoWithin)
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "👍, 👎" {
		t.Error(got)
	}
	session.Listener.TakenBack(t.Context(), "!room", "$3")
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "👍, 👎" {
		t.Error("the one left should wait anew, got", got)
	}
	w.becomes(channel, "👍, 👎, ❌")
}

func TestHeldReactionsSurviveARestart(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)
	session.Listener.Happened(t.Context(), service.Event{ID: "$1", Room: "!room", Sender: "@me", Kind: service.Reaction, Target: card, Text: "✅"})
	w.hub.Stop()
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "" {
		t.Fatal("too late to test this, got", got)
	}

	w.hub = hub.New(w.store.Store, map[string]service.Provider{"fake": w.service}, func(hub.News) {}, slog.New(slog.NewTextHandler(t.Output(), nil)))
	w.hub.UndoWithin = 100 * time.Millisecond
	t.Cleanup(w.hub.Stop)
	w.ok(w.hub.Start(t.Context()))
	w.becomes(channel, "✅")
}

func TestOldNewsDecidesNothing(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)
	react := func(id, sender, emoji string) {
		session.Listener.Happened(t.Context(), service.Event{ID: id, Room: "!room", Sender: sender, Kind: service.Reaction, Target: card, Text: emoji})
	}
	// More than a day, for they were not due yet.
	age := func() { w.store.Age(t); w.store.Age(t) }
	stays := func(want string) {
		t.Helper()
		w.hub.CleanUp(t.Context())
		time.Sleep(3 * w.hub.UndoWithin)
		if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}

	// As if we had been down since.
	react("$1", "@late", "❌")
	age()
	stays("")

	// Reacted both ways a day apart: the later one isn't left to decide alone.
	react("$2", "@torn", "✅")
	age()
	react("$3", "@torn", "❌")
	stays("")
	// But someone taking one back means the other.
	session.Listener.TakenBack(t.Context(), "!room", "$3")
	w.becomes(channel, "✅")

	// Left at that, both are forgotten.
	react("$4", "@torn2", "✅")
	react("$5", "@torn2", "❌")
	age()
	stays("")
	session.Listener.TakenBack(t.Context(), "!room", "$5")
	stays("")
}

func TestNothingIsDecidedWhileTheServiceCannotBeAsked(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)
	session.With(func() { session.ExistsError = service.NewError(service.Unavailable, "down") })
	for id, emoji := range map[string]string{"$slip": "❌", "$sure": "✅"} {
		session.Listener.Happened(t.Context(), service.Event{ID: id, Room: "!room", Sender: "@" + id, Kind: service.Reaction, Target: card, Text: emoji})
	}
	time.Sleep(3 * w.hub.UndoWithin)
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "" {
		t.Error("should wait, got", got)
	}
	// It is back, but we haven't heard yet that one was taken back.
	session.With(func() { session.ExistsError, session.Deleted["$slip"] = nil, true })
	w.hub.CleanUp(t.Context())
	w.becomes(channel, "✅")
}

func TestSigningOutForgetsHeldReactions(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Text: "card"})
	w.ok(err)
	session.Listener.Happened(t.Context(), service.Event{ID: "$1", Room: "!room", Sender: "@me", Kind: service.Reaction, Target: card, Text: "❌"})
	w.ok(w.store.MarkSignedOut(t.Context(), account.ID))
	time.Sleep(3 * w.hub.UndoWithin)
	if got := w.texts(w.hub.Events(t.Context(), channel, 0)); got != "" {
		t.Error(got)
	}
}

// --- buttons -----------------------------------------------------------------

func TestCardsHaveButtonsUntilTheyAreClosed(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	// The homeserver has enough for a moment. The card doesn't wait for that.
	session.With(func() {
		session.ReactError = &service.Error{Kind: service.RateLimited, RetryAfter: 100 * time.Millisecond}
	})
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Card: &service.Card{Title: "New"}})
	w.ok(err)
	time.Sleep(50 * time.Millisecond)
	session.With(func() { session.ReactError = nil })
	w.eventually("both buttons", func() bool { return session.Has("react !room "+card+" ✅") && session.Has("react !room "+card+" ❌") })

	w.eventually("it is closed", func() bool {
		_, err = w.hub.Edit(t.Context(), channel, "close-1", card, service.Message{Text: "done"})
		return err == nil
	})
	w.eventually("the buttons are gone", func() bool {
		return session.Has("remove !room reaction-card-1-approve") && session.Has("remove !room reaction-card-1-reject")
	})
}

func TestCardsWorkWhereTheBotMayNotReact(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	channel := w.connect(account.ID, "!room")
	session.With(func() { session.ReactError = service.NewError(service.Refused, "no") })
	card, err := w.hub.Send(t.Context(), channel, "card-1", service.Message{Card: &service.Card{Title: "New"}})
	w.ok(err)
	_, err = w.hub.Edit(t.Context(), channel, "close-1", card, service.Message{Text: "done"})
	w.ok(err)
	_, err = w.hub.Send(t.Context(), channel, "text-1", service.Message{Text: "only cards have buttons"})
	w.ok(err)
	w.hub.Stop()
	session.With(func() {
		if len(session.Log) != 3 {
			t.Error(session.Log)
		}
	})
}

// --- messages ----------------------------------------------------------------

func TestTheSameKeyPostsOnce(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	one, two := w.connect(account.ID, "!room"), w.connect(account.ID, "!room")
	first, err := w.hub.Send(t.Context(), one, "card-1", service.Message{Text: "card"})
	w.ok(err)
	again, err := w.hub.Send(t.Context(), one, "card-1", service.Message{Text: "card"})
	w.ok(err)
	other, err := w.hub.Send(t.Context(), two, "card-1", service.Message{Text: "card"})
	w.ok(err)
	if first != again || first == other {
		t.Error(first, again, other)
	}
	edit, err := w.hub.Edit(t.Context(), one, "close-1", first, service.Message{Text: "done", URL: "https://x"})
	w.ok(err)
	if edit == first || !session.Has("edit !room message-1 done https://x") {
		t.Error(edit, session.Log)
	}
	w.ok(w.hub.Remove(t.Context(), one, "remove-1", first))
	if !session.Has("remove !room message-1") {
		t.Error(session.Log)
	}
}

func TestChannelsTakeTurns(t *testing.T) {
	w := setUp(t)
	account, session := w.account("bot")
	busy, quiet := w.connect(account.ID, "!busy"), w.connect(account.ID, "!quiet")
	_, err := w.hub.Send(t.Context(), busy, "1", service.Message{Text: "1"})
	w.ok(err)
	session.With(func() {
		session.SendError = &service.Error{Kind: service.RateLimited, RetryAfter: 200 * time.Millisecond}
	})
	_, err = w.hub.Send(t.Context(), busy, "2", service.Message{Text: "2"})
	w.kind(err, service.RateLimited)
	_, err = w.hub.Send(t.Context(), quiet, "1", service.Message{Text: "1"})
	w.kind(err, service.RateLimited)

	time.Sleep(250 * time.Millisecond)
	_, err = w.hub.Send(t.Context(), busy, "2", service.Message{Text: "2"})
	w.kind(err, service.RateLimited) // not its turn
	_, err = w.hub.Send(t.Context(), quiet, "1", service.Message{Text: "1"})
	w.ok(err)
	_, err = w.hub.Send(t.Context(), busy, "2", service.Message{Text: "2"})
	w.ok(err)
}
