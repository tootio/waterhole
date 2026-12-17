package main

import (
	"cmp"
	"errors"
	"fmt"
	"os"
	"strconv"

	"github.com/lib/pq"

	"github.com/tootio/waterhole/chat/store"
)

// config is read from the same variables as the Rails app's; see
// .env.production.sample.
type config struct {
	enabled  bool
	local    bool
	url      string // of this Waterhole
	socket   string
	newsURL  string
	keys     store.Keys
	database pq.Config
}

func readConfig(env func(string) string) (config, error) {
	c := config{
		local:  env("RAILS_ENV") == "development" || env("RAILS_ENV") == "test",
		socket: cmp.Or(env("WATERHOLE_CHAT_SOCKET"), "tmp/sockets/chat.sock"),
	}
	// Exactly as ActiveModel::Type::Boolean has it, for which "False" is true: Rails
	// must not show bots that this doesn't run.
	switch env("WATERHOLE_CHAT_BOTS") {
	case "", "0", "f", "F", "false", "FALSE", "off", "OFF":
		return c, nil
	}
	c.enabled = true

	host := env("WATERHOLE_HOST")
	if host == "" {
		return c, errors.New("WATERHOLE_HOST is missing")
	}
	if c.local {
		c.url = "http://" + host
		c.newsURL = c.url
	} else {
		c.url = "https://" + host
		c.newsURL = "http://web"
	}
	c.newsURL = cmp.Or(env("WATERHOLE_CHAT_RAILS_URL"), c.newsURL) + "/internal/chat/news"

	var err error
	if c.keys, err = store.NewKeys(env("WATERHOLE_CHAT_KEY")); err != nil {
		return c, err
	}
	c.database, err = databaseConfig(env, c.local)
	return c, err
}

// databaseConfig mirrors config/database.yml.
func databaseConfig(env func(string) string, local bool) (pq.Config, error) {
	// Fills in the PG* variables, which is all that development has.
	config, err := pq.NewConfig("")
	if err != nil {
		return config, err
	}
	if env("PGSSLMODE") == "" {
		// What libpq, and with it Rails, does.
		config.SSLMode = pq.SSLModePrefer
	}
	config.ApplicationName = "waterhole-chat"
	if local {
		config.Database = cmp.Or(env("CHAT_DB_NAME"), "waterhole_"+env("RAILS_ENV")+"_chat")
		return config, nil
	}
	setting := func(name, fallback string) string {
		return cmp.Or(env("CHAT_DB_"+name), env("DB_"+name), fallback)
	}
	config.Host = setting("HOST", "localhost")
	config.User = setting("USER", "waterhole")
	config.Password = setting("PASS", "")
	config.Database = cmp.Or(env("CHAT_DB_NAME"), cmp.Or(env("DB_NAME"), "waterhole_production")+"_chat")
	port, err := strconv.ParseUint(setting("PORT", "5432"), 10, 16)
	if err != nil {
		return config, fmt.Errorf("DB_PORT: %w", err)
	}
	config.Port = uint16(port)
	return config, nil
}

func environment(name string) string { return os.Getenv(name) }
