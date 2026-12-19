// Package store keeps what must survive a restart, in a PostgreSQL database of
// its own.
package store

import (
	"context"
	"database/sql"
	_ "embed"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/lib/pq"
	"go.mau.fi/util/dbutil"

	"github.com/tootio/waterhole/chat/service"
)

//go:embed schema.sql
var schema string

// ErrNotFound: no such row.
var ErrNotFound = errors.New("not found")

type Store struct {
	Keys   Keys
	db     *sql.DB
	config pq.Config
	// Holds the claim on the database.
	lock *sql.Conn
	// Numbers are handed out in the order of becoming visible only if nobody else
	// is in between, and Rails reads by number.
	numbering sync.Mutex
}

// Open connects and creates what isn't there yet. The database itself has to
// exist.
func Open(ctx context.Context, config pq.Config, keys Keys) (*Store, error) {
	db, err := connect(config, 10)
	if err != nil {
		return nil, err
	}
	s := &Store{Keys: keys, db: db, config: config}
	if err := s.claim(ctx); err != nil {
		db.Close()
		return nil, err
	}
	if _, err := db.ExecContext(ctx, schema); err != nil {
		s.Close()
		return nil, fmt.Errorf("preparing the database: %w", err)
	}
	return s, nil
}

// How long to wait for the previous process to finish, as after an upgrade.
const claimWithin = 30 * time.Second

// claim makes sure that only one process works with this database. Two would use
// the same refresh tokens and encryption sessions, and the homeserver would sign
// the bots out.
func (s *Store) claim(ctx context.Context) error {
	conn, err := s.db.Conn(ctx)
	if err != nil {
		return err
	}
	for deadline := time.Now().Add(claimWithin); ; {
		var free bool
		if err := conn.QueryRowContext(ctx, `SELECT pg_try_advisory_lock(7261626)`).Scan(&free); err != nil {
			conn.Close()
			return err
		} else if free {
			s.lock = conn
			return nil
		} else if time.Now().After(deadline) {
			conn.Close()
			return errors.New("another chat process is using this database")
		}
		select {
		case <-ctx.Done():
			conn.Close()
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

func connect(config pq.Config, size int) (*sql.DB, error) {
	connector, err := pq.NewConnectorConfig(config)
	if err != nil {
		return nil, err
	}
	db := sql.OpenDB(connector)
	db.SetMaxOpenConns(size)
	db.SetMaxIdleConns(1)
	// There is one pool per account. Idle ones must not use up the server's
	// connections.
	db.SetConnMaxIdleTime(5 * time.Second)
	return db, nil
}

func (s *Store) Close() error {
	// Back to the pool, which then closes it, and with that gives up the lock.
	s.lock.Close()
	return s.db.Close()
}

func (s *Store) Ping(ctx context.Context) error { return s.db.PingContext(ctx) }

// --- accounts ----------------------------------------------------------------

type Account struct {
	ID             ID
	Provider       string
	Name           string
	Server         string
	SignedOut      bool
	ExpectingUntil time.Time
	MissingSince   time.Time
	Secret         []byte
}

const accountColumns = `id, provider, name, server, signed_out, expecting_until, missing_since, secret`

type scanner interface{ Scan(...any) error }

func (s *Store) scanAccount(row scanner) (Account, error) {
	var a Account
	var expecting, missing sql.NullTime
	var sealed []byte
	if err := row.Scan(&a.ID, &a.Provider, &a.Name, &a.Server, &a.SignedOut, &expecting, &missing, &sealed); err != nil {
		return a, notFound(err)
	}
	a.ExpectingUntil, a.MissingSince = expecting.Time, missing.Time
	var err error
	a.Secret, err = s.Keys.open(accountPlace(a.ID), sealed)
	return a, err
}

func accountPlace(id ID) string { return "account " + id.String() }

func (s *Store) Accounts(ctx context.Context) ([]Account, error) {
	return list(ctx, s, s.scanAccount, `SELECT `+accountColumns+` FROM accounts ORDER BY id`)
}

func (s *Store) Account(ctx context.Context, id ID) (Account, error) {
	return s.scanAccount(s.db.QueryRowContext(ctx, `SELECT `+accountColumns+` FROM accounts WHERE id = $1`, id))
}

func (s *Store) AccountNamed(ctx context.Context, provider, name string) (Account, error) {
	return s.scanAccount(s.db.QueryRowContext(ctx, `SELECT `+accountColumns+` FROM accounts WHERE provider = $1 AND name = $2`, provider, name))
}

func (s *Store) CreateAccount(ctx context.Context, provider string, signedIn service.SignedIn) (Account, error) {
	// Made here because the secret is encrypted for it.
	id := NewID()
	_, err := s.db.ExecContext(ctx, `INSERT INTO accounts (id, provider, name, server, secret) VALUES ($1, $2, $3, $4, $5)`,
		id, provider, signedIn.Name, signedIn.Server, s.Keys.seal(accountPlace(id), signedIn.Secret))
	if err != nil {
		return Account{}, err
	}
	return s.Account(ctx, id)
}

func (s *Store) SaveSecret(ctx context.Context, id ID, secret []byte) error {
	return s.exec(ctx, `UPDATE accounts SET secret = $2 WHERE id = $1`, id, s.Keys.seal(accountPlace(id), secret))
}

// Renew is for an account that was signed in again.
func (s *Store) Renew(ctx context.Context, id ID, signedIn service.SignedIn) error {
	if err := s.DropDatabase(ctx, id); err != nil {
		return err
	}
	return s.exec(ctx, `UPDATE accounts SET secret = $2, server = $3, signed_out = false WHERE id = $1`,
		id, s.Keys.seal(accountPlace(id), signedIn.Secret), signedIn.Server)
}

// MarkSignedOut also forgets what is held: once the account is signed in again, that
// is old news.
func (s *Store) MarkSignedOut(ctx context.Context, id ID) error {
	return s.exec(ctx, `WITH forgotten AS (DELETE FROM held WHERE account_id = $1) UPDATE accounts SET signed_out = true WHERE id = $1`, id)
}

func (s *Store) Expect(ctx context.Context, id ID, until time.Time) error {
	return s.exec(ctx, `UPDATE accounts SET expecting_until = $2 WHERE id = $1`, id, until)
}

func (s *Store) DeleteAccount(ctx context.Context, id ID) error {
	if err := s.DropDatabase(ctx, id); err != nil {
		return err
	}
	_, err := s.db.ExecContext(ctx, `DELETE FROM accounts WHERE id = $1`, id)
	return err
}

func (s *Store) Identity(ctx context.Context, provider, name string) ([]byte, error) {
	var sealed []byte
	err := s.db.QueryRowContext(ctx, `SELECT identity FROM identities WHERE provider = $1 AND name = $2`, provider, name).Scan(&sealed)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	return s.Keys.open("identity "+name, sealed)
}

func (s *Store) SaveIdentity(ctx context.Context, provider, name string, identity []byte) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO identities (provider, name, identity) VALUES ($1, $2, $3)
		ON CONFLICT (provider, name) DO UPDATE SET identity = excluded.identity`, provider, name, s.Keys.seal("identity "+name, identity))
	return err
}

// --- what Rails still knows --------------------------------------------------

// Too new to be on a list that was put together a moment ago.
const tooNew = `created_at > now() - interval '5 minutes'`

// Inventory compares with what Rails still has. It drops channels that are gone
// there, and notes since when accounts are.
func (s *Store) Inventory(ctx context.Context, accounts, channels []ID) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, step := range []struct {
		query string
		ids   []ID
	}{
		{`UPDATE accounts SET missing_since = CASE WHEN id = ANY($1::uuid[]) THEN NULL ELSE coalesce(missing_since, now()) END
			WHERE (id = ANY($1::uuid[])) = (missing_since IS NOT NULL) AND NOT (missing_since IS NULL AND ` + tooNew + `)`, accounts},
		// The rooms become visits that have lasted too long already, so that leaving
		// them is tried until it works.
		{`INSERT INTO visits (account_id, room, joined_at, greeted)
			SELECT DISTINCT account_id, room, now() - interval '1 day', true FROM channels WHERE id <> ALL($1::uuid[]) AND NOT (` + tooNew + `)
			ON CONFLICT (account_id, room) DO NOTHING`, channels},
		{`DELETE FROM channels WHERE id <> ALL($1::uuid[]) AND NOT (` + tooNew + `)`, channels},
	} {
		if _, err := tx.ExecContext(ctx, step.query, pq.Array(texts(step.ids))); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// --- signing in --------------------------------------------------------------

type Login struct {
	ID        string
	Provider  string
	AccountID ID     // zero for a new account
	Name      string // empty until the sign-in is finished
	Server    string
	Secret    []byte
	ExpiresAt time.Time
}

func (s *Store) CreateLogin(ctx context.Context, login Login) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO logins (id, provider, account_id, secret, expires_at) VALUES ($1, $2, $3, $4, $5)`,
		login.ID, login.Provider, login.AccountID, s.Keys.seal("login "+login.ID, login.Secret), login.ExpiresAt)
	return err
}

func (s *Store) scanLogin(row scanner) (Login, error) {
	var l Login
	var name, server sql.NullString
	var sealed []byte
	if err := row.Scan(&l.ID, &l.Provider, &l.AccountID, &name, &server, &sealed, &l.ExpiresAt); err != nil {
		return l, notFound(err)
	}
	l.Name, l.Server = name.String, server.String
	var err error
	l.Secret, err = s.Keys.open("login "+l.ID, sealed)
	return l, err
}

const loginColumns = `id, provider, account_id, name, server, secret, expires_at`

func (s *Store) Login(ctx context.Context, id string) (Login, error) {
	return s.scanLogin(s.db.QueryRowContext(ctx, `SELECT `+loginColumns+` FROM logins WHERE id = $1 AND expires_at > now()`, id))
}

func (s *Store) ExpiredLogins(ctx context.Context) ([]string, error) {
	return list(ctx, s, scanText, `SELECT id FROM logins WHERE expires_at <= now()`)
}

func (s *Store) ExpiredLogin(ctx context.Context, id string) (Login, error) {
	return s.scanLogin(s.db.QueryRowContext(ctx, `SELECT `+loginColumns+` FROM logins WHERE id = $1 AND expires_at <= now()`, id))
}

func (s *Store) FinishLogin(ctx context.Context, id string, signedIn service.SignedIn) error {
	return s.exec(ctx, `UPDATE logins SET name = $2, server = $3, secret = $4 WHERE id = $1`,
		id, signedIn.Name, signedIn.Server, s.Keys.seal("login "+id, signedIn.Secret))
}

func (s *Store) DeleteLogin(ctx context.Context, id string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM logins WHERE id = $1`, id)
	return err
}

// --- rooms -------------------------------------------------------------------

type Channel struct {
	ID        ID
	AccountID ID
	Room      string
}

func (s *Store) Channel(ctx context.Context, id ID) (Channel, error) {
	var c Channel
	err := s.db.QueryRowContext(ctx, `SELECT id, account_id, room FROM channels WHERE id = $1`, id).Scan(&c.ID, &c.AccountID, &c.Room)
	return c, notFound(err)
}

func (s *Store) ChannelsIn(ctx context.Context, accountID ID, room string) ([]ID, error) {
	return list(ctx, s, scanID, `SELECT id FROM channels WHERE account_id = $1 AND room = $2`, accountID, room)
}

// Rooms the account has channels in.
func (s *Store) Rooms(ctx context.Context, accountID ID) ([]string, error) {
	return list(ctx, s, scanText, `SELECT DISTINCT room FROM channels WHERE account_id = $1`, accountID)
}

func (s *Store) CreateChannel(ctx context.Context, accountID ID, room string) (Channel, error) {
	c := Channel{AccountID: accountID, Room: room}
	err := s.db.QueryRowContext(ctx, `WITH visited AS (DELETE FROM visits WHERE account_id = $1 AND room = $2)
		INSERT INTO channels (account_id, room) VALUES ($1, $2) RETURNING id`, accountID, room).Scan(&c.ID)
	return c, err
}

type Visit struct {
	Room     string
	JoinedAt time.Time
	Greeted  bool
}

func scanVisit(row scanner) (Visit, error) {
	var v Visit
	var joined sql.NullTime
	err := row.Scan(&v.Room, &joined, &v.Greeted)
	v.JoinedAt = joined.Time
	return v, notFound(err)
}

func (s *Store) Visit(ctx context.Context, accountID ID, room string) (Visit, error) {
	return scanVisit(s.db.QueryRowContext(ctx, `SELECT room, joined_at, greeted FROM visits WHERE account_id = $1 AND room = $2`, accountID, room))
}

// Invitations nobody accepted yet, the latest first.
func (s *Store) Invitations(ctx context.Context, accountID ID) ([]Visit, error) {
	return list(ctx, s, scanVisit, `SELECT room, joined_at, greeted FROM visits
		WHERE account_id = $1 AND joined_at IS NULL ORDER BY invited_at DESC`, accountID)
}

// Visited rooms, the longest first.
func (s *Store) Visits(ctx context.Context, accountID ID) ([]Visit, error) {
	return list(ctx, s, scanVisit, `SELECT room, joined_at, greeted FROM visits
		WHERE account_id = $1 AND joined_at IS NOT NULL ORDER BY joined_at`, accountID)
}

// How many invitations to remember. Anyone can send them.
const maxInvitations = 100

func (s *Store) SaveInvitation(ctx context.Context, accountID ID, room string) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO visits (account_id, room) VALUES ($1, $2)
		ON CONFLICT (account_id, room) DO UPDATE SET invited_at = now(), joined_at = NULL, greeted = false`, accountID, room)
	if err != nil {
		return err
	}
	_, err = s.db.ExecContext(ctx, `DELETE FROM visits WHERE account_id = $1 AND joined_at IS NULL AND (invited_at < now() - interval '1 day' OR room NOT IN
		(SELECT room FROM visits WHERE account_id = $1 AND joined_at IS NULL ORDER BY invited_at DESC LIMIT $2))`, accountID, maxInvitations)
	return err
}

func (s *Store) MarkJoined(ctx context.Context, accountID ID, room string) error {
	return s.exec(ctx, `UPDATE visits SET joined_at = now() WHERE account_id = $1 AND room = $2`, accountID, room)
}

// MarkGreeted tells whether it was about time, which it only is once.
func (s *Store) MarkGreeted(ctx context.Context, accountID ID, room string) (bool, error) {
	err := s.exec(ctx, `UPDATE visits SET greeted = true WHERE account_id = $1 AND room = $2 AND joined_at IS NOT NULL AND NOT greeted`, accountID, room)
	if errors.Is(err, ErrNotFound) {
		return false, nil
	}
	return err == nil, err
}

func (s *Store) DeleteVisit(ctx context.Context, accountID ID, room string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM visits WHERE account_id = $1 AND room = $2`, accountID, room)
	return err
}

// --- messages ----------------------------------------------------------------

// MessageID is empty for a key that isn't known to have been sent.
func (s *Store) MessageID(ctx context.Context, channelID ID, key string) (string, error) {
	var id sql.NullString
	err := s.db.QueryRowContext(ctx, `SELECT message_id FROM messages WHERE channel_id = $1 AND key = $2`, channelID, key).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return id.String, err
}

func (s *Store) Sending(ctx context.Context, channelID ID, key string) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO messages (channel_id, key) VALUES ($1, $2) ON CONFLICT DO NOTHING`, channelID, key)
	return err
}

func (s *Store) Sent(ctx context.Context, channelID ID, key, messageID string) error {
	return s.exec(ctx, `UPDATE messages SET message_id = $3 WHERE channel_id = $1 AND key = $2`, channelID, key, messageID)
}

func (s *Store) NotSent(ctx context.Context, channelID ID, key string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM messages WHERE channel_id = $1 AND key = $2 AND message_id IS NULL`, channelID, key)
	return err
}

func (s *Store) Removed(ctx context.Context, channelID ID, messageID string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM messages WHERE channel_id = $1 AND message_id = $2`, channelID, messageID)
	return err
}

// ChannelsOf finds whose message something in a room refers to. A channel that is
// just sending one counts as well: people can be faster than the answer that
// tells us the message's id. Rails ignores what isn't on one of its cards.
func (s *Store) ChannelsOf(ctx context.Context, accountID ID, room, messageID string) ([]ID, error) {
	return list(ctx, s, scanID, `SELECT id FROM channels WHERE account_id = $1 AND room = $2
		AND EXISTS (SELECT 1 FROM messages WHERE channel_id = channels.id AND (message_id = $3 OR message_id IS NULL))`, accountID, room, messageID)
}

// --- events ------------------------------------------------------------------

type Event struct {
	Number int64  `json:"number"`
	ID     string `json:"id"`
	Room   string `json:"room"`
	Sender string `json:"sender"`
	Kind   string `json:"kind"`
	Target string `json:"target,omitempty"`
	Text   string `json:"text"`
}

// Record keeps an event for a channel, or for the account with a zero channelID.
// One that is there already is not kept twice.
func (s *Store) Record(ctx context.Context, accountID, channelID ID, event service.Event) error {
	s.numbering.Lock()
	defer s.numbering.Unlock()
	_, err := s.db.ExecContext(ctx, `INSERT INTO events (account_id, channel_id, room, event_id, sender, kind, target, text)
		VALUES ($1, $2::uuid, $3, $4, $5, $6, nullif($7, ''), $8) ON CONFLICT DO NOTHING`,
		accountID, channelID, event.Room, event.ID, event.Sender, event.Kind, event.Target, event.Text)
	return err
}

func scanEvent(row scanner) (Event, error) {
	var e Event
	var target sql.NullString
	err := row.Scan(&e.Number, &e.ID, &e.Room, &e.Sender, &e.Kind, &target, &e.Text)
	e.Target = target.String
	return e, err
}

const maxEvents = 100

// Events after a number, and the number to go on from. What comes up to `after`
// has been dealt with, and is deleted. A negative one means from now on.
func (s *Store) Events(ctx context.Context, accountID, channelID ID, after int64) ([]Event, int64, error) {
	const mine = ` account_id = $1 AND channel_id IS NOT DISTINCT FROM $2::uuid`
	if after < 0 {
		// Not the sequence's value: that is only the latest number of all.
		var last int64
		err := s.db.QueryRowContext(ctx, `SELECT coalesce(max(number), 0) FROM events WHERE`+mine, accountID, channelID).Scan(&last)
		return []Event{}, last, err
	}
	if _, err := s.db.ExecContext(ctx, `DELETE FROM events WHERE`+mine+` AND number <= $3`, accountID, channelID, after); err != nil {
		return nil, 0, err
	}
	events, err := list(ctx, s, scanEvent, `SELECT number, event_id, room, sender, kind, target, text FROM events
		WHERE`+mine+` ORDER BY number LIMIT $3`, accountID, channelID, maxEvents)
	if n := len(events); n > 0 {
		after = events[n-1].Number
	}
	return events, after, err
}

// ForgetOldEvents is for bots nobody reads for: paused, or gone. And for people who
// reacted both ways and left it at that.
func (s *Store) ForgetOldEvents(ctx context.Context) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM events WHERE created_at < now() - interval '1 day'`)
	// All that someone said about a message goes at once: what is left of a
	// contradiction would decide.
	_, e := s.db.ExecContext(ctx, `DELETE FROM held WHERE NOT EXISTS (SELECT 1 FROM held other WHERE other.channel_id = held.channel_id
		AND other.sender = held.sender AND other.target = held.target AND other.due_at > now() - interval '1 day')`)
	return errors.Join(err, e)
}

// --- events that can still be taken back -------------------------------------

// Hold keeps a decision for a channel until Release, unless TakeBack comes first.
func (s *Store) Hold(ctx context.Context, accountID, channelID ID, event service.Event, verdict string, wait time.Duration) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO held (account_id, channel_id, room, event_id, sender, kind, target, text, verdict, due_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, now() + make_interval(secs => $10)) ON CONFLICT DO NOTHING`,
		accountID, channelID, event.Room, event.ID, event.Sender, event.Kind, event.Target, event.Text, verdict, wait.Seconds())
	return err
}

// TakeBack forgets a held event. What else its sender said about the same message
// starts to wait anew: they are still changing their mind. Tells whether there is
// such.
func (s *Store) TakeBack(ctx context.Context, accountID ID, room, eventID string, wait time.Duration) (bool, error) {
	err := s.exec(ctx, `WITH gone AS (DELETE FROM held WHERE account_id = $1 AND room = $2 AND event_id = $3 RETURNING channel_id, sender, target)
		UPDATE held SET due_at = now() + make_interval(secs => $4) FROM gone
		WHERE held.channel_id = gone.channel_id AND held.sender = gone.sender AND held.target = gone.target AND held.event_id <> $3`,
		accountID, room, eventID, wait.Seconds())
	if errors.Is(err, ErrNotFound) {
		return false, nil
	}
	return err == nil, err
}

// What can be released: not what its sender contradicts, and no old news, as after the
// process was down for long.
const releasable = ` due_at <= now() AND due_at > now() - interval '1 day' AND NOT EXISTS (SELECT 1 FROM held other
	WHERE other.channel_id = held.channel_id AND other.sender = held.sender AND other.target = held.target AND other.verdict <> held.verdict)`

type Held struct{ Room, EventID string }

// Due lists an account's held events that can be released.
func (s *Store) Due(ctx context.Context, accountID ID) ([]Held, error) {
	return list(ctx, s, func(row scanner) (Held, error) {
		var h Held
		err := row.Scan(&h.Room, &h.EventID)
		return h, err
	}, `SELECT room, event_id FROM held WHERE account_id = $1 AND`+releasable+` GROUP BY room, event_id ORDER BY min(number)`, accountID)
}

// Release makes a held event one for Rails, and tells for which channels. None if it
// was taken back or contradicted since it was found to be due.
func (s *Store) Release(ctx context.Context, accountID ID, held Held) ([]ID, error) {
	s.numbering.Lock()
	defer s.numbering.Unlock()
	return list(ctx, s, scanID, `WITH due AS (
			DELETE FROM held WHERE account_id = $1 AND room = $2 AND event_id = $3 AND`+releasable+` RETURNING *
		), released AS (
			INSERT INTO events (account_id, channel_id, room, event_id, sender, kind, target, text, created_at)
			SELECT account_id, channel_id, room, event_id, sender, kind, target, text, due_at FROM due ON CONFLICT DO NOTHING
		) SELECT channel_id FROM due`, accountID, held.Room, held.EventID)
}

// --- buttons -----------------------------------------------------------------

func (s *Store) SaveButton(ctx context.Context, channelID ID, messageID, eventID string) error {
	_, err := s.db.ExecContext(ctx, `INSERT INTO buttons (channel_id, message_id, event_id) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`,
		channelID, messageID, eventID)
	return err
}

func (s *Store) Buttons(ctx context.Context, channelID ID, messageID string) ([]string, error) {
	return list(ctx, s, scanText, `SELECT event_id FROM buttons WHERE channel_id = $1 AND message_id = $2`, channelID, messageID)
}

func (s *Store) DeleteButton(ctx context.Context, channelID ID, eventID string) error {
	_, err := s.db.ExecContext(ctx, `DELETE FROM buttons WHERE channel_id = $1 AND event_id = $2`, channelID, eventID)
	return err
}

// --- a database per account --------------------------------------------------

// Database is a schema for one account. The library that uses it would share
// what it knows of rooms and other people's devices between all accounts in a
// database. But it has that from the account's homeserver, which one instance's
// owner picked, and which must have no say in who another's bot encrypts for.
func (s *Store) Database(ctx context.Context, accountID ID) (*dbutil.Database, error) {
	name := schemaName(accountID)
	// The version tables are ours to create: the library looks for them in all
	// schemas, and finds those of other accounts.
	_, err := s.db.ExecContext(ctx, fmt.Sprintf(`CREATE SCHEMA IF NOT EXISTS %[1]s;
		CREATE TABLE IF NOT EXISTS %[1]s.mx_version (version integer, compat integer);
		CREATE TABLE IF NOT EXISTS %[1]s.crypto_version (version integer, compat integer)`, name))
	if err != nil {
		return nil, err
	}
	config := s.config.Clone()
	if config.Runtime == nil {
		config.Runtime = map[string]string{}
	}
	config.Runtime["search_path"] = name
	db, err := connect(config, 4)
	if err != nil {
		return nil, err
	}
	return dbutil.NewWithDB(db, "postgres")
}

func (s *Store) DropDatabase(ctx context.Context, accountID ID) error {
	_, err := s.db.ExecContext(ctx, `DROP SCHEMA IF EXISTS `+schemaName(accountID)+` CASCADE`)
	return err
}

func schemaName(accountID ID) string { return "account_" + accountID.plain() }

// --- helpers -----------------------------------------------------------------

// exec expects to change something.
func (s *Store) exec(ctx context.Context, query string, args ...any) error {
	result, err := s.db.ExecContext(ctx, query, args...)
	if err != nil {
		return err
	}
	if n, err := result.RowsAffected(); err != nil || n == 0 {
		return errors.Join(err, ErrNotFound)
	}
	return nil
}

func notFound(err error) error {
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	return err
}

func scanID(row scanner) (ID, error) {
	var id ID
	err := row.Scan(&id)
	return id, err
}

func scanText(row scanner) (string, error) {
	var text string
	err := row.Scan(&text)
	return text, err
}

// list is empty rather than nil: it may become JSON.
func list[T any](ctx context.Context, s *Store, scan func(scanner) (T, error), query string, args ...any) ([]T, error) {
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []T{}
	for rows.Next() {
		item, err := scan(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}
