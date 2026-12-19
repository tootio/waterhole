package api_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/tootio/waterhole/chat/api"
	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/service/fake"
	"github.com/tootio/waterhole/chat/store"
	"github.com/tootio/waterhole/chat/store/storetest"
)

func TestTheWholeWay(t *testing.T) {
	provider := fake.New()
	log := slog.New(slog.NewTextHandler(t.Output(), nil))
	h := hub.New(storetest.Open(t).Store, map[string]service.Provider{"fake": provider}, func(hub.News) {}, log)
	h.UndoWithin = 0
	t.Cleanup(h.Stop)
	server := httptest.NewServer(api.Handler(h, log))
	t.Cleanup(server.Close)

	ask := func(status int, method, path, body string) map[string]any {
		t.Helper()
		req, _ := http.NewRequestWithContext(t.Context(), method, server.URL+path, strings.NewReader(body))
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		text, _ := io.ReadAll(res.Body)
		if res.StatusCode != status {
			t.Fatalf("%s %s: HTTP %d %s", method, path, res.StatusCode, text)
		}
		var answer map[string]any
		decoder := json.NewDecoder(bytes.NewReader(text))
		decoder.UseNumber() // ids are too long for a float's usual format
		if err := decoder.Decode(&answer); err != nil {
			t.Fatalf("%s %s: %s", method, path, text)
		}
		return answer
	}
	is := func(got, want any) {
		t.Helper()
		if fmt.Sprint(got) != fmt.Sprint(want) {
			t.Fatalf("got %v, want %v", got, want)
		}
	}

	ask(200, "GET", "/v1/health", "")
	login := ask(200, "POST", "/v1/logins", `{"provider": "fake", "server": "example.org", "redirect_uri": "https://waterhole.example/back"}`)
	is(login["method"], "browser")
	is(login["state"], "state")
	path := "/v1/logins/" + login["id"].(string)
	is(ask(200, "POST", path+"/finish", `{}`)["waiting"], true)
	is(ask(200, "POST", path+"/finish", `{"code": "bot"}`)["name"], "bot")
	account := fmt.Sprint("/v1/accounts/", ask(200, "POST", path+"/confirm", "")["id"])
	is(ask(200, "GET", account, "")["signed_out"], false)
	ask(200, "PUT", account+"/expecting", `{"until": "2100-01-01T00:00:00Z"}`)
	ask(200, "PUT", account+"/expecting", `{"until": null}`)

	session := provider.Session("bot")
	session.Listener.Happened(t.Context(), service.Event{ID: "$1", Room: "!room", Sender: "@me", Kind: service.Text, Text: "connect 1-ABC", Protected: true})
	codes := ask(200, "GET", account+"/events?after=0", "")
	is(len(codes["events"].([]any)), 1)
	ask(200, "POST", account+"/answers", `{"key": "k", "room": "!room", "to": {"event": "$1", "sender": "@me"}, "text": "No."}`)
	connected := ask(200, "POST", account+"/channels", `{"room": "!room"}`)
	is(connected["name"], "Name of !room")
	channel := fmt.Sprint("/v1/channels/", connected["id"])
	ask(200, "GET", channel, "")

	start := ask(200, "GET", channel+"/events", "")
	is(start["events"], "[]")
	card := ask(200, "POST", channel+"/messages", `{"key": "card-1", "card": {"title": "New", "rows": [["Flags", "none"]], "url": "https://x", "notes": []}}`)["id"]
	session.Listener.Happened(t.Context(), service.Event{ID: "$2", Room: "!room", Sender: "@me", Kind: service.Reaction, Target: card.(string), Text: "✅"})
	var events []any
	for range 100 {
		if events = ask(200, "GET", fmt.Sprint(channel, "/events?after=", start["last"]), "")["events"].([]any); len(events) > 0 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	is(len(events), 1)
	is(events[0].(map[string]any)["target"], card)
	ask(200, "PUT", channel+"/messages", fmt.Sprintf(`{"key": "close-1", "id": %q, "text": "Done."}`, card))
	ask(200, "DELETE", channel+"/messages", fmt.Sprintf(`{"key": "remove-1", "id": %q}`, card))

	// What goes wrong.
	session.With(func() {
		session.SendError = &service.Error{Kind: service.RateLimited, Message: "slow", RetryAfter: 1500e6}
	})
	limited := ask(422, "POST", channel+"/messages", `{"key": "2", "text": "hi"}`)
	is(limited["error"], "rate_limited")
	is(limited["retry_after"], 2)
	is(ask(422, "GET", "/v1/channels/"+store.NewID().String(), "")["error"], "refused")
	for _, bad := range [][3]string{
		{"GET", "/v1/channels/x", ""}, {"GET", channel + "/events?after=x", ""}, {"POST", channel + "/messages", "{"},
		{"POST", channel + "/messages", `{"text": "no key"}`}, {"PUT", "/v1/inventory", `{"accounts": []}`},
	} {
		ask(400, bad[0], bad[1], bad[2])
	}
	ask(200, "PUT", "/v1/inventory", `{"accounts": [], "channels": []}`)
	ask(200, "DELETE", account, "")
	is(ask(422, "GET", account, "")["error"], "refused")
}
