package hub

import (
	"context"
	"errors"
	"time"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

// --- taps --------------------------------------------------------------------

// A reaction is a single tap, and rejecting can't be undone: Mastodon deletes the
// account. So it only decides after a moment in which it can be taken back, by
// tapping it again. The help page says how long.
const undoWithin = 10 * time.Second

func (h *Hub) hold(ctx context.Context, accountID store.ID, channels []store.ID, event service.Event) error {
	var err error
	for _, channel := range channels {
		err = errors.Join(err, h.store.Hold(ctx, accountID, channel, event, reactions[event.Text], h.UndoWithin))
	}
	if len(channels) > 0 {
		h.releaseLater(accountID)
	}
	return err
}

func (h *Hub) takeBack(ctx context.Context, accountID store.ID, room, eventID string) error {
	others, err := h.store.TakeBack(ctx, accountID, room, eventID, h.UndoWithin)
	if others {
		h.releaseLater(accountID)
	}
	return err
}

func (h *Hub) releaseLater(accountID store.ID) {
	h.work.Go(func() {
		// A little more, so that it is due by the database's clock, too.
		if h.sleep(h.ctx, h.UndoWithin+50*time.Millisecond) {
			h.release(h.ctx, accountID)
		}
	})
}

// releaseAll is for what couldn't be released when it was time. Each account on its
// own: one's homeserver must not hold up the others.
func (h *Hub) releaseAll() {
	h.mu.Lock()
	defer h.mu.Unlock()
	for accountID := range h.running {
		h.work.Go(func() { h.release(h.ctx, accountID) })
	}
}

// Less than the time between two attempts (housekeeping).
const releaseWithin = 30 * time.Second

func (h *Hub) release(ctx context.Context, accountID store.ID) {
	ctx, cancel := context.WithTimeout(ctx, releaseWithin)
	defer cancel()
	due, err := h.store.Due(ctx, accountID)
	for _, held := range due {
		if e := h.releaseOne(ctx, accountID, held); e != nil {
			err = errors.Join(err, e)
			// That may be about one room only. Otherwise the rest would fail as well.
			if !service.Is(e, service.Refused) {
				break
			}
		}
	}
	if err != nil && h.ctx.Err() == nil {
		h.log.Warn("can't release held reactions", "account", accountID, "error", err)
	}
}

// releaseOne asks the service first. We may not have heard yet that it was taken back:
// the connection may be down, or just coming back after a restart. Until the service
// answers, nothing gets decided.
func (h *Hub) releaseOne(ctx context.Context, accountID store.ID, held store.Held) error {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return err
	}
	exists, err := r.session.Exists(ctx, held.Room, held.EventID)
	if err != nil {
		return err
	} else if !exists {
		return h.takeBack(ctx, accountID, held.Room, held.EventID)
	}
	channels, err := h.store.Release(ctx, accountID, held)
	for _, channel := range channels {
		h.news(News{Channel: channel})
	}
	return err
}

// --- buttons -----------------------------------------------------------------

// The bot reacts to its own cards, so that people only have to tap that. Nice to
// have: a card without them works as well, so nobody waits for them, and what
// doesn't work after a while is left.
var buttons = []struct{ name, emoji string }{{"approve", "✅"}, {"reject", "❌"}}

const (
	buttonsWithin = 10 * time.Minute
	buttonRetry   = 5 * time.Second
)

func (h *Hub) addButtons(ctx context.Context, channelID store.ID, key, messageID string) {
	defer h.locks.lock("buttons " + messageID)()
	ctx, cancel := context.WithTimeout(ctx, buttonsWithin)
	defer cancel()
	for _, button := range buttons {
		err := h.patiently(ctx, channelID, func(r *runner, room string) error {
			id, err := r.session.React(ctx, room, key+"-"+button.name, messageID, button.emoji)
			if err != nil {
				return err
			}
			return h.store.SaveButton(context.WithoutCancel(ctx), channelID, messageID, id)
		})
		if err != nil {
			h.reportButtons("add", channelID, err)
			return
		}
	}
}

func (h *Hub) removeButtons(ctx context.Context, channelID store.ID, messageID string) {
	// They may be just getting added.
	defer h.locks.lock("buttons " + messageID)()
	ctx, cancel := context.WithTimeout(ctx, buttonsWithin)
	defer cancel()
	ids, err := h.store.Buttons(ctx, channelID, messageID)
	for _, id := range ids {
		if err != nil {
			break
		}
		err = h.patiently(ctx, channelID, func(r *runner, room string) error {
			err := r.session.Remove(ctx, room, "remove-"+id, id)
			if err != nil && !service.Is(err, service.NotFound, service.Unprocessable) {
				return err
			}
			return h.store.DeleteButton(context.WithoutCancel(ctx), channelID, id)
		})
	}
	if err != nil {
		h.reportButtons("remove", channelID, err)
	}
}

func (h *Hub) reportButtons(what string, channelID store.ID, err error) {
	if h.ctx.Err() == nil {
		h.log.Warn("can't "+what+" a card's buttons", "channel", channelID, "error", err)
	}
}

// patiently waits until there is nothing more important to send, and for the service to
// be back.
func (h *Hub) patiently(ctx context.Context, channelID store.ID, do func(r *runner, room string) error) error {
	for {
		// Anew each time: the account may have been signed in again.
		channel, r, err := h.channel(ctx, channelID)
		if err != nil {
			return err
		}
		err = r.whenSpare(func() error { return do(r, channel.Room) })
		if !service.Is(err, service.RateLimited, service.Unavailable) {
			return err
		}
		wait := buttonRetry
		var e *service.Error
		if errors.As(err, &e) && e.RetryAfter > 0 {
			wait = e.RetryAfter
		}
		if !h.sleep(ctx, wait) {
			return err
		}
	}
}

// whenSpare: one after the other, so that only one gets to hear that the service has had
// enough.
func (r *runner) whenSpare(do func() error) error {
	r.spare.Lock()
	defer r.spare.Unlock()
	if err := r.turns.spare(); err != nil {
		return err
	}
	err := do()
	r.turns.spareResult(err)
	return err
}

// sleep tells whether it got to the end.
func (h *Hub) sleep(ctx context.Context, wait time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(wait):
		return true
	}
}
