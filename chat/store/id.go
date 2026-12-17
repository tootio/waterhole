package store

import (
	"database/sql/driver"
	"fmt"
	"strings"
	"uuid"
)

// ID names an account or a channel, and Rails keeps it. Random, so that if this
// database is lost, an old one doesn't come to mean another instance's room.
type ID uuid.UUID

func NewID() ID { return ID(uuid.NewV4()) }

func ParseID(text string) (ID, error) {
	id, err := uuid.Parse(text)
	return ID(id), err
}

func (id ID) String() string { return uuid.UUID(id).String() }

func (id ID) IsZero() bool { return id == ID{} }

func (id ID) MarshalText() ([]byte, error) { return uuid.UUID(id).MarshalText() }

func (id *ID) UnmarshalText(text []byte) error { return (*uuid.UUID)(id).UnmarshalText(text) }

// Value is NULL for the zero one: no account or channel.
func (id ID) Value() (driver.Value, error) {
	if id.IsZero() {
		return nil, nil
	}
	return id.String(), nil
}

func (id *ID) Scan(src any) error {
	switch v := src.(type) {
	case nil:
		*id = ID{}
		return nil
	case []byte:
		return id.UnmarshalText(v)
	case string:
		return id.UnmarshalText([]byte(v))
	}
	return fmt.Errorf("can't read an id from %T", src)
}

func texts(ids []ID) []string {
	out := make([]string, len(ids))
	for i, id := range ids {
		out[i] = id.String()
	}
	return out
}

// For names in SQL, which can't have dashes.
func (id ID) plain() string { return strings.ReplaceAll(id.String(), "-", "") }
