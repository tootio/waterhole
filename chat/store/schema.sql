-- Run at every start, so everything here has to be repeatable. Changes to a table
-- go below it as ALTER TABLE ... ADD COLUMN IF NOT EXISTS.
--
-- secret and identity columns are encrypted (secrets.go).
--
-- Rails keeps the ids of accounts and channels (id.go).

CREATE TABLE IF NOT EXISTS accounts (
  id uuid PRIMARY KEY,
  provider text NOT NULL,
  name text NOT NULL,
  server text NOT NULL,
  secret bytea NOT NULL,
  signed_out boolean NOT NULL DEFAULT false,
  -- Invitations are accepted until then: someone is connecting a room.
  expecting_until timestamptz,
  -- Since when Rails no longer knows this account.
  missing_since timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (provider, name)
);

-- Outlives the account (service.Vault).
CREATE TABLE IF NOT EXISTS identities (
  provider text NOT NULL,
  name text NOT NULL,
  identity bytea NOT NULL,
  PRIMARY KEY (provider, name)
);

CREATE TABLE IF NOT EXISTS logins (
  id text PRIMARY KEY,
  provider text NOT NULL,
  -- For signing in again: the only account this may be.
  account_id uuid REFERENCES accounts ON DELETE CASCADE,
  -- What the provider needs to finish, then the account's secret.
  secret bytea NOT NULL,
  name text,
  server text,
  expires_at timestamptz NOT NULL
);

-- One account in one room, for one bot. Two bots may share both.
CREATE TABLE IF NOT EXISTS channels (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL REFERENCES accounts ON DELETE CASCADE,
  room text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS channels_by_room ON channels (account_id, room);

-- Rooms the account is invited to or in, without a channel.
CREATE TABLE IF NOT EXISTS visits (
  account_id uuid NOT NULL REFERENCES accounts ON DELETE CASCADE,
  room text NOT NULL,
  invited_at timestamptz NOT NULL DEFAULT now(),
  joined_at timestamptz,
  greeted boolean NOT NULL DEFAULT false,
  PRIMARY KEY (account_id, room)
);

-- What was sent, by key. Without a message_id, it is on its way or got lost there.
CREATE TABLE IF NOT EXISTS messages (
  channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
  key text NOT NULL,
  message_id text,
  PRIMARY KEY (channel_id, key)
);
CREATE INDEX IF NOT EXISTS messages_by_id ON messages (message_id);

-- What people did, until Rails has read it. Without a channel, it is a code for
-- connecting the room.
CREATE TABLE IF NOT EXISTS events (
  number bigserial PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES accounts ON DELETE CASCADE,
  channel_id uuid REFERENCES channels ON DELETE CASCADE,
  room text NOT NULL,
  event_id text NOT NULL,
  sender text NOT NULL,
  kind text NOT NULL,
  target text,
  text text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS events_once ON events (account_id, coalesce(channel_id, '00000000-0000-0000-0000-000000000000'), event_id);
CREATE INDEX IF NOT EXISTS events_by_channel ON events (channel_id, number);

-- Reactions that can still be taken back (store.Hold). Then they become events.
CREATE TABLE IF NOT EXISTS held (
  number bigserial PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES accounts ON DELETE CASCADE,
  channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
  room text NOT NULL,
  event_id text NOT NULL,
  sender text NOT NULL,
  kind text NOT NULL,
  target text NOT NULL,
  text text NOT NULL,
  -- What it decides. Someone who says both means neither yet.
  verdict text NOT NULL,
  due_at timestamptz NOT NULL,
  UNIQUE (channel_id, event_id)
);

-- The bot's own reactions to its messages, for people to tap.
CREATE TABLE IF NOT EXISTS buttons (
  channel_id uuid NOT NULL REFERENCES channels ON DELETE CASCADE,
  message_id text NOT NULL,
  event_id text NOT NULL,
  PRIMARY KEY (channel_id, message_id, event_id)
);
