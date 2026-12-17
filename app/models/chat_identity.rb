# A moderator's account on the chat service of one bot, so that what they decide
# there is decided as them, with their own Mastodon token.
#
# Linked by posting a one-time code in the bot's room. That direction matters:
# the code comes from a signed-in Waterhole session and the message from the
# chat account, so it takes both. A link to click in the chat would let someone
# else's account be slipped to a moderator who clicks without reading.
class ChatIdentity < ApplicationRecord
  CODE_TTL = 10.minutes
  # Crockford's base32: no I, L, O or U to misread.
  CODE_ALPHABET = [ *"0".."9", *"A".."Z" ].join.delete("ILOU").chars.freeze
  CODE_LENGTH = 8

  belongs_to :chat_bot
  belongs_to :moderator

  scope :linked, -> { where.not(external_id: nil) }
  scope :awaiting_code, -> { where(link_code_expires_at: Time.current..) }

  # The page waiting for the code to be used shows the result by itself.
  after_update_commit -> { broadcast_refresh_later_to moderator, :chat_identities },
    if: -> { saved_change_to_link_code_digest? && link_code_digest.nil? }

  def linked? = external_id.present?

  # Returns the code, which is stored nowhere. It starts with the bot's id, so
  # that where several bots share a room only the one it is meant for answers.
  # An existing link holds until the code is used.
  def issue_code!(valid_for: CODE_TTL)
    secret = Array.new(CODE_LENGTH) { CODE_ALPHABET[SecureRandom.random_number(CODE_ALPHABET.size)] }.join
    update!(link_code_digest: self.class.digest(secret), link_code_expires_at: valid_for.from_now)
    "#{chat_bot_id}-#{secret}"
  end

  # The identity whose code this is, if it can still be used.
  def self.awaiting(bot, secret) = bot.identities.awaiting_code.find_by(link_code_digest: digest(secret))

  # The moderator's identity if `secret` is a code waiting on this bot.
  def self.redeem(bot, secret, external_id:)
    awaiting(bot, secret)&.tap { it.redeem!(external_id) }
  end

  # The chat account moves here from whichever moderator had it: whoever posted
  # the code controls that account.
  def redeem!(external_id)
    transaction do
      chat_bot.identities.where(external_id:).where.not(id:).delete_all
      update!(external_id:, link_code_digest: nil, link_code_expires_at: nil)
    end
  end

  def self.digest(secret)
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("chat_link_code"), secret.to_s.upcase)
  end
end
