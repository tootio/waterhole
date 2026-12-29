# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_29_120000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "chat_accounts", force: :cascade do |t|
    t.bigint "instance_id"
    t.string "provider", null: false
    t.uuid "remote_id", null: false
    t.string "name", null: false
    t.string "server", null: false
    t.datetime "signed_out_at"
    t.bigint "cursor", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["instance_id"], name: "index_chat_accounts_on_instance_id"
    t.index ["provider"], name: "index_chat_accounts_shared", unique: true, where: "(instance_id IS NULL)"
    t.index ["remote_id"], name: "index_chat_accounts_on_remote_id", unique: true
  end

  create_table "chat_bots", force: :cascade do |t|
    t.bigint "instance_id", null: false
    t.bigint "chat_account_id", null: false
    t.string "name", null: false
    t.boolean "enabled", default: true, null: false
    t.uuid "channel_id"
    t.string "room"
    t.string "room_name"
    t.string "card_fields", default: [], null: false, array: true
    t.text "cursor"
    t.jsonb "answers", default: {}, null: false
    t.datetime "announce_from", null: false
    t.datetime "checked_at"
    t.string "last_error"
    t.datetime "last_error_at"
    t.datetime "halted_at"
    t.integer "consecutive_failures", default: 0, null: false
    t.datetime "next_run_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["channel_id"], name: "index_chat_bots_on_channel_id", unique: true
    t.index ["chat_account_id"], name: "index_chat_bots_on_chat_account_id"
    t.index ["instance_id"], name: "index_chat_bots_on_instance_id"
  end

  create_table "chat_cards", force: :cascade do |t|
    t.bigint "chat_bot_id", null: false
    t.bigint "registration_request_id"
    t.string "message_ids", default: [], null: false, array: true
    t.string "state", default: "posting", null: false
    t.boolean "queued", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_bot_id", "registration_request_id"], name: "index_chat_cards_on_chat_bot_id_and_registration_request_id", unique: true
    t.index ["registration_request_id"], name: "index_chat_cards_on_registration_request_id"
    t.check_constraint "state::text = ANY (ARRAY['posting'::character varying, 'open'::character varying, 'closed'::character varying, 'summarised'::character varying]::text[])", name: "chat_cards_state_check"
  end

  create_table "chat_identities", force: :cascade do |t|
    t.bigint "chat_bot_id", null: false
    t.bigint "moderator_id", null: false
    t.string "external_id"
    t.string "link_code_digest"
    t.datetime "link_code_expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["chat_bot_id", "external_id"], name: "index_chat_identities_on_chat_bot_id_and_external_id", unique: true
    t.index ["chat_bot_id", "moderator_id"], name: "index_chat_identities_on_chat_bot_id_and_moderator_id", unique: true
    t.index ["moderator_id"], name: "index_chat_identities_on_moderator_id"
  end

  create_table "decisions", force: :cascade do |t|
    t.string "action", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", null: false
    t.text "error_message"
    t.bigint "moderator_id", null: false
    t.datetime "performed_at"
    t.bigint "registration_request_id", null: false
    t.jsonb "response", default: {}, null: false
    t.string "state", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.datetime "due_at"
    t.index ["moderator_id"], name: "index_decisions_on_moderator_id"
    t.index ["registration_request_id"], name: "index_decisions_on_registration_request_id"
    t.index ["registration_request_id"], name: "index_decisions_on_registration_request_unique", unique: true
    t.check_constraint "action::text = ANY (ARRAY['approve'::text, 'reject'::text])", name: "decisions_action_check"
    t.check_constraint "state::text = ANY (ARRAY['held'::text, 'pending'::text, 'succeeded'::text, 'failed'::text, 'conflict'::text])", name: "decisions_state_check"
  end

  create_table "domain_policies", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "domain", null: false
    t.boolean "include_subdomains", default: false, null: false
    t.string "kind", null: false
    t.text "reason"
    t.string "source", default: "manual", null: false
    t.datetime "updated_at", null: false
    t.index ["domain"], name: "index_domain_policies_on_domain", unique: true
    t.index ["kind"], name: "index_domain_policies_on_kind"
    t.check_constraint "kind::text = ANY (ARRAY['allowed'::text, 'blocked'::text])", name: "domain_policies_kind_check"
    t.check_constraint "source::text = ANY (ARRAY['manual'::text, 'iftas_dni'::text])", name: "domain_policies_source_check"
  end

  create_table "email_templates", force: :cascade do |t|
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.boolean "enabled", default: true, null: false
    t.bigint "instance_id", null: false
    t.string "name", null: false
    t.string "subject"
    t.datetime "updated_at", null: false
    t.index ["instance_id", "name"], name: "index_email_templates_on_instance_id_and_name", unique: true
  end

  create_table "flags", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.jsonb "details", default: {}, null: false
    t.bigint "registration_request_id", null: false
    t.string "rule", null: false
    t.integer "severity", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["registration_request_id", "rule"], name: "index_flags_on_registration_request_and_rule", unique: true
    t.index ["registration_request_id"], name: "index_flags_on_registration_request_id"
    t.index ["rule"], name: "index_flags_on_rule"
  end

  create_table "instances", force: :cascade do |t|
    t.string "accepted_terms_digest"
    t.datetime "access_ended_at"
    t.datetime "actor_key_pinned_at"
    t.datetime "actor_key_proven_at"
    t.text "actor_public_key"
    t.string "client_id"
    t.text "client_secret"
    t.integer "consecutive_verification_failures", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "domain", null: false
    t.text "last_sync_error"
    t.datetime "last_sync_error_at"
    t.datetime "last_synced_at"
    t.string "mastodon_version"
    t.jsonb "oauth_metadata", default: {}, null: false
    t.string "redirect_uri"
    t.string "scopes"
    t.boolean "signals_approved", default: false, null: false
    t.boolean "signals_opted_in", default: false, null: false
    t.string "status", default: "unverified", null: false
    t.bigint "sync_moderator_id"
    t.datetime "terms_grace_until"
    t.datetime "terms_stale_since"
    t.string "title"
    t.datetime "updated_at", null: false
    t.datetime "verification_checked_at"
    t.string "verification_detail"
    t.datetime "verified_at"
    t.string "owner_username"
    t.index ["domain"], name: "index_instances_on_domain", unique: true
    t.index ["status"], name: "index_instances_on_status"
    t.index ["sync_moderator_id"], name: "index_instances_on_sync_moderator_id"
    t.check_constraint "status::text = ANY (ARRAY['unverified'::text, 'verified'::text, 'terms_outdated'::text, 'revoked'::text, 'blocked'::text])", name: "instances_status_check"
  end

  create_table "keyword_rules", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "description"
    t.boolean "enabled", default: true, null: false
    t.string "fields", default: ["invite_request", "bio", "display_name", "username"], null: false, array: true
    t.bigint "instance_id", null: false
    t.string "match_type", default: "word", null: false
    t.string "pattern", null: false
    t.integer "severity", default: 1, null: false
    t.datetime "updated_at", null: false
    t.index ["enabled"], name: "index_keyword_rules_on_enabled"
    t.index ["instance_id"], name: "index_keyword_rules_on_instance_id"
    t.check_constraint "match_type::text = ANY (ARRAY['substring'::text, 'word'::text, 'regex'::text])", name: "keyword_rules_match_type_check"
  end

  create_table "moderator_avatars", force: :cascade do |t|
    t.string "content_type", null: false
    t.datetime "created_at", null: false
    t.binary "image", null: false
    t.bigint "moderator_id", null: false
    t.string "source_url", null: false
    t.datetime "updated_at", null: false
    t.index ["moderator_id"], name: "index_moderator_avatars_on_moderator_id", unique: true
  end

  create_table "moderators", force: :cascade do |t|
    t.text "access_token"
    t.string "avatar_url"
    t.datetime "consented_at"
    t.string "consented_privacy_digest"
    t.datetime "created_at", null: false
    t.string "display_name"
    t.bigint "instance_id", null: false
    t.datetime "last_authenticated_at"
    t.string "mastodon_account_id", null: false
    t.string "profile_url"
    t.string "role_name"
    t.datetime "token_invalidated_at"
    t.string "token_scopes"
    t.datetime "updated_at", null: false
    t.string "username", null: false
    t.index ["instance_id", "mastodon_account_id"], name: "index_moderators_on_instance_id_and_mastodon_account_id", unique: true
    t.index ["instance_id"], name: "index_moderators_on_instance_id"
  end

  create_table "notes", force: :cascade do |t|
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "edited_at"
    t.bigint "moderator_id", null: false
    t.bigint "parent_id"
    t.bigint "registration_request_id", null: false
    t.datetime "updated_at", null: false
    t.index ["moderator_id"], name: "index_notes_on_moderator_id"
    t.index ["parent_id"], name: "index_notes_on_parent_id"
    t.index ["registration_request_id", "created_at"], name: "index_notes_on_registration_request_id_and_created_at"
    t.index ["registration_request_id"], name: "index_notes_on_registration_request_id"
  end

  create_table "purged_registration_stats", force: :cascade do |t|
    t.integer "approved", default: 0, null: false
    t.integer "approved_elsewhere", default: 0, null: false
    t.integer "expired", default: 0, null: false
    t.integer "flagged", default: 0, null: false
    t.datetime "hour", null: false
    t.bigint "instance_id", null: false
    t.integer "pending", default: 0, null: false
    t.integer "rejected", default: 0, null: false
    t.integer "rejected_elsewhere", default: 0, null: false
    t.integer "signalled", default: 0, null: false
    t.integer "signups", default: 0, null: false
    t.index ["instance_id", "hour"], name: "index_purged_registration_stats_on_instance_id_and_hour", unique: true
  end

  create_table "purged_registrations", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "instance_id", null: false
    t.string "mastodon_account_id", null: false
    t.index ["instance_id", "mastodon_account_id"], name: "index_purged_registrations_on_instance_and_account", unique: true
  end

  create_table "push_preferences", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "daily_at", default: 420, null: false
    t.datetime "daily_held_until"
    t.integer "forgotten_after_days"
    t.datetime "forgotten_checked_at", null: false
    t.string "forgotten_scope", default: "awaiting", null: false
    t.datetime "forgotten_through"
    t.bigint "moderator_id", null: false
    t.datetime "new_checked_at", null: false
    t.string "new_frequency", default: "hourly", null: false
    t.string "new_scope", default: "awaiting", null: false
    t.string "time_zone", default: "UTC", null: false
    t.datetime "updated_at", null: false
    t.integer "notify_from"
    t.integer "notify_until"
    t.index ["moderator_id"], name: "index_push_preferences_on_moderator_id", unique: true
  end

  create_table "push_subscriptions", force: :cascade do |t|
    t.string "auth", null: false
    t.datetime "created_at", null: false
    t.string "endpoint", null: false
    t.bigint "moderator_id", null: false
    t.string "p256dh", null: false
    t.datetime "updated_at", null: false
    t.index ["moderator_id", "endpoint"], name: "index_push_subscriptions_on_moderator_id_and_endpoint", unique: true
  end

  create_table "registration_requests", force: :cascade do |t|
    t.string "account_url"
    t.boolean "approved", default: false, null: false
    t.string "avatar_url"
    t.datetime "awaiting_since"
    t.text "bio"
    t.string "canonical_email_hash"
    t.datetime "claimed_at"
    t.bigint "claimed_by_id"
    t.boolean "confirmed", default: false, null: false
    t.datetime "created_at", null: false
    t.string "created_by_application_id"
    t.string "display_name"
    t.string "email"
    t.string "email_domain"
    t.string "email_mx_addresses", array: true
    t.datetime "email_mx_checked_at"
    t.string "email_mx_hosts", array: true
    t.integer "flags_count", default: 0, null: false
    t.bigint "instance_id", null: false
    t.bigint "invite_fingerprint"
    t.text "invite_request"
    t.inet "ip"
    t.integer "ip_asn"
    t.string "ip_asn_org"
    t.string "ip_country"
    t.datetime "ip_enriched_at"
    t.virtual "ip_group", type: :inet, as: "\nCASE\n    WHEN (ip IS NULL) THEN NULL::inet\n    WHEN (family(ip) = 6) THEN (network(set_masklen(ip, 64)))::inet\n    ELSE ip\nEND", stored: true
    t.string "ip_relay"
    t.datetime "last_seen_in_queue_at"
    t.string "locale"
    t.string "mastodon_account_id", null: false
    t.integer "max_flag_severity", default: 0, null: false
    t.integer "notes_count", default: 0, null: false
    t.datetime "pending_since"
    t.jsonb "raw", default: {}, null: false
    t.datetime "resolved_at"
    t.datetime "signed_up_at", null: false
    t.string "signup_shape"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.string "username", null: false
    t.boolean "disabled", default: false, null: false
    t.datetime "confirmation_requested_at"
    t.index ["canonical_email_hash"], name: "index_registration_requests_on_canonical_email_hash"
    t.index ["claimed_by_id"], name: "index_registration_requests_on_claimed_by_id"
    t.index ["email_domain"], name: "index_registration_requests_on_email_domain"
    t.index ["instance_id", "ip_asn"], name: "index_registration_requests_on_instance_id_and_ip_asn"
    t.index ["instance_id", "mastodon_account_id"], name: "index_registration_requests_on_instance_and_account", unique: true
    t.index ["instance_id", "status", "signed_up_at"], name: "index_registration_requests_on_instance_status_signed_up"
    t.index ["instance_id"], name: "index_registration_requests_on_instance_id"
    t.index ["ip"], name: "index_registration_requests_on_ip"
    t.index ["ip_group"], name: "index_registration_requests_on_ip_group"
    t.index ["signup_shape", "signed_up_at"], name: "index_registration_requests_on_signup_shape_and_signed_up_at"
    t.check_constraint "ip_relay::text = ANY (ARRAY['private_relay'::text, 'tor'::text])", name: "registration_requests_ip_relay_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::text, 'approved'::text, 'rejected'::text, 'approved_elsewhere'::text, 'rejected_elsewhere'::text, 'expired'::text])", name: "registration_requests_status_check"
  end

  create_table "registration_stats", force: :cascade do |t|
    t.integer "approved", default: 0, null: false
    t.integer "approved_elsewhere", default: 0, null: false
    t.datetime "created_at", null: false
    t.integer "expired", default: 0, null: false
    t.integer "flagged", default: 0, null: false
    t.datetime "hour", null: false
    t.bigint "instance_id", null: false
    t.integer "pending", default: 0, null: false
    t.integer "rejected", default: 0, null: false
    t.integer "rejected_elsewhere", default: 0, null: false
    t.integer "signalled", default: 0, null: false
    t.integer "signups", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["instance_id", "hour"], name: "index_registration_stats_on_instance_id_and_hour", unique: true
  end

  create_table "sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "ip_address"
    t.datetime "last_active_at", null: false
    t.bigint "moderator_id", null: false
    t.datetime "updated_at", null: false
    t.string "user_agent"
    t.index ["moderator_id"], name: "index_sessions_on_moderator_id"
  end

  create_table "sync_runs", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "error_message"
    t.datetime "finished_at"
    t.bigint "instance_id", null: false
    t.integer "pages_fetched", default: 0, null: false
    t.integer "records_created", default: 0, null: false
    t.integer "records_resolved", default: 0, null: false
    t.integer "records_seen", default: 0, null: false
    t.integer "records_updated", default: 0, null: false
    t.datetime "started_at", null: false
    t.string "status", default: "running", null: false
    t.datetime "updated_at", null: false
    t.index ["instance_id", "started_at"], name: "index_sync_runs_on_instance_id_and_started_at"
    t.index ["instance_id"], name: "index_sync_runs_on_instance_id"
    t.check_constraint "status::text = ANY (ARRAY['running'::text, 'succeeded'::text, 'failed'::text])", name: "sync_runs_status_check"
  end

  create_table "votes", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "moderator_id", null: false
    t.bigint "registration_request_id", null: false
    t.datetime "updated_at", null: false
    t.string "vote", null: false
    t.index ["moderator_id"], name: "index_votes_on_moderator_id"
    t.index ["registration_request_id", "moderator_id"], name: "index_votes_on_registration_request_id_and_moderator_id", unique: true
    t.check_constraint "vote::text = ANY (ARRAY['approve'::text, 'reject'::text])", name: "votes_vote_check"
  end

  add_foreign_key "chat_accounts", "instances"
  add_foreign_key "chat_bots", "chat_accounts"
  add_foreign_key "chat_bots", "instances"
  add_foreign_key "chat_cards", "chat_bots"
  add_foreign_key "chat_cards", "registration_requests", on_delete: :nullify
  add_foreign_key "chat_identities", "chat_bots"
  add_foreign_key "chat_identities", "moderators"
  add_foreign_key "decisions", "moderators"
  add_foreign_key "decisions", "registration_requests"
  add_foreign_key "email_templates", "instances"
  add_foreign_key "flags", "registration_requests"
  add_foreign_key "instances", "moderators", column: "sync_moderator_id"
  add_foreign_key "keyword_rules", "instances"
  add_foreign_key "moderator_avatars", "moderators"
  add_foreign_key "moderators", "instances"
  add_foreign_key "notes", "moderators"
  add_foreign_key "notes", "notes", column: "parent_id"
  add_foreign_key "notes", "registration_requests"
  add_foreign_key "purged_registration_stats", "instances"
  add_foreign_key "purged_registrations", "instances"
  add_foreign_key "push_preferences", "moderators"
  add_foreign_key "push_subscriptions", "moderators"
  add_foreign_key "registration_requests", "instances"
  add_foreign_key "registration_requests", "moderators", column: "claimed_by_id"
  add_foreign_key "registration_stats", "instances"
  add_foreign_key "sessions", "moderators"
  add_foreign_key "sync_runs", "instances"
  add_foreign_key "votes", "moderators"
  add_foreign_key "votes", "registration_requests"
end
