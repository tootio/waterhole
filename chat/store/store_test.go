package store_test

import (
	"bytes"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
	"github.com/tootio/waterhole/chat/store/storetest"
)

func must[T any](t *testing.T) func(T, error) T {
	return func(value T, err error) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return value
	}
}

func TestSecretsSurviveAndAreEncrypted(t *testing.T) {
	config, ctx := storetest.Config(t), t.Context()
	s := must[*store.Store](t)(store.Open(ctx, config, storetest.Keys))
	a := must[store.Account](t)(s.CreateAccount(ctx, "matrix", service.SignedIn{Name: "@bot:a", Server: "https://a", Secret: []byte("token")}))
	if err := s.SaveSecret(ctx, a.ID, []byte("newer token")); err != nil {
		t.Fatal(err)
	}
	if err := s.SaveIdentity(ctx, "matrix", "@bot:a", []byte("identity")); err != nil {
		t.Fatal(err)
	}
	s.Close()

	s = must[*store.Store](t)(store.Open(ctx, config, storetest.Keys))
	if a = must[store.Account](t)(s.Account(ctx, a.ID)); string(a.Secret) != "newer token" {
		t.Errorf("got %q", a.Secret)
	}
	if identity := must[[]byte](t)(s.Identity(ctx, "matrix", "@bot:a")); string(identity) != "identity" {
		t.Errorf("got %q", identity)
	}
	if none, err := s.Identity(ctx, "matrix", "@other:a"); none != nil || err != nil {
		t.Errorf("got %q %v", none, err)
	}
	s.Close()

	other, err := store.NewKeys("another key that is long enough!!")
	if err != nil {
		t.Fatal(err)
	}
	s = must[*store.Store](t)(store.Open(ctx, config, other))
	defer s.Close()
	if _, err := s.Account(ctx, a.ID); err == nil || !strings.Contains(err.Error(), "drop the chat process's database") {
		t.Error("another key should not open it, and it should say what to do:", err)
	}
}

func TestAShortKeyIsRefused(t *testing.T) {
	if _, err := store.NewKeys("short"); err == nil {
		t.Error("expected an error")
	}
	if bytes.Equal(storetest.Keys.Account(store.NewID()), storetest.Keys.Account(store.NewID())) {
		t.Error("accounts should have different keys")
	}
}

func TestOnlyOneProcessUsesTheDatabase(t *testing.T) {
	config := storetest.Config(t)
	s := must[*store.Store](t)(store.Open(t.Context(), config, storetest.Keys))
	opened := make(chan *store.Store)
	go func() {
		second, err := store.Open(t.Context(), config, storetest.Keys)
		if err != nil {
			t.Error(err)
		}
		opened <- second
	}()
	select {
	case <-opened:
		t.Fatal("the second one should wait")
	case <-time.After(300 * time.Millisecond):
	}
	s.Close()
	select {
	case second := <-opened:
		second.Close()
	case <-time.After(10 * time.Second):
		t.Fatal("the second one should take over")
	}
}

func TestEvents(t *testing.T) {
	s, ctx := storetest.Open(t), t.Context()
	a := must[store.Account](t)(s.CreateAccount(ctx, "matrix", service.SignedIn{Name: "@bot:a"}))
	one := must[store.Channel](t)(s.CreateChannel(ctx, a.ID, "!room"))
	two := must[store.Channel](t)(s.CreateChannel(ctx, a.ID, "!room"))
	record := func(channel store.ID, id string) {
		t.Helper()
		if err := s.Record(ctx, a.ID, channel, service.Event{ID: id, Room: "!room", Sender: "@me:a", Kind: service.Text, Text: id}); err != nil {
			t.Fatal(err)
		}
	}
	read := func(channel store.ID, after int64, want ...string) int64 {
		t.Helper()
		events, last, err := s.Events(ctx, a.ID, channel, after)
		if err != nil {
			t.Fatal(err)
		}
		got := []string{}
		for _, e := range events {
			got = append(got, e.ID)
		}
		if len(got) != len(want) {
			t.Fatalf("got %v, want %v", got, want)
		}
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("got %v, want %v", got, want)
			}
		}
		return last
	}

	record(one.ID, "old")
	start := read(one.ID, -1)
	record(one.ID, "a")
	record(one.ID, "a") // told twice
	record(one.ID, "b")
	record(two.ID, "c")
	record(store.ID{}, "code")

	last := read(one.ID, start, "a", "b")
	read(one.ID, start, "a", "b") // the answer got lost
	if read(one.ID, last) != last {
		t.Error("with nothing new, the number should stay")
	}
	read(one.ID, 0) // deleted once dealt with
	read(two.ID, 0, "c")
	read(store.ID{}, 0, "code")
}

func TestInventory(t *testing.T) {
	s, ctx := storetest.Open(t), t.Context()
	kept := must[store.Account](t)(s.CreateAccount(ctx, "matrix", service.SignedIn{Name: "@kept:a"}))
	gone := must[store.Account](t)(s.CreateAccount(ctx, "matrix", service.SignedIn{Name: "@gone:a"}))
	first := must[store.Channel](t)(s.CreateChannel(ctx, kept.ID, "!a"))
	second := must[store.Channel](t)(s.CreateChannel(ctx, kept.ID, "!b"))
	inventory := func(accounts, channels []store.ID) {
		t.Helper()
		if err := s.Inventory(ctx, accounts, channels); err != nil {
			t.Fatal(err)
		}
	}
	missing := func(id store.ID) bool {
		t.Helper()
		return !must[store.Account](t)(s.Account(ctx, id)).MissingSince.IsZero()
	}

	// Rails may have put its list together right before these came to be.
	inventory(nil, nil)
	if missing(gone.ID) {
		t.Error("a new account should not count as missing")
	}
	if _, err := s.Channel(ctx, second.ID); err != nil {
		t.Error("a new channel should stay:", err)
	}

	s.Age(t)
	inventory([]store.ID{kept.ID}, []store.ID{first.ID})
	if missing(kept.ID) || !missing(gone.ID) {
		t.Error("only the one Rails doesn't have should be missing")
	}
	if _, err := s.Channel(ctx, second.ID); !errors.Is(err, store.ErrNotFound) {
		t.Error("the channel should be gone:", err)
	}
	if visits := must[[]store.Visit](t)(s.Visits(ctx, kept.ID)); len(visits) != 1 || visits[0].Room != "!b" || time.Since(visits[0].JoinedAt) < time.Hour {
		t.Errorf("its room should be left next: %v", visits)
	}
	inventory([]store.ID{kept.ID, gone.ID}, []store.ID{first.ID})
	if missing(gone.ID) {
		t.Error("it came back")
	}
}

func TestAccountsHaveDatabasesOfTheirOwn(t *testing.T) {
	s, ctx := storetest.Open(t), t.Context()
	ids := []store.ID{store.NewID(), store.NewID()}
	for _, id := range ids {
		db, err := s.Database(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		defer db.Close()
		if _, err := db.Exec(ctx, `CREATE TABLE things (id int)`); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.DropDatabase(ctx, ids[0]); err != nil {
		t.Fatal(err)
	}
	db, err := s.Database(ctx, ids[1])
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(ctx, `SELECT * FROM things`); err != nil {
		t.Error("the other one should be untouched:", err)
	}
}

// An id that Rails remembers must never come to mean something else, not even
// when this database was lost and begins anew.
func TestIDsDontBeginAgain(t *testing.T) {
	ids := map[store.ID]bool{}
	for range 2 {
		s := storetest.Open(t)
		account, err := s.CreateAccount(t.Context(), "matrix", service.SignedIn{Name: "@bot:example.org", Server: "x", Secret: []byte("x")})
		if err != nil {
			t.Fatal(err)
		}
		channel, err := s.CreateChannel(t.Context(), account.ID, "!room:example.org")
		if err != nil {
			t.Fatal(err)
		}
		ids[account.ID], ids[channel.ID] = true, true
	}
	if len(ids) != 4 {
		t.Error("ids were used again:", ids)
	}
}

// Rails derives the same one; the value is in test/clients/chat_process_test.rb, too.
func TestTheSecretRailsKnows(t *testing.T) {
	keys, err := store.NewKeys("0123456789abcdef0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	if got := keys.News(); got != "7249928a250fe379d0110e3d6827d1140455b592fd0f1e2cd1e81ebb3ccb880e" {
		t.Error(got)
	}
}
