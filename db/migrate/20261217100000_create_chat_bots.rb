class CreateChatBots < ActiveRecord::Migration[8.1]
  def change
    create_table :chat_accounts do |t|
      # Null for the one the operator shares with every instance.
      t.references :instance, foreign_key: true
      t.string :provider, null: false
      # The chat process's id for it. Everything needed to use the account is there.
      t.bigint :remote_id, null: false, index: { unique: true }
      t.string :name, null: false
      t.string :server, null: false
      t.datetime :signed_out_at
      # How far the codes for connecting rooms have been read.
      t.bigint :cursor, null: false, default: 0
      t.timestamps
      t.index :provider, unique: true, where: "instance_id IS NULL", name: "index_chat_accounts_shared"
    end

    create_table :chat_bots do |t|
      t.references :instance, null: false, foreign_key: true
      t.references :chat_account, null: false, foreign_key: true
      t.string :name, null: false
      t.boolean :enabled, null: false, default: true
      # Where it posts: the chat process's id for this account in this room. Null
      # until the owner has connected one, then fixed (see ChatBot).
      t.bigint :channel_id, index: { unique: true }
      t.string :room
      t.string :room_name
      # What cards show beyond the minimum.
      t.string :card_fields, null: false, array: true, default: []
      # How far it has read the room.
      t.text :cursor
      # What came of the messages read since `cursor`, by their id: the answer
      # still to be sent, or null when there is nothing left to do.
      t.jsonb :answers, null: false, default: {}
      # Requests waiting since before this are not posted.
      t.datetime :announce_from, null: false
      t.datetime :checked_at
      t.string :last_error
      t.datetime :last_error_at
      # Set when only the owner can get it going again.
      t.datetime :halted_at
      t.integer :consecutive_failures, null: false, default: 0
      t.datetime :next_run_at
      t.timestamps
    end

    create_table :chat_cards do |t|
      t.references :chat_bot, null: false, foreign_key: true, index: false
      # Null once the request is purged, which is when its messages have to go.
      t.references :registration_request, foreign_key: { on_delete: :nullify }
      # Every message that says something about the applicant, the card first.
      t.string :message_ids, null: false, array: true, default: []
      t.string :state, null: false, default: "posting"
      # Someone was told in the room that Mastodon will hear of their decision
      # later, and has yet to hear what came of it.
      t.boolean :queued, null: false, default: false
      t.timestamps
      t.index %i[chat_bot_id registration_request_id], unique: true
      t.check_constraint "state IN ('posting', 'open', 'closed', 'summarised')", name: "chat_cards_state_check"
    end

    create_table :chat_identities do |t|
      t.references :chat_bot, null: false, foreign_key: true, index: false
      t.references :moderator, null: false, foreign_key: true
      # Null until the moderator has posted the code.
      t.string :external_id
      t.string :link_code_digest
      t.datetime :link_code_expires_at
      t.timestamps
      t.index %i[chat_bot_id moderator_id], unique: true
      t.index %i[chat_bot_id external_id], unique: true
    end
  end
end
