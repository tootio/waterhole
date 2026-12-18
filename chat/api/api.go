// Package api is what Rails talks to, over a unix socket: JSON in, JSON out.
// Whoever can open the socket may do everything, so it is for the app's own user
// only.
package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"math"
	"net/http"
	"strconv"
	"time"

	"github.com/tootio/waterhole/chat/hub"
	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

// Rails waits a little longer (ChatProcess::TIMEOUT), so that it gets our answer.
const timeout = 25 * time.Second

const maxBody = 1 << 20

type object = map[string]any

type api struct {
	hub *hub.Hub
	log *slog.Logger
}

func Handler(h *hub.Hub, log *slog.Logger) http.Handler {
	a := &api{h, log}
	mux := http.NewServeMux()
	for pattern, handle := range map[string]func(*request) (any, error){
		"GET /v1/health": a.health,

		"POST /v1/logins":              a.beginLogin,
		"POST /v1/logins/{id}/finish":  a.finishLogin,
		"POST /v1/logins/{id}/confirm": a.confirmLogin,
		"DELETE /v1/logins/{id}":       a.cancelLogin,

		"GET /v1/accounts/{id}":             a.account,
		"DELETE /v1/accounts/{id}":          a.removeAccount,
		"PUT /v1/accounts/{id}/expecting":   a.expect,
		"GET /v1/accounts/{id}/events":      a.codes,
		"POST /v1/accounts/{id}/answers":    a.answer,
		"POST /v1/accounts/{id}/channels":   a.connect,
		"GET /v1/channels/{id}":             a.recheck,
		"GET /v1/channels/{id}/events":      a.events,
		"POST /v1/channels/{id}/messages":   a.send,
		"PUT /v1/channels/{id}/messages":    a.edit,
		"DELETE /v1/channels/{id}/messages": a.remove,

		"PUT /v1/inventory": a.inventory,
	} {
		mux.HandleFunc(pattern, a.serve(handle))
	}
	return mux
}

// request reads what a handler needs. The first thing wrong with it is kept in
// err, so handlers check only once.
type request struct {
	*http.Request
	err error
}

func (r *request) id() store.ID {
	id, err := store.ParseID(r.PathValue("id"))
	if err != nil {
		r.err = errBadRequest
	}
	return id
}

// after is missing for "from now on".
func (r *request) after() int64 {
	text := r.URL.Query().Get("after")
	if text == "" {
		return -1
	}
	after, err := strconv.ParseInt(text, 10, 64)
	if err != nil || after < 0 {
		r.err = errBadRequest
	}
	return after
}

func (r *request) read(into any) bool {
	if err := json.NewDecoder(r.Body).Decode(into); err != nil {
		r.err = errBadRequest
	}
	return r.err == nil
}

var errBadRequest = errors.New("bad request")

func (a *api) serve(handle func(*request) (any, error)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), timeout)
		defer cancel()
		r = r.WithContext(ctx)
		r.Body = http.MaxBytesReader(w, r.Body, maxBody)
		req := &request{Request: r}
		result, err := handle(req)
		if req.err != nil {
			err = req.err
		}
		if err != nil {
			a.fail(w, r, err)
			return
		}
		write(w, http.StatusOK, result)
	}
}

func (a *api) fail(w http.ResponseWriter, r *http.Request, err error) {
	var known *service.Error
	switch {
	case errors.Is(err, errBadRequest):
		write(w, http.StatusBadRequest, object{"error": "bad_request", "message": "The request made no sense."})
	case errors.As(err, &known):
		body := object{"error": known.Kind, "message": known.Message}
		if known.RetryAfter > 0 {
			body["retry_after"] = int(math.Ceil(known.RetryAfter.Seconds()))
		}
		write(w, http.StatusUnprocessableEntity, body)
	case errors.Is(err, context.DeadlineExceeded):
		write(w, http.StatusUnprocessableEntity, object{"error": service.Unavailable, "message": "The chat service took too long to answer."})
	default:
		// The pattern, not the path: that has a login's id.
		a.log.Error("request failed", "request", r.Pattern, "error", err)
		write(w, http.StatusInternalServerError, object{"error": "internal", "message": "Something went wrong in the chat process."})
	}
}

func write(w http.ResponseWriter, status int, body any) {
	if body == nil {
		body = object{}
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(body)
}

func (a *api) health(r *request) (any, error) { return nil, a.hub.Ping(r.Context()) }

func (a *api) beginLogin(r *request) (any, error) {
	var in struct {
		Provider    string
		Account     store.ID
		Server      string
		RedirectURI string `json:"redirect_uri"`
	}
	if !r.read(&in) {
		return nil, nil
	}
	return a.hub.BeginLogin(r.Context(), in.Provider, in.Account, service.LoginRequest{Server: in.Server, RedirectURI: in.RedirectURI})
}

func (a *api) finishLogin(r *request) (any, error) {
	var in service.Answer
	if !r.read(&in) {
		return nil, nil
	}
	name, err := a.hub.FinishLogin(r.Context(), r.PathValue("id"), in)
	if errors.Is(err, service.ErrWaiting) {
		return object{"waiting": true}, nil
	}
	return object{"name": name}, err
}

func (a *api) confirmLogin(r *request) (any, error) {
	return a.hub.ConfirmLogin(r.Context(), r.PathValue("id"))
}

func (a *api) cancelLogin(r *request) (any, error) {
	return nil, a.hub.CancelLogin(r.Context(), r.PathValue("id"))
}

func (a *api) account(r *request) (any, error) { return a.hub.Account(r.Context(), r.id()) }

func (a *api) removeAccount(r *request) (any, error) {
	if id := r.id(); r.err == nil {
		return nil, a.hub.RemoveAccount(r.Context(), id)
	}
	return nil, nil
}

func (a *api) expect(r *request) (any, error) {
	var in struct{ Until time.Time }
	if id := r.id(); r.read(&in) {
		return nil, a.hub.Expect(r.Context(), id, in.Until)
	}
	return nil, nil
}

func (a *api) codes(r *request) (any, error) { return events(r, a.hub.Codes) }

func (a *api) events(r *request) (any, error) { return events(r, a.hub.Events) }

func events(r *request, read func(ctx context.Context, id store.ID, after int64) ([]store.Event, int64, error)) (any, error) {
	id, after := r.id(), r.after()
	if r.err != nil {
		return nil, nil
	}
	list, last, err := read(r.Context(), id, after)
	return object{"events": list, "last": last}, err
}

func (a *api) answer(r *request) (any, error) {
	var in struct {
		Key, Room, Text string
		To              service.ReplyTo
	}
	if id := r.id(); r.read(&in) {
		return nil, a.hub.Answer(r.Context(), id, in.Key, in.Room, in.To, in.Text)
	}
	return nil, nil
}

func (a *api) connect(r *request) (any, error) {
	var in struct{ Room string }
	if id := r.id(); r.read(&in) {
		return a.hub.Connect(r.Context(), id, in.Room)
	}
	return nil, nil
}

func (a *api) recheck(r *request) (any, error) {
	if id := r.id(); r.err == nil {
		return a.hub.Recheck(r.Context(), id)
	}
	return nil, nil
}

func (a *api) send(r *request) (any, error) {
	var in struct {
		Key     string
		Card    *service.Card
		Text    string
		URL     string
		ReplyTo *service.ReplyTo `json:"reply_to"`
	}
	id := r.id()
	if !r.read(&in) {
		return nil, nil
	} else if in.Key == "" || in.Card == nil && in.Text == "" {
		return nil, errBadRequest
	}
	sent, err := a.hub.Send(r.Context(), id, in.Key, service.Message{Card: in.Card, Text: in.Text, URL: in.URL, ReplyTo: in.ReplyTo})
	return object{"id": sent}, err
}

// The message's id is in the body: services have them with slashes and more.
func (a *api) edit(r *request) (any, error) {
	var in struct{ Key, ID, Text, URL string }
	id := r.id()
	if !r.read(&in) {
		return nil, nil
	} else if in.Key == "" || in.ID == "" || in.Text == "" {
		return nil, errBadRequest
	}
	sent, err := a.hub.Edit(r.Context(), id, in.Key, in.ID, service.Message{Text: in.Text, URL: in.URL})
	return object{"id": sent}, err
}

func (a *api) remove(r *request) (any, error) {
	var in struct{ Key, ID string }
	id := r.id()
	if !r.read(&in) {
		return nil, nil
	} else if in.Key == "" || in.ID == "" {
		return nil, errBadRequest
	}
	return nil, a.hub.Remove(r.Context(), id, in.Key, in.ID)
}

func (a *api) inventory(r *request) (any, error) {
	var in struct{ Accounts, Channels *[]store.ID }
	if !r.read(&in) {
		return nil, nil
	} else if in.Accounts == nil || in.Channels == nil {
		// Nothing left is said with empty lists, not by leaving them out.
		return nil, errBadRequest
	}
	return nil, a.hub.Inventory(r.Context(), *in.Accounts, *in.Channels)
}
