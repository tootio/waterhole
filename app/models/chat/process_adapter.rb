module Chat
  # Through the chat process, which knows how each service does things.
  class ProcessAdapter < Adapter
    REACTIONS = { "✅" => "approve", "👍" => "approve", "❌" => "reject", "👎" => "reject" }.freeze

    # Line and paragraph tricks: text direction overrides and control characters.
    UNWANTED = /[[:cntrl:]&&[^\n]]|[‪-‮⁦-⁩]/

    EMAIL = /\A[^\s@\/]+@[^\s@\/]+\z/

    def verify!
      room = process.channel(channel)
      bot.update_columns(room_name: ChatBot.room_name_from(room)) if room["name"] != bot.room_name
    end

    # The cursor is the number the chat process gave the last event we know.
    def poll(cursor)
      events, last = process.channel_events(channel, after: cursor)
      [ events.filter_map { interaction(it) }, last.to_s ]
    end

    def post(card, key:)
      process.send_message(channel, key:, card: { title: card.title, url: card.url, notes: card.notes,
        rows: card.rows.map { |name, value| [ name, tame(value) ] } })
    end

    def announce(text, key:, url: nil) = process.send_message(channel, key:, text:, url: url.to_s)
    def close(message_id, text, url:, key:) = process.edit_message(channel, message_id, text, url:, key:)

    def reply(interaction, text, key:, card_id: nil)
      process.send_message(channel, key:, text:, reply_to: { event: interaction.id, sender: interaction.sender, thread: card_id.to_s })
    end

    def remove(message_id, key:) = process.remove_message(channel, message_id, key:)

    private

    def interaction(event)
      id, sender, target = event.values_at("id", "sender", "target")
      case event["kind"]
      when "reaction"
        action = REACTIONS[event["text"]]
        Interaction.new(id:, sender:, action:, target:) if action
      when "unclear"
        Interaction.new(id:, sender:, action: "unclear", target:)
      else
        Interaction.from_text(event["text"], id:, sender:, target: target.presence)
      end
    end

    # Applicants write these. Links stay readable but dead: a chat service may
    # fetch a preview of them, and a moderator might click. Clients also find
    # those without a scheme, by their domain.
    def tame(text)
      text.gsub(UNWANTED, "").gsub("://", "[:]//").gsub(/\S+/) { |word| word.match?(EMAIL) ? word : word.gsub(/\.(?=\p{L}{2})/, "[.]") }
    end

    def channel = bot.channel_id || raise(Refused, "This bot has no room yet.")
    def process = ChatProcess.new
  end
end
