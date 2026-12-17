# What one bot has said about one request. The row comes before the message, so
# a run that dies in between knows to finish the job rather than start another.
class ChatCard < ApplicationRecord
  STATES = %w[posting open closed summarised].freeze

  belongs_to :chat_bot
  belongs_to :registration_request, optional: true

  # summarised: never posted on its own, only counted (see Chat::Run).
  enum :state, STATES.index_by(&:itself), prefix: :state, validate: true

  scope :orphaned, -> { where(registration_request_id: nil) }
  # The card itself only: a ❌ on one of our replies may just mean "seen".
  scope :posted_as, ->(message_id) { where("message_ids[1] = ?", message_id) }

  def remember_message(id, **attributes)
    update!(message_ids: message_ids | [ id ], **attributes)
  end
end
