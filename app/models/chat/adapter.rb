module Chat
  # What a bot needs from its chat service. Methods raise Chat::Refused (or
  # Chat::SignedOut), Chat::Unavailable (or Chat::Unprocessable) or
  # Chat::RateLimited, and nothing else that is the service's doing.
  #
  # Every message goes out under a `key`: sending the same key twice must not
  # post twice, which is what makes an interrupted run safe to repeat.
  class Adapter
    def initialize(bot) = @bot = bot

    # Checks that the bot can work, and that the room is one to post in.
    def verify! = raise(NotImplementedError)

    # [interactions since cursor, new cursor]. A nil cursor means from now on.
    def poll(cursor) = raise(NotImplementedError)

    # Each returns the id of the message it sent.
    def post(card, key:) = raise(NotImplementedError)
    def announce(text, url: nil, key:) = raise(NotImplementedError)
    # Replaces the card with one line, and the link.
    def close(message_id, text, url:, key:) = raise(NotImplementedError)
    # Answers the person behind an interaction. card_id: the card it is about, if
    # any, so that services with threads can keep it there.
    def reply(interaction, text, key:, card_id: nil) = raise(NotImplementedError)

    # Deletes a message. One that is already gone is fine.
    def remove(message_id, key:) = raise(NotImplementedError)

    private

    attr_reader :bot
  end
end
