// Package service says what a chat service has to provide. One package each
// implements it (matrix, ...); everything else here knows no service by name.
package service

import (
	"context"
	"errors"
	"time"

	"go.mau.fi/util/dbutil"
)

// Provider signs accounts in and out, and brings them to life.
//
// Secrets and pending logins are for the provider alone to understand. They are
// encrypted wherever they are kept.
type Provider interface {
	// Begin finds the server and says how to sign in there.
	Begin(ctx context.Context, req LoginRequest) (Challenge, error)
	// Finish completes a sign-in. It returns ErrWaiting while the person has yet
	// to act somewhere else (a device code).
	Finish(ctx context.Context, pending []byte, answer Answer, identity IdentityFunc) (SignedIn, error)
	// SignOut ends a session. One that is already gone is fine.
	SignOut(ctx context.Context, secret []byte) error
	// Open does not connect yet: Session.Prepare and Session.Run do.
	Open(account Account, vault Vault, listener Listener) (Session, error)
}

type LoginRequest struct {
	Server string
	// Where the browser comes back to. Empty for a sign-in without one of its own,
	// as from a terminal.
	RedirectURI string
}

// Ways to sign in.
const (
	MethodBrowser  = "browser"  // open URL; it comes back to RedirectURI
	MethodDevice   = "device"   // open URL anywhere, and poll Finish
	MethodPassword = "password" // no new login there; URL may offer a browser sign-in as well
)

type Challenge struct {
	Method string
	URL    string
	// What URL comes back with, to tell that it is the same browser.
	State string
	// To compare with what the page shows, for MethodDevice.
	Code string
	// Opaque; Finish needs it.
	Pending []byte
}

// Answer is whatever of these the sign-in came back with.
type Answer struct {
	Code     string // OAuth
	Token    string // single sign-on
	User     string
	Password string
}

type SignedIn struct {
	Name   string // the account, as the service writes it
	Server string
	Secret []byte
}

// IdentityFunc looks up what Vault.SaveIdentity kept for an account of that
// name, or nil.
type IdentityFunc func(ctx context.Context, name string) ([]byte, error)

type Account struct {
	Name   string
	Server string
	Secret []byte
}

// Vault is where a session keeps what must survive a restart.
type Vault interface {
	// Save replaces the account's secret.
	Save(ctx context.Context, secret []byte) error
	// The identity outlives the account: what proves to others that the account is
	// the same one as before must be there when it is signed in again later.
	Identity(ctx context.Context) ([]byte, error)
	SaveIdentity(ctx context.Context, identity []byte) error
	// Database is for this account alone.
	Database(ctx context.Context) (*dbutil.Database, error)
	// Key is derived from the deployment's, for what goes into Database.
	Key() []byte
}

// Session is one signed-in account. All errors that are the service's doing
// are *Error.
type Session interface {
	// Prepare connects, and does what a new account needs doing once.
	Prepare(ctx context.Context) error
	// Run receives until ctx ends, or something is wrong.
	Run(ctx context.Context) error

	// Check tells whether a room is one to post applicants' data in, and joins it
	// if the account is invited. An *Error of kind Refused says what to change.
	Check(ctx context.Context, room string) (Room, error)
	Join(ctx context.Context, room string) error
	Leave(ctx context.Context, room string) error

	// Send returns the message's id. The same key twice posts once.
	Send(ctx context.Context, room, key string, message Message) (string, error)
	// Edit replaces a message with a text, with or without a link.
	Edit(ctx context.Context, room, key, messageID string, message Message) (string, error)
	Remove(ctx context.Context, room, key, messageID string) error
	// React returns the reaction's id, with which Remove takes it back.
	React(ctx context.Context, room, key, messageID, emoji string) (string, error)
	// Exists tells whether an event is still there, and not deleted.
	Exists(ctx context.Context, room, eventID string) (bool, error)
}

type Room struct {
	ID   string
	Name string
}

// Message is one of: a card, or a text with or without a link.
type Message struct {
	Card *Card
	Text string
	URL  string
	// Addresses the text to the sender of an event.
	ReplyTo *ReplyTo
	// Talking to a room before it is known to be a suitable one.
	Anywhere bool
}

type Card struct {
	Title string      `json:"title"`
	Rows  [][2]string `json:"rows"`
	URL   string      `json:"url"`
	Notes []string    `json:"notes"`
}

type ReplyTo struct {
	EventID string `json:"event"`
	Sender  string `json:"sender"`
	// The message to keep the conversation with, where the service has threads.
	Thread string `json:"thread"`
}

// Listener hears what happens in an account's rooms.
type Listener interface {
	Invited(ctx context.Context, room string)
	Joined(ctx context.Context, room string)
	Left(ctx context.Context, room string)
	Happened(ctx context.Context, event Event)
	// TakenBack: an event was deleted, as happens to a reaction tapped again.
	TakenBack(ctx context.Context, room, eventID string)
}

const (
	Reaction = "reaction"
	Text     = "text"
	// Meant for the bot, but not something it knows. Kept without its text: only
	// that it happened is passed on, so that the bot can say it didn't understand.
	Unclear = "unclear"
)

type Event struct {
	ID     string
	Room   string
	Sender string
	Kind   string
	// What it refers to, if anything.
	Target string
	// The message it answers, if it was written as an answer: in a thread, Target
	// is where the thread starts, and saying something there is not yet speaking
	// to the bot.
	ReplyTo string
	Text    string
	// Whether it arrived as protected as the service can.
	Protected bool
}

// ErrWaiting is no failure: ask again.
var ErrWaiting = errors.New("waiting for the sign-in")

// Error kinds, as Rails knows them (app/models/chat.rb).
const (
	// The service said no, or the room isn't suitable. Trying again changes
	// nothing. The message is for the owner.
	Refused = "refused"
	// As Refused, and the account is of no use until it is signed in again.
	SignedOut = "signed_out"
	// Down, slow or making no sense. Try again later.
	Unavailable = "unavailable"
	// This message is the problem, not the service.
	Unprocessable = "unprocessable"
	RateLimited   = "rate_limited"
	// No such room, message or event.
	NotFound = "not_found"
)

type Error struct {
	Kind       string
	Message    string
	RetryAfter time.Duration
}

func (e *Error) Error() string { return e.Message }

func NewError(kind, message string) *Error { return &Error{Kind: kind, Message: message} }

// Is tells whether err is an *Error of one of these kinds.
func Is(err error, kinds ...string) bool {
	var e *Error
	if !errors.As(err, &e) {
		return false
	}
	for _, kind := range kinds {
		if e.Kind == kind {
			return true
		}
	}
	return false
}
