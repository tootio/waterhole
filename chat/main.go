// waterhole-chat does all communication with chat services for Waterhole's chat
// bots. Rails asks it over a unix socket (api), and it tells Rails when someone
// did something (news). It never talks to Mastodon.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"github.com/tootio/waterhole/chat/api"
	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/matrix"
	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

func main() {
	log := slog.New(slog.NewTextHandler(os.Stderr, nil))
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	config, err := readConfig(environment)
	checking := len(os.Args) > 1 && os.Args[1] == "health"
	quit := func() {
		// In development, foreman would stop everything else as well (Procfile.dev).
		if config.local && !checking {
			log.Warn("chat bots won't work until this is fixed and the chat process started again")
			<-ctx.Done()
		}
		os.Exit(1)
	}
	if err != nil {
		log.Error("not configured", "error", err)
		quit()
	}
	if checking {
		os.Exit(health(config))
	}
	if !config.enabled {
		// Quitting would have it restarted forever where it runs in a container of its
		// own.
		log.Info("chat bots are off (WATERHOLE_CHAT_BOTS), nothing to do")
		<-ctx.Done()
		return
	}
	if err := run(ctx, config, log); err != nil {
		log.Error("stopped", "error", err)
		quit()
	}
}

func run(ctx context.Context, config config, log *slog.Logger) error {
	store, err := store.Open(ctx, config.database, config.keys)
	if err != nil {
		return err
	}
	defer store.Close()

	news := newNews(config.newsURL, config.keys.News(), log)
	go news.run(ctx)

	libraryLog := zerolog.New(os.Stderr).Level(zerolog.WarnLevel).With().Timestamp().Logger()
	providers := map[string]service.Provider{"matrix": matrix.New(config.url, config.local, libraryLog)}
	h := hub.New(store, providers, news.Tell, log)
	defer h.Stop()
	if err := h.Start(ctx); err != nil {
		return err
	}

	listener, err := listen(config.socket)
	if err != nil {
		return err
	}
	server := &http.Server{Handler: api.Handler(h, log), ReadHeaderTimeout: 5 * time.Second}
	failed := make(chan error, 1)
	go func() { failed <- server.Serve(listener) }()
	log.Info("ready", "socket", config.socket)

	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	log.Info("stopping")
	// Less than Docker waits before it kills us.
	finish, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if err := server.Shutdown(finish); err != nil && !errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	return nil
}

func listen(path string) (net.Listener, error) {
	// Left behind by a process that was killed. If that is still there, this one is
	// a mistake: two would answer each person twice.
	if connection, err := net.Dial("unix", path); err == nil {
		connection.Close()
		return nil, fmt.Errorf("another chat process is listening on %s", path)
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	previous := syscall.Umask(0o177)
	defer syscall.Umask(previous)
	return net.Listen("unix", path)
}

// health is for Docker.
func health(config config) int {
	if !config.enabled {
		return 0
	}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", config.socket)
		}}}
	res, err := client.Get("http://chat/v1/health")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		fmt.Fprintln(os.Stderr, res.Status)
		return 1
	}
	return 0
}
