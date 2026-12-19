//go:build matrixserver

// Runs the whole process' code against a real homeserver; see
// script/matrix-server. Not in CI.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/rs/zerolog"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/crypto"
	"maunium.net/go/mautrix/crypto/cryptohelper"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"github.com/tootio/waterhole/chat/api"
	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/matrix"
	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
	"github.com/tootio/waterhole/chat/store/storetest"
)

const server = "http://localhost:8018"

type check struct {
	*testing.T
	url string
}

func (c check) ask(method, path string, body, into any) error {
	c.Helper()
	data, _ := json.Marshal(body)
	req, _ := http.NewRequest(method, c.url+path, bytes.NewReader(data))
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		c.Fatal(err)
	}
	defer res.Body.Close()
	text, _ := io.ReadAll(res.Body)
	if res.StatusCode != 200 {
		return fmt.Errorf("%s", text)
	}
	if into != nil {
		if err := json.Unmarshal(text, into); err != nil {
			c.Fatal(string(text))
		}
	}
	return nil
}

func (c check) must(method, path string, body, into any) {
	c.Helper()
	if err := c.ask(method, path, body, into); err != nil {
		c.Fatal(method, path, err)
	}
}

func (c check) eventually(what string, condition func() bool) {
	c.Helper()
	for range 60 {
		if condition() {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	c.Fatal("never happened: " + what)
}

// newAccount makes one for each run: an app can't replace the identity that an
// earlier run gave an account, and the bot refuses accounts that have one.
func newAccount(c check, name string) string {
	c.Helper()
	name = fmt.Sprint(name, time.Now().UnixNano())
	if err := exec.Command("../script/matrix-server", "user", name).Run(); err != nil {
		c.Fatal("is script/matrix-server up? ", err)
	}
	return name
}

// person has an app with encryption, and reads along.
type person struct {
	*mautrix.Client
	seen chan *event.Event
}

func newPerson(c check, name string) *person {
	name = newAccount(c, name)
	device := fmt.Sprintf("CHECK%d", time.Now().UnixNano())
	token, err := exec.Command("../script/matrix-server", "token", name, device).Output()
	if err != nil {
		c.Fatal(err)
	}
	client, _ := mautrix.NewClient(server, id.UserID("@"+name+":localhost"), strings.TrimSpace(string(token)))
	client.DeviceID = id.DeviceID(device)
	client.StateStore = mautrix.NewMemoryStateStore()
	helper, err := cryptohelper.NewCryptoHelper(client, []byte("x"), crypto.NewMemoryStore(nil))
	if err != nil {
		c.Fatal(err)
	}
	if err := helper.Init(c.Context()); err != nil {
		c.Fatal(err)
	}
	client.Crypto = helper
	if _, err := helper.Machine().GenerateAndVerifyWithRecoveryKey(c.Context()); err != nil {
		c.Fatal(err)
	}
	p := &person{client, make(chan *event.Event, 100)}
	syncer := client.Syncer.(*mautrix.DefaultSyncer)
	syncer.OnEvent(client.StateStoreSyncHandler)
	syncer.OnEventType(event.EventMessage, func(_ context.Context, e *event.Event) {
		if e.Sender != client.UserID {
			p.seen <- e
		}
	})
	go client.SyncWithContext(c.Context())
	return p
}

func (p *person) reads(c check, part string) *event.Event {
	c.Helper()
	deadline := time.After(20 * time.Second)
	for {
		select {
		case e := <-p.seen:
			if strings.Contains(e.Content.AsMessage().Body, part) {
				return e
			}
		case <-deadline:
			c.Fatalf("%s never read %q", p.UserID, part)
		}
	}
}

func (p *person) says(c check, room id.RoomID, text string, to id.EventID) {
	c.Helper()
	content := &event.MessageEventContent{MsgType: event.MsgText, Body: text}
	if to != "" {
		content.RelatesTo = (&event.RelatesTo{}).SetReplyTo(to)
	}
	if _, err := p.SendMessageEvent(c.Context(), room, event.EventMessage, content); err != nil {
		c.Fatal(err)
	}
}

func (p *person) room(c check, encrypted bool) id.RoomID {
	c.Helper()
	req := &mautrix.ReqCreateRoom{Preset: "private_chat", Name: "Moderators"}
	if encrypted {
		req.InitialState = []*event.Event{{Type: event.StateEncryption, Content: event.Content{Parsed: &event.EncryptionEventContent{Algorithm: id.AlgorithmMegolmV1}}}}
	}
	room, err := p.CreateRoom(c.Context(), req)
	if err != nil {
		c.Fatal(err)
	}
	return room.RoomID
}

type events struct {
	Events []struct {
		ID, Room, Sender, Kind, Target, Text string
		Number                               int64
	}
	Last int64
}

func TestAgainstARealHomeserver(t *testing.T) {
	c := check{T: t}
	db := storetest.Open(t)
	level := zerolog.WarnLevel
	if os.Getenv("DEBUG") != "" {
		level = zerolog.DebugLevel
	}
	start := func() func() {
		log := slog.New(slog.NewTextHandler(t.Output(), nil))
		provider := matrix.New("http://localhost:3100", true, zerolog.New(os.Stderr).Level(level))
		h := hub.New(db.Store, map[string]service.Provider{"matrix": provider}, func(hub.News) {}, log)
		if err := h.Start(t.Context()); err != nil {
			t.Fatal(err)
		}
		server := httptest.NewServer(api.Handler(h, log))
		c.url = server.URL
		return func() { server.Close(); h.Stop() }
	}
	stop := start()
	defer func() { stop() }()

	name := newAccount(c, "bot")
	bot := id.UserID("@" + name + ":localhost")

	// Sign in with a device code.
	var login struct{ ID, Method, URL, Code, Name string }
	c.must("POST", "/v1/logins", map[string]any{"provider": "matrix", "server": server}, &login)
	signInAt(c, login.URL, login.Code, name)
	c.eventually("the code is confirmed", func() bool {
		var answer struct {
			Name    string
			Waiting bool
		}
		c.must("POST", "/v1/logins/"+login.ID+"/finish", map[string]any{}, &answer)
		login.Name = answer.Name
		return !answer.Waiting
	})
	if login.Name != string(bot) {
		t.Fatal(login.Name)
	}
	var account struct{ ID store.ID }
	c.must("POST", "/v1/logins/"+login.ID+"/confirm", nil, &account)
	path := fmt.Sprint("/v1/accounts/", account.ID)
	defer func() { c.must("DELETE", path, nil, nil) }()

	// Connecting a room, first an unsuitable one.
	alice := newPerson(c, "alice")
	bob := newPerson(c, "bob")
	c.must("PUT", path+"/expecting", map[string]any{"until": time.Now().Add(10 * time.Minute)}, nil)
	plain, secure := alice.room(c, false), alice.room(c, true)
	for _, room := range []id.RoomID{plain, secure} {
		if _, err := alice.InviteUser(t.Context(), room, &mautrix.ReqInviteUser{UserID: bot}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := alice.InviteUser(t.Context(), secure, &mautrix.ReqInviteUser{UserID: bob.UserID}); err != nil {
		t.Fatal(err)
	}
	if _, err := bob.JoinRoomByID(t.Context(), secure); err != nil {
		t.Fatal(err)
	}
	greetings := map[id.RoomID]string{}
	for range 2 {
		e := alice.reads(c, "Hello!")
		greetings[e.RoomID] = e.Content.AsMessage().Body
		if e.Mautrix.WasEncrypted != (e.RoomID == secure) {
			t.Error("encrypted:", e.Mautrix.WasEncrypted)
		}
	}
	if !strings.Contains(greetings[plain], "not encrypted") || strings.Contains(greetings[secure], "not encrypted") {
		t.Error(greetings)
	}
	alice.says(c, secure, "connect 1-ABCD1234", "")
	var codes events
	c.eventually("the code arrives", func() bool {
		c.must("GET", path+"/events?after=0", nil, &codes)
		return len(codes.Events) == 1
	})
	if codes.Events[0].Room != string(secure) || codes.Events[0].Sender != string(alice.UserID) {
		t.Errorf("%+v", codes)
	}
	if err := c.ask("POST", path+"/channels", map[string]any{"room": plain}, nil); err == nil {
		t.Error("the unencrypted room should be refused")
	}
	connect := func() string {
		var channel struct {
			ID   store.ID
			Name string
		}
		c.must("POST", path+"/channels", map[string]any{"room": secure}, &channel)
		if channel.Name != "Moderators" {
			t.Error(channel)
		}
		return fmt.Sprint("/v1/channels/", channel.ID)
	}
	one, two := connect(), connect()

	// A card, and decisions on it.
	var card struct{ ID string }
	post := map[string]any{"key": "card-1", "card": map[string]any{"title": "New registration: @new", "rows": [][]string{{"Flags", "none"}}, "url": "https://x", "notes": []string{}}}
	c.must("POST", one+"/messages", post, &card)
	for _, p := range []*person{alice, bob} {
		e := p.reads(c, "New registration")
		if !e.Mautrix.WasEncrypted || e.Mautrix.TrustState < id.TrustStateCrossSignedTOFU || string(e.ID) != card.ID {
			t.Errorf("encrypted %v, trust %v", e.Mautrix.WasEncrypted, e.Mautrix.TrustState)
		}
	}
	first := card.ID
	c.must("POST", one+"/messages", post, &card)
	if card.ID != first {
		t.Error("posted twice")
	}
	buttons := func() map[string]int {
		res, err := alice.GetRelations(t.Context(), secure, id.EventID(first), &mautrix.ReqGetRelations{RelationType: event.RelAnnotation})
		if err != nil {
			t.Fatal(err)
		}
		found := map[string]int{}
		for _, e := range res.Chunk {
			e.Content.ParseRaw(event.EventReaction)
			if e.Sender == bot && e.Unsigned.RedactedBecause == nil {
				found[e.Content.AsReaction().RelatesTo.Key]++
			}
		}
		return found
	}
	c.eventually("the card has buttons", func() bool { b := buttons(); return len(b) == 2 && b["✅"] == 1 && b["❌"] == 1 })
	slip, err := bob.SendReaction(t.Context(), secure, id.EventID(first), "❌")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := bob.RedactEvent(t.Context(), secure, slip.EventID); err != nil {
		t.Fatal(err)
	}
	if _, err := alice.SendReaction(t.Context(), secure, id.EventID(first), "✅"); err != nil {
		t.Fatal(err)
	}
	// Said to the bot, but not something it knows: only that it happened arrives.
	bob.says(c, secure, "what do you think?", id.EventID(first))
	bob.says(c, secure, "reject", id.EventID(first))
	var heard events
	c.eventually("both decisions arrive", func() bool {
		c.must("GET", one+"/events?after=0", nil, &heard)
		return len(heard.Events) >= 3
	})
	if e := heard.Events; len(e) != 3 || e[0].Kind+e[0].Text+"|"+e[1].Text+"|"+e[2].Text != "unclear|reject|✅" {
		t.Errorf("%+v", heard)
	}
	var other events
	c.must("GET", two+"/events?after=0", nil, &other)
	if len(other.Events) != 0 {
		t.Errorf("another instance's bot heard %+v", other)
	}

	// Stopped, with something said meanwhile.
	stop()
	bob.says(c, secure, "approve", id.EventID(first))
	stop = start()
	c.eventually("what was missed arrives", func() bool {
		c.must("GET", fmt.Sprint(one, "/events?after=", heard.Last), nil, &heard)
		return len(heard.Events) == 1
	})
	if heard.Events[0].Text != "approve" {
		t.Errorf("%+v", heard)
	}

	c.must("POST", one+"/messages", map[string]any{"key": "reply-1", "text": "Done.", "reply_to": map[string]any{"event": heard.Events[0].ID, "sender": bob.UserID, "thread": first}}, &card)
	if e := bob.reads(c, "Done."); e.Content.AsMessage().RelatesTo.GetThreadParent() != id.EventID(first) {
		t.Error("should be in the card's thread")
	}
	c.must("PUT", one+"/messages", map[string]any{"key": "close-1", "id": first, "text": "Approved.", "url": "https://x"}, &card)
	if e := bob.reads(c, "Approved."); e.Content.AsMessage().RelatesTo.GetReplaceID() != id.EventID(first) {
		t.Error("should replace the card")
	} else if !strings.Contains(e.Content.AsMessage().NewContent.FormattedBody, `href="https://x"`) {
		t.Error("should still link to the registration")
	}
	c.eventually("the buttons are gone", func() bool { return len(buttons()) == 0 })
	if avatar, err := bob.GetAvatarURL(t.Context(), bot); err != nil || avatar.IsEmpty() {
		t.Error("should have a picture", err)
	}
	c.must("DELETE", one+"/messages", map[string]any{"key": "remove-1", "id": first}, nil)
	c.eventually("the card is gone", func() bool {
		e, err := bob.GetEvent(t.Context(), secure, id.EventID(first))
		return err == nil && e.Unsigned.RedactedBecause != nil
	})

	// What Rails no longer has.
	db.Age(t)
	c.must("PUT", "/v1/inventory", map[string]any{"accounts": []store.ID{account.ID}, "channels": []store.ID{}}, nil)
	if err := c.ask("GET", one, nil, nil); err == nil {
		t.Error("the channel should be gone")
	}
}
