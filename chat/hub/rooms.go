package hub

import (
	"context"
	"errors"
	"time"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

const (
	// How long to stay in a room nobody posts a valid code in.
	maxVisit = 15 * time.Minute
	// How many such rooms at a time. Anyone can invite a bot, so a newcomer takes
	// the place of the one that had it longest: otherwise a few strangers could
	// keep everybody else from connecting theirs.
	maxVisits = 20
	// But not before there was time to post a code.
	minVisit = time.Minute
)

const greeting = "Hello! To connect this room to Waterhole, post the code from the page you invited me from. It looks like this: connect 12-ABCD1234"

// Expect says that someone is connecting a room, so invitations are welcome
// until then, as are those that came before.
func (h *Hub) Expect(ctx context.Context, accountID store.ID, until time.Time) error {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return err
	}
	// Not longer than a code is valid, whatever Rails says.
	if latest := time.Now().Add(loginTTL); until.After(latest) {
		until = latest
	}
	if err := h.store.Expect(ctx, accountID, until); err != nil {
		return gone(err, "This account")
	}
	if !until.After(time.Now()) {
		return nil
	}
	h.work.Go(func() {
		invitations, err := h.store.Invitations(h.ctx, accountID)
		for i, invitation := range invitations {
			if i == maxVisits {
				break
			}
			err = errors.Join(err, h.visit(h.ctx, r, accountID, invitation.Room))
		}
		if err != nil {
			h.log.Warn("can't accept invitations", "account", accountID, "error", err)
		}
	})
	return nil
}

func (h *Hub) visit(ctx context.Context, r *runner, accountID store.ID, room string) error {
	visits, err := h.store.Visits(ctx, accountID)
	if err != nil {
		return err
	}
	if len(visits) >= maxVisits {
		longest := visits[0]
		if time.Since(longest.JoinedAt) < minVisit {
			return nil // stays invited
		}
		if err := h.leave(ctx, r, accountID, longest.Room); err != nil {
			return err
		}
	}
	if err := r.session.Join(ctx, room); service.Is(err, service.Refused, service.NotFound) {
		return h.store.DeleteVisit(ctx, accountID, room) // the invitation was taken back
	} else if err != nil {
		return err
	}
	return h.store.MarkJoined(ctx, accountID, room)
}

func (h *Hub) leave(ctx context.Context, r *runner, accountID store.ID, room string) error {
	if err := r.session.Leave(ctx, room); err != nil && !service.Is(err, service.Refused, service.NotFound) {
		return err
	}
	return h.store.DeleteVisit(ctx, accountID, room)
}

func (h *Hub) leaveUnused(ctx context.Context, r *runner, accountID store.ID) error {
	visits, err := h.store.Visits(ctx, accountID)
	for _, visit := range visits {
		if time.Since(visit.JoinedAt) < maxVisit {
			break
		}
		channels, e := h.store.ChannelsIn(ctx, accountID, visit.Room)
		if e == nil && len(channels) > 0 {
			e = h.store.DeleteVisit(ctx, accountID, visit.Room)
		} else if e == nil {
			e = h.leave(ctx, r, accountID, visit.Room)
		}
		err = errors.Join(err, e)
	}
	return err
}

type ChannelInfo struct {
	ID   store.ID `json:"id"`
	Room string   `json:"room"`
	Name string   `json:"name"`
}

// Connect starts using a room someone posted a valid code in.
func (h *Hub) Connect(ctx context.Context, accountID store.ID, room string) (ChannelInfo, error) {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return ChannelInfo{}, err
	}
	found, err := r.session.Check(ctx, room)
	if err != nil {
		return ChannelInfo{}, err
	}
	channel, err := h.store.CreateChannel(ctx, accountID, found.ID)
	return ChannelInfo{channel.ID, found.ID, found.Name}, err
}

// Recheck tells whether a channel's room is still one to post in.
func (h *Hub) Recheck(ctx context.Context, channelID store.ID) (ChannelInfo, error) {
	channel, r, err := h.channel(ctx, channelID)
	if err != nil {
		return ChannelInfo{}, err
	}
	found, err := r.session.Check(ctx, channel.Room)
	return ChannelInfo{channel.ID, channel.Room, found.Name}, err
}

func (h *Hub) channel(ctx context.Context, id store.ID) (store.Channel, *runner, error) {
	channel, err := h.store.Channel(ctx, id)
	if err != nil {
		return channel, nil, gone(err, "The connection to this room")
	}
	r, err := h.session(ctx, channel.AccountID)
	return channel, r, err
}

// --- messages ----------------------------------------------------------------

func (h *Hub) Send(ctx context.Context, channelID store.ID, key string, message service.Message) (string, error) {
	channel, r, err := h.channel(ctx, channelID)
	if err != nil {
		return "", err
	}
	sent := false
	id, err := h.once(ctx, r, channel, key, func() (string, error) {
		id, err := r.session.Send(ctx, channel.Room, key, message)
		sent = err == nil
		return id, err
	})
	if sent && err == nil && message.Card != nil {
		h.work.Go(func() { h.addButtons(h.ctx, channelID, key, id) })
	}
	return id, err
}

func (h *Hub) Edit(ctx context.Context, channelID store.ID, key, messageID string, message service.Message) (string, error) {
	channel, r, err := h.channel(ctx, channelID)
	if err != nil {
		return "", err
	}
	id, err := h.once(ctx, r, channel, key, func() (string, error) { return r.session.Edit(ctx, channel.Room, key, messageID, message) })
	if err == nil {
		// A text has nothing to decide, and reactions stay when a message is edited.
		h.work.Go(func() { h.removeButtons(h.ctx, channelID, messageID) })
	}
	return id, err
}

// once sends what has this key, or returns what was sent with it. Services look
// after that too, but may forget, or count per sign-in.
func (h *Hub) once(ctx context.Context, r *runner, channel store.Channel, key string, send func() (string, error)) (string, error) {
	if id, err := h.store.MessageID(ctx, channel.ID, key); err != nil || id != "" {
		return id, err
	}
	if err := r.turns.take(channel.ID); err != nil {
		return "", err
	}
	if err := h.store.Sending(ctx, channel.ID, key); err != nil {
		return "", err
	}
	id, err := send()
	r.turns.result(channel.ID, err)
	// Whoever asked may have given up, but this has to be written down.
	ctx = context.WithoutCancel(ctx)
	if err != nil {
		// Otherwise it may be there all the same.
		if service.Is(err, service.Refused, service.Unprocessable, service.RateLimited, service.SignedOut, service.NotFound) {
			err = errors.Join(err, h.store.NotSent(ctx, channel.ID, key))
		}
		return "", err
	}
	return id, h.store.Sent(ctx, channel.ID, key, id)
}

// Remove deletes a message. One that is gone already is fine.
func (h *Hub) Remove(ctx context.Context, channelID store.ID, key, messageID string) error {
	channel, r, err := h.channel(ctx, channelID)
	if err != nil {
		return err
	}
	if err := r.turns.take(channel.ID); err != nil {
		return err
	}
	err = r.session.Remove(ctx, channel.Room, key, messageID)
	r.turns.result(channel.ID, err)
	if err != nil && !service.Is(err, service.NotFound, service.Unprocessable) {
		return err
	}
	h.work.Go(func() { h.removeButtons(h.ctx, channelID, messageID) })
	return h.store.Removed(context.WithoutCancel(ctx), channel.ID, messageID)
}

// Answer talks to whoever posted a code in a room that isn't connected.
func (h *Hub) Answer(ctx context.Context, accountID store.ID, key, room string, to service.ReplyTo, text string) error {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return err
	}
	var noChannel store.ID
	if err := r.turns.take(noChannel); err != nil {
		return err
	}
	_, err = r.session.Send(ctx, room, key, service.Message{Text: text, ReplyTo: &to, Anywhere: true})
	r.turns.result(noChannel, err)
	return err
}

// --- events ------------------------------------------------------------------

// Codes posted for an account. See store.Events for `after`.
func (h *Hub) Codes(ctx context.Context, accountID store.ID, after int64) ([]store.Event, int64, error) {
	// Says so when the account was signed out.
	if _, err := h.session(ctx, accountID); err != nil {
		return nil, 0, err
	}
	return h.store.Events(ctx, accountID, store.ID{}, after)
}

func (h *Hub) Events(ctx context.Context, channelID store.ID, after int64) ([]store.Event, int64, error) {
	channel, _, err := h.channel(ctx, channelID)
	if err != nil {
		return nil, 0, err
	}
	return h.store.Events(ctx, channel.AccountID, channelID, after)
}

// listener is what one account's session reports to. Sessions wait for it, so
// whatever asks the service something is done on the side.
type listener struct {
	hub     *Hub
	account store.ID
}

func (l listener) Invited(ctx context.Context, room string) {
	h := l.hub
	h.work.Go(func() { l.report("accept an invitation", h.invited(h.ctx, l.account, room)) })
}

func (h *Hub) invited(ctx context.Context, accountID store.ID, room string) error {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return err
	}
	channels, err := h.store.ChannelsIn(ctx, accountID, room)
	if err != nil {
		return err
	} else if len(channels) > 0 {
		// Thrown out and asked back in.
		return r.session.Join(ctx, room)
	}
	if err := h.store.SaveInvitation(ctx, accountID, room); err != nil {
		return err
	}
	account, err := h.store.Account(ctx, accountID)
	if err != nil || !account.ExpectingUntil.After(time.Now()) {
		return err
	}
	return h.visit(ctx, r, accountID, room)
}

func (l listener) Joined(ctx context.Context, room string) {
	h := l.hub
	h.work.Go(func() { l.report("greet a room", h.greet(h.ctx, l.account, room)) })
}

func (h *Hub) greet(ctx context.Context, accountID store.ID, room string) error {
	r, err := h.session(ctx, accountID)
	if err != nil {
		return err
	}
	// The service may have told us before it answered our request to join.
	for range 10 {
		if visit, err := h.store.Visit(ctx, accountID, room); err != nil || !visit.JoinedAt.IsZero() {
			break
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Second):
		}
	}
	if due, err := h.store.MarkGreeted(ctx, accountID, room); err != nil || !due {
		return err
	}
	text := greeting
	// Better now than after they went for the code.
	if _, err := r.session.Check(ctx, room); service.Is(err, service.Refused) {
		text = "Hello! I can't post registrations here yet. " + err.Error() + " Then post the code from Waterhole here."
	}
	_, err = r.session.Send(ctx, room, "greeting-"+time.Now().Format("20060102150405"), service.Message{Text: text, Anywhere: true})
	return err
}

func (l listener) Left(ctx context.Context, room string) {
	h := l.hub
	l.report("note a lost room", h.store.DeleteVisit(ctx, l.account, room))
	// Rails then checks the room, and tells the owner what to do.
	channels, err := h.store.ChannelsIn(ctx, l.account, room)
	l.report("note a lost room", err)
	for _, channel := range channels {
		h.news(News{Channel: channel, Lost: true})
	}
}

func (l listener) Happened(ctx context.Context, event service.Event) {
	h := l.hub
	var err error
	switch parse(&event) {
	case connects:
		if err = h.store.Record(ctx, l.account, store.ID{}, event); err == nil {
			h.news(News{Account: l.account})
		}
	case links:
		channels, e := h.store.ChannelsIn(ctx, l.account, event.Room)
		err = errors.Join(e, h.record(ctx, l.account, channels, event))
	case decides:
		channels, e := h.store.ChannelsOf(ctx, l.account, event.Room, event.Target)
		if event.Kind == service.Reaction {
			err = errors.Join(e, h.hold(ctx, l.account, channels, event))
		} else {
			err = errors.Join(e, h.record(ctx, l.account, channels, event))
		}
	case unclear:
		// Only if it was the bot that was answered, not someone else in its thread.
		answered := event.Target
		if event.Kind == service.Text {
			answered = event.ReplyTo
		}
		event.Kind, event.Text = service.Unclear, ""
		channels, e := h.store.ChannelsOf(ctx, l.account, event.Room, answered)
		err = errors.Join(e, h.record(ctx, l.account, channels, event))
	}
	l.report("keep an event", err)
}

func (l listener) TakenBack(ctx context.Context, room, eventID string) {
	l.report("take back an event", l.hub.takeBack(ctx, l.account, room, eventID))
}

func (h *Hub) record(ctx context.Context, accountID store.ID, channels []store.ID, event service.Event) error {
	var err error
	for _, channel := range channels {
		if e := h.store.Record(ctx, accountID, channel, event); e != nil {
			err = errors.Join(err, e)
		} else {
			h.news(News{Channel: channel})
		}
	}
	return err
}

func (l listener) report(what string, err error) {
	if err != nil && l.hub.ctx.Err() == nil {
		l.hub.log.Warn("can't "+what, "account", l.account, "error", err)
	}
}
