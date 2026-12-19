package matrix

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"go.mau.fi/util/dbutil"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/crypto/cryptohelper"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"github.com/tootio/waterhole/chat/service"
)

// Session is one signed-in account.
type Session struct {
	provider *Provider
	user     id.UserID
	vault    service.Vault
	listener service.Listener

	// Guards what connect sets up.
	mu     sync.Mutex
	secret secret
	client *mautrix.Client
	crypto *cryptohelper.CryptoHelper
	db     *dbutil.Database

	// Whether the matter of the account's picture is settled. Only Run uses it.
	pictured bool
}

func (p *Provider) Open(account service.Account, vault service.Vault, listener service.Listener) (service.Session, error) {
	s := &Session{provider: p, user: id.UserID(account.Name), vault: vault, listener: listener}
	return s, json.Unmarshal(account.Secret, &s.secret)
}

// Prepare connects, and lets the account vouch for this device. Without that,
// apps warn about every message, and strict ones don't show them.
func (s *Session) Prepare(ctx context.Context) error {
	if err := s.connect(ctx); err != nil {
		s.close()
		return explain(err)
	}
	return nil
}

func (s *Session) connect(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.client != nil {
		return nil
	}
	client, err := s.provider.clientFor(s.secret)
	if err != nil {
		return err
	}
	client.UserID = s.user
	client.SaveNewToken = s.saveTokens
	client.SyncPresence = event.PresenceOffline
	if s.db == nil {
		if s.db, err = s.vault.Database(ctx); err != nil {
			return err
		}
	}
	syncer := newSyncer(s)
	client.Syncer = syncer
	helper, err := cryptohelper.NewCryptoHelper(client, s.vault.Key(), s.db)
	if err != nil {
		return err
	}
	if err := helper.Init(ctx); err != nil {
		return fmt.Errorf("setting up encryption: %w", err)
	}
	client.Crypto = helper
	client.Store = &syncStore{SyncStore: client.Store}
	syncer.store = client.Store.(*syncStore)
	helper.DecryptErrorCallback = func(e *event.Event, err error) {
		s.provider.log.Warn().Err(err).Stringer("event_id", e.ID).Msg("Can't decrypt a message")
	}
	// Who gets to read the cards: devices their owner has vouched for. Anything else
	// could have been added by a homeserver.
	helper.Machine().SendKeysMinTrust = id.TrustStateCrossSignedTOFU
	if err := s.identify(ctx, client, helper); err != nil {
		return err
	}
	s.client, s.crypto = client, helper
	return nil
}

func (s *Session) close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db != nil {
		s.db.Close()
	}
	s.client, s.crypto, s.db = nil, nil, nil
}

// identify gives the account its identity, if this is its first time, and signs
// this device with it.
func (s *Session) identify(ctx context.Context, client *mautrix.Client, helper *cryptohelper.CryptoHelper) error {
	machine := helper.Machine()
	stored, err := s.vault.Identity(ctx)
	if err != nil {
		return err
	}
	keys, err := readIdentity(stored)
	if err != nil {
		return err
	}
	if keys != nil && s.secret.Verified {
		seeds := keys.Seeds()
		return machine.ImportCrossSigningKeys(seeds)
	}
	if keys == nil {
		if keys, err = machine.GenerateCrossSigningKeys(); err != nil {
			return err
		}
		// Before anyone gets to know them: without these, the account could never be
		// used here again.
		data, err := json.Marshal(keys.Seeds())
		if err != nil {
			return err
		} else if err := s.vault.SaveIdentity(ctx, data); err != nil {
			return err
		}
	}
	published, err := masterKey(ctx, client, s.user)
	if err != nil {
		return err
	}
	switch published {
	case "":
		if err := machine.PublishCrossSigningKeys(ctx, keys, nil); err != nil {
			if service.Is(explain(err), service.SignedOut) {
				// That is also how a homeserver asks for the password, which is no longer here.
				return service.NewError(service.Refused, "The homeserver does not let the bot set up encryption by itself. It needs a newer version, or another homeserver.")
			}
			return err
		}
	case keys.MasterKey.PublicKey():
		if err := machine.ImportCrossSigningKeys(keys.Seeds()); err != nil {
			return err
		}
	default:
		return service.NewError(service.Refused, string(s.user)+" was set up in another app meanwhile. Use another account for the bot.")
	}
	if err := machine.SignOwnDevice(ctx, machine.OwnIdentity()); err != nil {
		return err
	}
	if err := machine.SignOwnMasterKey(ctx); err != nil {
		return err
	}
	s.secret.Verified = true
	return s.save(ctx)
}

// saveTokens comes before the new ones are used: the old refresh token is of no
// use any more. It may run during connect, so it doesn't take the lock; the client
// only ever refreshes once at a time.
func (s *Session) saveTokens(ctx context.Context, refresh, access string, expiry time.Time) error {
	s.secret.RefreshToken, s.secret.AccessToken, s.secret.ExpiresAt = refresh, access, expiry
	// Whoever caused this may stop waiting for it.
	return s.save(context.WithoutCancel(ctx))
}

func (s *Session) save(ctx context.Context) error {
	data, err := json.Marshal(s.secret)
	if err != nil {
		return err
	}
	return s.vault.Save(ctx, data)
}

func (s *Session) Run(ctx context.Context) error {
	defer s.close()
	if err := s.connect(ctx); err != nil {
		return explain(err)
	}
	client, err := s.ready()
	if err != nil {
		return err
	}
	s.picture(ctx, client)
	return explain(client.SyncWithContext(ctx))
}

// The mammoth of public/icon.svg, with room around it: apps cut a circle out of it.
//
//go:embed avatar.png
var avatar []byte

// picture gives the account one, unless it has one already. Its owner can't do that
// in an app without getting in the way of the bot's keys. Homeservers may not allow
// it, and the bot works without.
func (s *Session) picture(ctx context.Context, client *mautrix.Client) {
	if s.pictured {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := s.setPicture(ctx, client); err != nil {
		s.provider.log.Warn().Err(err).Stringer("user_id", s.user).Msg("Can't set the bot's picture")
	}
}

func (s *Session) setPicture(ctx context.Context, client *mautrix.Client) error {
	current, err := client.GetOwnAvatarURL(ctx)
	if err != nil {
		return err
	} else if !current.IsEmpty() {
		s.pictured = true
		return nil
	}
	// An upload stays there, used or not. So we ask first, and upload only once even
	// if the homeserver then refuses it all the same.
	can, err := client.Capabilities(ctx)
	if err != nil {
		return err
	}
	s.pictured = true
	if !can.Capabilities.SetAvatarURL.IsEnabled() {
		return nil
	}
	uploaded, err := client.UploadBytesWithName(ctx, avatar, "image/png", "waterhole.png")
	if err != nil {
		return err
	}
	return client.SetAvatarURL(ctx, uploaded.ContentURI)
}

func (s *Session) ready() (*mautrix.Client, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.client == nil {
		return nil, service.NewError(service.Unavailable, "The bot is not connected to its homeserver at the moment.")
	}
	return s.client, nil
}

// --- rooms -------------------------------------------------------------------

func (s *Session) Join(ctx context.Context, room string) error {
	client, err := s.ready()
	if err != nil {
		return err
	}
	_, err = client.JoinRoomByID(ctx, id.RoomID(room))
	return explain(err)
}

func (s *Session) Leave(ctx context.Context, room string) error {
	client, err := s.ready()
	if err != nil {
		return err
	}
	_, err = client.LeaveRoom(ctx, id.RoomID(room))
	return explain(err)
}

func (s *Session) Check(ctx context.Context, room string) (service.Room, error) {
	found := service.Room{ID: room, Name: room}
	client, err := s.ready()
	if err != nil {
		return found, err
	}
	// Accepts an invitation, or does nothing if it already has.
	if err := s.Join(ctx, room); service.Is(err, service.Refused, service.NotFound) {
		return found, service.NewError(service.Refused, "The bot is not in the room any more. Invite "+string(s.user)+" again.")
	} else if err != nil {
		return found, err
	}
	r := roomState{ctx: ctx, client: client, room: id.RoomID(room)}

	var name event.RoomNameEventContent
	if r.get(event.StateRoomName, &name) && name.Name != "" {
		found.Name = cut(name.Name, 100)
	}
	var tombstone event.TombstoneEventContent
	if r.get(event.StateTombstone, &tombstone) {
		return found, refuse("The room was replaced by a new one. Connect that one.")
	}
	var encryption event.EncryptionEventContent
	if !r.get(event.StateEncryption, &encryption) && r.err == nil {
		return found, refuse("The room is not encrypted. Turn on encryption in its settings: applicants' data gets posted there.")
	} else if r.err == nil && encryption.Algorithm != id.AlgorithmMegolmV1 {
		return found, refuse("The room uses an encryption that Waterhole doesn't know.")
	}
	// "restricted" lets in all members of some space or room, which is often the
	// community's public one. Without a rule, it takes an invitation. Knocking is
	// asking for one.
	var join event.JoinRulesEventContent
	if r.get(event.StateJoinRules, &join) && join.JoinRule != event.JoinRuleInvite && join.JoinRule != event.JoinRuleKnock {
		return found, refuse("People can join this room without an invitation. Make it invite-only: applicants' data gets posted there.")
	}
	var history event.HistoryVisibilityEventContent
	if r.get(event.StateHistoryVisibility, &history) && history.HistoryVisibility == event.HistoryVisibilityWorldReadable {
		return found, refuse("Anyone can read this room without joining. Change who can read its history.")
	}
	// Deleting one's own messages is a permission apart from writing them, and what
	// the bot says about an applicant has to go again.
	var levels event.PowerLevelsEventContent
	r.get(event.StatePowerLevels, &levels)
	own := levels.GetUserLevel(s.user)
	for _, kind := range []event.Type{event.EventMessage, event.EventEncrypted, event.EventRedaction} {
		if own < levels.GetEventLevel(kind) {
			return found, refuse("The bot may not send and delete messages in this room. Allow both in the room's settings.")
		}
	}
	return found, explain(r.err)
}

func refuse(message string) error { return service.NewError(service.Refused, message) }

type roomState struct {
	ctx    context.Context
	client *mautrix.Client
	room   id.RoomID
	err    error
}

// get tells whether the room has such a state. After an error, it has none.
func (r *roomState) get(kind event.Type, into any) bool {
	if r.err != nil {
		return false
	}
	err := explain(r.client.StateEvent(r.ctx, r.room, kind, "", into))
	if err != nil && !service.Is(err, service.NotFound) {
		r.err = err
	}
	return err == nil
}

// --- messages ----------------------------------------------------------------

func (s *Session) Send(ctx context.Context, room, key string, message service.Message) (string, error) {
	return s.send(ctx, room, key, format(message), message.Anywhere)
}

// Edit leaves the original in the room's history until that is removed.
func (s *Session) Edit(ctx context.Context, room, key, messageID string, message service.Message) (string, error) {
	return s.send(ctx, room, key, formatEdit(messageID, message), false)
}

func (s *Session) send(ctx context.Context, room, key string, content *event.MessageEventContent, anywhere bool) (string, error) {
	client, err := s.ready()
	if err != nil {
		return "", err
	}
	if !anywhere {
		// What we know of the room decides whether the message gets encrypted, and
		// right after signing in again we don't know it yet.
		if encrypted, err := client.StateStore.IsEncrypted(ctx, id.RoomID(room)); err != nil {
			return "", err
		} else if !encrypted {
			return "", service.NewError(service.Unavailable, "The bot has not caught up with the room yet.")
		}
	}
	return sendEvent(ctx, client, room, key, event.EventMessage, content)
}

// React is not encrypted: Matrix never does that.
func (s *Session) React(ctx context.Context, room, key, messageID, emoji string) (string, error) {
	client, err := s.ready()
	if err != nil {
		return "", err
	}
	return sendEvent(ctx, client, room, key, event.EventReaction, &event.ReactionEventContent{
		RelatesTo: event.RelatesTo{Type: event.RelAnnotation, EventID: id.EventID(messageID), Key: emoji}})
}

func (s *Session) Exists(ctx context.Context, room, eventID string) (bool, error) {
	client, err := s.ready()
	if err != nil {
		return false, err
	}
	found, err := client.GetEvent(ctx, id.RoomID(room), id.EventID(eventID))
	if err = explain(err); service.Is(err, service.NotFound) {
		return false, nil
	} else if err != nil {
		return false, err
	}
	// A deleted one is still there, but without its content.
	return found != nil && found.Unsigned.RedactedBecause == nil && len(found.Content.Raw) > 0, nil
}

func sendEvent(ctx context.Context, client *mautrix.Client, room, key string, kind event.Type, content any) (string, error) {
	sent, err := client.SendMessageEvent(ctx, id.RoomID(room), kind, content, mautrix.ReqSendEvent{TransactionID: key})
	if err != nil {
		return "", explain(err)
	} else if sent.EventID == "" {
		return "", service.NewError(service.Unavailable, "The homeserver did not confirm the message.")
	}
	return string(sent.EventID), nil
}

func (s *Session) Remove(ctx context.Context, room, key, messageID string) error {
	client, err := s.ready()
	if err != nil {
		return err
	}
	_, err = client.RedactEvent(ctx, id.RoomID(room), id.EventID(messageID), mautrix.ReqRedact{Reason: "Deleted from Waterhole", TxnID: key})
	return explain(err)
}

// --- receiving ---------------------------------------------------------------

// syncStore notes how far we are only once that is dealt with. The library does
// it before, and what comes while the process is stopped would be lost.
type syncStore struct {
	mautrix.SyncStore
	next string
}

func (s *syncStore) SaveNextBatch(_ context.Context, _ id.UserID, next string) error {
	s.next = next
	return nil
}

// Not kept, so that a new version of this program can have another filter.
func (s *syncStore) SaveFilterID(context.Context, id.UserID, string) error   { return nil }
func (s *syncStore) LoadFilterID(context.Context, id.UserID) (string, error) { return "", nil }

type syncer struct {
	*mautrix.DefaultSyncer
	session  *Session
	store    *syncStore
	failures int
}

const eventsPerSync = 100

func newSyncer(session *Session) *syncer {
	s := &syncer{DefaultSyncer: mautrix.NewDefaultSyncer(), session: session}
	nothing := &mautrix.FilterPart{NotTypes: []event.Type{{Type: "*"}}}
	s.FilterJSON = &mautrix.Filter{
		Presence: nothing, AccountData: nothing,
		Room: &mautrix.RoomFilter{
			Ephemeral: nothing, AccountData: nothing,
			Timeline: &mautrix.FilterPart{Limit: eventsPerSync},
		},
	}
	// Anyone can send anything; what doesn't parse is not for us.
	s.ParseErrorHandler = func(*event.Event, error) bool { return false }
	s.OnEventType(event.EventReaction, s.happened)
	s.OnEventType(event.EventMessage, s.happened)
	s.OnEventType(event.EventRedaction, s.takenBack)
	return s
}

func (s *syncer) ProcessResponse(ctx context.Context, res *mautrix.RespSync, since string) error {
	err := s.DefaultSyncer.ProcessResponse(ctx, res, since)
	if err != nil {
		// Something in there makes the library fall over. Going on from the same place
		// would do it again.
		s.session.provider.log.Error().Err(err).Msg("Skipping a part of what happened")
	}
	s.failures = 0
	for room, data := range res.Rooms.Join {
		if since != "" && data.Timeline.Limited && data.Timeline.PrevBatch != "" {
			s.fill(ctx, room, since, data.Timeline.PrevBatch)
		}
		if s.changedTo(event.MembershipJoin, data.State.Events, data.Timeline.Events) {
			s.session.listener.Joined(ctx, string(room))
		}
	}
	for room, data := range res.Rooms.Invite {
		if s.changedTo(event.MembershipInvite, data.State.Events) {
			s.session.listener.Invited(ctx, string(room))
		}
	}
	for room := range res.Rooms.Leave {
		s.session.listener.Left(ctx, string(room))
	}
	// Cut off in the middle, so some of it was not dealt with. It comes again after the
	// next start, and what was kept already is not kept twice (store.Record).
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return s.store.SyncStore.SaveNextBatch(ctx, s.session.user, s.store.next)
}

// changedTo tells whether one of these events is our own new membership.
func (s *syncer) changedTo(membership event.Membership, lists ...[]*event.Event) bool {
	for _, e := range slices.Concat(lists...) {
		if e.Type == event.StateMember && e.GetStateKey() == string(s.session.user) && e.Content.AsMember().Membership == membership {
			return true
		}
	}
	return false
}

// Only so that it ends some time.
const maxPages = 50

// fill gets what happened in a room between two syncs. A sync only carries the
// latest events.
func (s *syncer) fill(ctx context.Context, room id.RoomID, from, to string) {
	ctx = context.WithValue(ctx, mautrix.SyncTokenContextKey, from)
	for range maxPages {
		page, err := s.page(ctx, room, from, to)
		if err != nil {
			s.session.provider.log.Warn().Err(err).Msg("Can't read what was missed in a room")
			return
		}
		for _, e := range page.Chunk {
			// The state in between is of no interest; what counts came with the sync.
			if e.StateKey != nil {
				continue
			}
			e.RoomID = room
			e.Type.Class = event.MessageEventType
			if e.Content.ParseRaw(e.Type) == nil {
				s.Dispatch(ctx, e)
			}
		}
		if page.End == "" || page.End == from {
			return
		}
		from = page.End
	}
}

// page is one answer full of them. Nobody asks for these again, so a hiccup must not
// be the end of it. But everything else has to wait meanwhile.
func (s *syncer) page(ctx context.Context, room id.RoomID, from, to string) (*mautrix.RespMessages, error) {
	const attempts = 4
	for attempt := 1; ; attempt++ {
		page, err := s.session.client.Messages(ctx, room, from, to, mautrix.DirectionForward, nil, eventsPerSync)
		if err = explain(err); attempt == attempts || !service.Is(err, service.Unavailable, service.RateLimited) {
			return page, err
		}
		wait := time.Duration(1<<(attempt-1)) * time.Second
		var e *service.Error
		if errors.As(err, &e) {
			wait = min(max(wait, e.RetryAfter), 30*time.Second)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(wait):
		}
	}
}

func (s *syncer) OnFailedSync(_ *mautrix.RespSync, err error) (time.Duration, error) {
	err = explain(err)
	if service.Is(err, service.SignedOut) {
		return 0, err
	}
	s.failures++
	wait := min(time.Duration(1<<min(s.failures, 10))*time.Second, 5*time.Minute)
	var e *service.Error
	if errors.As(err, &e) && e.RetryAfter > wait {
		wait = min(e.RetryAfter, time.Hour)
	}
	s.session.provider.log.Warn().Err(err).Dur("wait", wait).Msg("Can't hear from the homeserver")
	return wait, nil
}

// What is older than this decides nothing any more. Rails has the same rule for bots
// that were out of work (Chat::Run::OLD_NEWS), but can't tell that we were.
const oldNews = 24 * time.Hour

// happened hands on what people say. Written by anyone in the room, with any
// client: no shape is guaranteed.
func (s *syncer) happened(ctx context.Context, e *event.Event) {
	// The first sync brings what was said before the bot came, or before it was
	// signed in again. Old news must not decide anything now.
	if ctx.Value(mautrix.SyncTokenContextKey) == "" || e.Sender == s.session.user ||
		time.Since(time.UnixMilli(e.Timestamp)) > oldNews || !valid(string(e.ID), "$") || !valid(string(e.Sender), "@") {
		return
	}
	out := service.Event{ID: string(e.ID), Room: string(e.RoomID), Sender: string(e.Sender)}
	var target id.EventID
	switch content := e.Content.Parsed.(type) {
	case *event.ReactionEventContent:
		// Matrix doesn't encrypt these.
		out.Kind, out.Text, out.Protected = service.Reaction, content.RelatesTo.Key, true
		target = content.RelatesTo.GetAnnotationID()
	case *event.MessageEventContent:
		if content.MsgType != event.MsgText || content.RelatesTo.GetReplaceID() != "" {
			return
		}
		out.Kind, out.Text, out.Protected = service.Text, withoutQuote(content.Body), e.Mautrix.WasEncrypted
		if target = content.RelatesTo.GetThreadParent(); target == "" {
			target = content.RelatesTo.GetReplyTo()
		}
		if reply := content.RelatesTo.GetNonFallbackReplyTo(); valid(string(reply), "$") {
			out.ReplyTo = string(reply)
		}
	default:
		return
	}
	if valid(string(target), "$") {
		out.Target = string(target)
	}
	if strings.ContainsRune(out.Text, 0) {
		return
	}
	s.session.listener.Happened(ctx, out)
}

// takenBack hands on what was deleted. The homeserver has checked that they may. What
// was deleted before we got to see it comes without its content, and so is nothing.
func (s *syncer) takenBack(ctx context.Context, e *event.Event) {
	// Where it says what was deleted depends on the room's version.
	deleted := e.Redacts
	if content, ok := e.Content.Parsed.(*event.RedactionEventContent); ok && deleted == "" {
		deleted = content.Redacts
	}
	if ctx.Value(mautrix.SyncTokenContextKey) == "" || e.Sender == s.session.user || !valid(string(deleted), "$") {
		return
	}
	s.session.listener.TakenBack(ctx, string(e.RoomID), string(deleted))
}

// valid: what a message refers to is up to its sender, and PostgreSQL refuses to
// even look for anything with a null character.
func valid(identifier, sigil string) bool {
	return strings.HasPrefix(identifier, sigil) && len(identifier) <= 255 && !strings.ContainsRune(identifier, 0)
}
