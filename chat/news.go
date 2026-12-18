package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"time"

	"github.com/tootio/waterhole/chat/hub"
)

// news tells Rails that there is something to fetch. One that gets lost costs a
// few seconds, because Rails also looks by itself (DispatchChatBotsJob).
type news struct {
	url    string
	secret string
	queue  chan hub.News
	log    *slog.Logger
}

func newNews(url, secret string, log *slog.Logger) *news {
	return &news{url: url, secret: secret, queue: make(chan hub.News, 100), log: log}
}

// Tell never waits.
func (n *news) Tell(item hub.News) {
	select {
	case n.queue <- item:
	default:
	}
}

func (n *news) run(ctx context.Context) {
	client := &http.Client{Timeout: 5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	for {
		select {
		case <-ctx.Done():
			return
		case item := <-n.queue:
			if err := n.post(ctx, client, item); err != nil && ctx.Err() == nil {
				n.log.Warn("can't tell Rails", "error", err)
			}
		}
	}
}

func (n *news) post(ctx context.Context, client *http.Client, item hub.News) error {
	body, err := json.Marshal(item)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, n.url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+n.secret)
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	io.Copy(io.Discard, io.LimitReader(res.Body, 1<<16))
	if res.StatusCode >= 300 {
		n.log.Warn("Rails did not take the news", "status", res.StatusCode)
	}
	return nil
}
