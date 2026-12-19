// Package storetest gives tests a database of their own. It needs a PostgreSQL
// server, found with the usual PG* variables.
package storetest

import (
	"database/sql"
	"fmt"
	"math/rand/v2"
	"strings"
	"testing"

	"github.com/lib/pq"

	"github.com/tootio/waterhole/chat/store"
)

var Keys, _ = store.NewKeys(strings.Repeat("throwaway ", 4))

func Config(t testing.TB) pq.Config {
	t.Helper()
	config, err := pq.NewConfig("")
	if err != nil {
		t.Fatal(err)
	}
	config.SSLMode = pq.SSLModePrefer
	config.Database = "postgres"
	connector, err := pq.NewConnectorConfig(config)
	if err != nil {
		t.Fatal(err)
	}
	admin := sql.OpenDB(connector)
	name := fmt.Sprintf("waterhole_chat_go_test_%d", rand.Uint32())
	if _, err := admin.Exec(`CREATE DATABASE ` + name); err != nil {
		t.Fatal("these tests need a PostgreSQL server: ", err)
	}
	t.Cleanup(func() {
		if _, err := admin.Exec(`DROP DATABASE ` + name + ` WITH (FORCE)`); err != nil {
			t.Error(err)
		}
		admin.Close()
	})
	config = config.Clone()
	config.Database = name
	return config
}

// Store can also make time pass.
type Store struct {
	*store.Store
	db *sql.DB
}

func Open(t testing.TB) *Store {
	t.Helper()
	config := Config(t)
	connector, err := pq.NewConnectorConfig(config)
	if err != nil {
		t.Fatal(err)
	}
	s, err := store.Open(t.Context(), config, Keys)
	if err != nil {
		t.Fatal(err)
	}
	db := sql.OpenDB(connector)
	t.Cleanup(func() { db.Close(); s.Close() })
	return &Store{s, db}
}

// Age makes everything a day older.
func (s *Store) Age(t testing.TB) {
	t.Helper()
	for _, query := range []string{
		`UPDATE accounts SET created_at = created_at - interval '1 day', missing_since = missing_since - interval '1 day'`,
		`UPDATE channels SET created_at = created_at - interval '1 day'`,
		`UPDATE visits SET joined_at = joined_at - interval '1 day'`,
		`UPDATE logins SET expires_at = expires_at - interval '1 day'`,
		`UPDATE events SET created_at = created_at - interval '1 day'`,
		`UPDATE held SET due_at = due_at - interval '1 day'`,
	} {
		if _, err := s.db.ExecContext(t.Context(), query); err != nil {
			t.Fatal(err)
		}
	}
}
