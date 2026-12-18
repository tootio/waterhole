# Posts an instance's registrations to a chat room, and takes its moderators'
# decisions there. Set up by the instance's owner (Moderator#instance_owner?).
#
# What it does is in Chat::Run. Its account may be shared with other bots, also
# those of other instances (ChatAccount).
#
# The room and the account are fixed once connected (Chat::ConnectRooms).
# Moderators link their chat accounts to THIS bot (ChatIdentity), trusting whoever
# runs that service to say truthfully who wrote a message; moving the bot to
# another would carry that trust to someone nobody agreed to.
class ChatBot < ApplicationRecord
  MAX_PER_INSTANCE = 3

  # What the owner can add to the cards. Everything here is an applicant's
  # personal data leaving Waterhole, so none of it is on to begin with.
  CARD_FIELDS = %w[reason email ip].freeze

  # How long a failing bot waits before trying again, at most.
  MAX_BACKOFF = 10.minutes

  # A round may be adding a card this moment, and a bot with cards can't go.
  before_destroy -> { lock! }
  # Nobody else needs it, and the chat process signs it out once it is gone here.
  after_destroy -> { chat_account.destroy! if chat_account.instance_id && chat_account.chat_bots.where.not(id:).none? },
    unless: :destroyed_by_association

  belongs_to :instance
  belongs_to :chat_account
  has_many :cards, class_name: "ChatCard", dependent: :delete_all
  has_many :identities, class_name: "ChatIdentity", dependent: :delete_all

  normalizes :name, with: -> { it.gsub(/[[:cntrl:]]/, "").strip }

  validates :name, presence: true, length: { maximum: 100 }
  validate :card_fields_known
  validate :account_usable, on: :create
  validate :within_limit, on: :create
  validate :still_the_same_room, on: :update

  before_validation -> { self.announce_from ||= Time.current }, on: :create

  # Someone has to answer for the bot: the owner the record names, while they are
  # a moderator here. One who was dismissed may well still be in that room.
  scope :active, -> {
    working.where(enabled: true, halted_at: nil, instance_id: Moderator.owners.select(:instance_id))
      .joins(:instance).merge(Instance.syncable)
  }
  # Has a room, and an account to speak with.
  scope :working, -> { where.not(channel_id: nil).where(chat_account_id: ChatAccount.signed_in.select(:id)) }
  scope :unconnected, -> { where(channel_id: nil) }
  # Whatever keeps a bot from its other work -- a pause, a room that became
  # public, an instance without access -- it still takes down what it said about
  # a purged applicant.
  scope :with_removals, -> { working.where(id: ChatCard.orphaned.select(:chat_bot_id)) }
  scope :due, -> { where(next_run_at: nil).or(where(next_run_at: ..Time.current)) }

  # As it goes into a page and a short column: whoever is in the room named it.
  def self.room_name_from(room) = room["name"].to_s.gsub(/[[:cntrl:]]/, "").strip.truncate(100)

  def active?
    connected? && enabled? && halted_at.nil? && !chat_account.signed_out? && instance.admitted? && instance.owner.present?
  end

  def connected? = channel_id.present?

  def halted? = halted_at.present?

  def adapter = Chat::ProcessAdapter.new(self)

  # channel: what the chat process says about the room. The identity is of the
  # owner, who posted the code.
  def connect!(channel, identity, external_id:)
    transaction do
      start_afresh
      # All that was said since, not from now on: there may be a code in there
      # already, to link an account.
      update!(channel_id: channel["id"], room: channel["room"], room_name: self.class.room_name_from(channel), cursor: "0")
      identity.redeem!(external_id)
    end
  end

  def shows?(field) = card_fields.include?(field)

  # Only the owner can fix this one: a room it may not be in, for example.
  def halt!(message)
    # They may have, while this round was still going.
    return if self.class.where(id:).pick(:halted_at) != halted_at

    # The wait is for removals, the one thing it still tries.
    update_columns(**trouble(message), halted_at: halted_at || Time.current, next_run_at: 1.hour.from_now, updated_at: Time.current)
  end

  def back_off!(message, at_most: MAX_BACKOFF)
    failures = consecutive_failures + 1
    wait = [ (10 * 2**[ failures, 10 ].min).seconds, at_most ].min
    update_columns(**trouble(message), consecutive_failures: failures, next_run_at: Time.current + wait, updated_at: Time.current)
  end

  # Being asked to slow down is everyday business, not a failure: Synapse allows
  # an account one message every five seconds unless told otherwise.
  def slow_down!(retry_after)
    update_columns(next_run_at: (retry_after || 30.seconds).from_now)
  end

  # Everyone's jobs share a few threads (config/queue.yml). A service that is slow
  # without ever failing gets its turn less often, or a few of those would keep
  # the rest from being synced.
  def rest!(took)
    earliest = (4 * took).seconds.from_now
    return if took < 5 || next_run_at&.after?(earliest)

    update_columns(next_run_at: earliest)
  end

  def recovered!
    return if consecutive_failures.zero? && last_error.nil? && next_run_at.nil?

    update_columns(**trouble(nil), consecutive_failures: 0, next_run_at: nil, updated_at: Time.current)
  end

  # Starts from now after a pause or a halt: reactions and registrations from
  # in between are old news, and a forgotten reaction must not decide weeks later.
  def start_afresh
    assign_attributes(cursor: nil, answers: {}, announce_from: Time.current, halted_at: nil, checked_at: nil,
      consecutive_failures: 0, next_run_at: nil, last_error: nil, last_error_at: nil)
  end

  private

  # What stopped a bot stays on its page, however its removals go.
  def trouble(message)
    halted? ? {} : { last_error: message&.truncate(250), last_error_at: (Time.current if message) }
  end

  def card_fields_known
    errors.add(:card_fields, "are not known") if (card_fields - CARD_FIELDS).any?
  end

  def within_limit
    return if instance.nil? || instance.chat_bots.where.not(id:).count < MAX_PER_INSTANCE

    errors.add(:base, "An instance can have at most #{MAX_PER_INSTANCE} chat bots")
  end

  def account_usable
    errors.add(:base, "This account is not yours to use") if chat_account && !(chat_account.shared? || chat_account.instance_id == instance_id)
  end

  def still_the_same_room
    return unless chat_account_id_changed? || (channel_id_was.present? && (channel_id_changed? || room_changed?))

    errors.add(:base, "A bot cannot move: remove it and add a new one")
  end
end
