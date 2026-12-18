package main

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/store"
)

func env(values map[string]string) func(string) string {
	return func(name string) string { return values[name] }
}

const key = "5d1b8f0e7c3a49d2b6e4f1a08c97d35e6b2f4a81c0d9e7f3"

func TestNothingIsNeededWhileChatBotsAreOff(t *testing.T) {
	for _, value := range []string{"", "false", "0", "off"} {
		c, err := readConfig(env(map[string]string{"WATERHOLE_CHAT_BOTS": value}))
		if err != nil || c.enabled {
			t.Errorf("%q: enabled %v, %v", value, c.enabled, err)
		}
		if health(c) != 0 {
			t.Error("a container with nothing to do is healthy")
		}
	}
	// For Rails, only those above mean off.
	if c, _ := readConfig(env(map[string]string{"WATERHOLE_CHAT_BOTS": "False"})); !c.enabled {
		t.Error("Rails shows chat bots")
	}
}

func TestWhatIsMissingIsNamed(t *testing.T) {
	_, err := readConfig(env(map[string]string{"WATERHOLE_CHAT_BOTS": "true", "WATERHOLE_CHAT_KEY": key}))
	if err == nil || !strings.Contains(err.Error(), "WATERHOLE_HOST") {
		t.Error(err)
	}
	_, err = readConfig(env(map[string]string{"WATERHOLE_CHAT_BOTS": "true", "WATERHOLE_HOST": "waterhole.example"}))
	if err == nil || !strings.Contains(err.Error(), "WATERHOLE_CHAT_KEY") {
		t.Error(err)
	}
}

func TestTheDatabaseIsTheOneRailsCreates(t *testing.T) {
	base := map[string]string{"WATERHOLE_CHAT_BOTS": "true", "WATERHOLE_HOST": "waterhole.example", "WATERHOLE_CHAT_KEY": key,
		"RAILS_ENV": "production", "DB_HOST": "db", "DB_USER": "owner", "DB_PASS": "secret", "DB_NAME": "pond"}
	c, err := readConfig(env(base))
	if err != nil {
		t.Fatal(err)
	}
	if d := c.database; d.Host != "db" || d.Port != 5432 || d.User != "owner" || d.Password != "secret" || d.Database != "pond_chat" {
		t.Errorf("%+v", d)
	}
	if c.url != "https://waterhole.example" || c.newsURL != "http://web/internal/chat/news" {
		t.Error(c.url, c.newsURL)
	}

	base["CHAT_DB_HOST"], base["CHAT_DB_PORT"], base["CHAT_DB_NAME"] = "other", "6432", "elsewhere"
	if c, err = readConfig(env(base)); err != nil {
		t.Fatal(err)
	}
	if d := c.database; d.Host != "other" || d.Port != 6432 || d.User != "owner" || d.Database != "elsewhere" {
		t.Errorf("%+v", d)
	}
}

func TestNewsCarriesTheSecretAndNoContent(t *testing.T) {
	var header http.Header
	var body string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		header = r.Header
		data, _ := io.ReadAll(r.Body)
		body = string(data)
	}))
	defer server.Close()
	n := newNews(server.URL, "secret", slog.New(slog.DiscardHandler))
	channel := store.NewID()
	if err := n.post(context.Background(), server.Client(), hub.News{Channel: channel}); err != nil {
		t.Fatal(err)
	}
	if header.Get("Authorization") != "Bearer secret" || body != `{"channel":"`+channel.String()+`"}` {
		t.Error(header, body)
	}

	// Nobody reads it: telling must not wait.
	for range 1000 {
		n.Tell(hub.News{Channel: channel})
	}
}

func TestTheSocketIsPrivateAndNeverTakenOver(t *testing.T) {
	// Short: a socket's path may only be about 100 characters long.
	dir, err := os.MkdirTemp("", "wh")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "chat.sock")

	// What a killed process leaves behind.
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	first, err := listen(path)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	if info, _ := os.Stat(path); info.Mode().Perm() != 0o600 {
		t.Error(info.Mode())
	}
	if _, err := listen(path); err == nil {
		t.Error("took over the socket of a running process")
	}
}
