# A moderator's approve/reject, plus the state of pushing it back to Mastodon.
#
# Kept apart from RegistrationRequest because a decision is an event with sync
# state -- it can fail, be retried, and conflict with Mastodon -- while the
# request row stays a clean projection of Mastodon's state.
class Decision < ApplicationRecord
  ACTIONS = %w[approve reject].freeze
  STATES  = %w[held pending succeeded failed conflict].freeze

  # How long a decision made in the web UI can be undone before it goes to
  # Mastodon, where it can't be. The chat waits as long (chat/hub/buttons.go).
  UNDO_FOR = 10.seconds

  # PushDecisionJob succeeds or gives up long before that. What is pending for
  # longer was cut off, by a restart for example, and nobody is at it any more.
  ON_ITS_WAY_FOR = 1.day

  belongs_to :registration_request
  belongs_to :moderator

  # `action` collides with nothing on the model, but `enum :action` would define
  # Decision.approve as a scope; keep the explicit prefix for clarity.
  enum :action, ACTIONS.index_by(&:itself), prefix: :action, validate: true
  enum :state, STATES.index_by(&:itself), prefix: :state, validate: true

  # One live decision per request -- also the double-submit guard.
  validates :registration_request_id, uniqueness: true

  # Decided, and Mastodon has yet to hear of it.
  scope :on_its_way, -> { where(state: %w[held pending], updated_at: ON_ITS_WAY_FOR.ago..) }
  def on_its_way? = (state_held? || state_pending?) && updated_at.after?(ON_ITS_WAY_FOR.ago)

  def approve? = action_approve?

  # Its time to go to Mastodon has long come, so the jobs are not keeping up.
  def overdue? = state_held? && due_at.before?(1.minute.ago)

  # Undoing and sending race for the same row, and exactly one of them wins.
  def undo! = self.class.state_held.where(id:).delete_all == 1

  def release!
    released = self.class.state_held.where(id:, due_at: ..Time.current)
      .update_all(state: "pending", updated_at: Time.current) == 1
    reload if released
    released
  end

  # The request itself does not change while a decision is held, undone or has
  # failed, so nothing else tells the pages that show it.
  def broadcast_change
    registration_request.broadcast_refresh_later_to [ registration_request.instance, :registration_requests ]
    registration_request.broadcast_refresh_later
  end

  # For whoever decided, on whatever page they are by now.
  def broadcast_undo_tray
    Turbo::StreamsChannel.broadcast_replace_to moderator, :decisions,
      target: "undo_tray", partial: "shared/undo_tray", locals: { moderator: }
  end

  def report_problem(message)
    Turbo::StreamsChannel.broadcast_append_to moderator, :decisions,
      target: "decision_problems", partial: "shared/decision_problem", locals: { message:, registration_request: }
  end

  def resolved_status
    action_approve? ? "approved" : "rejected"
  end
end
