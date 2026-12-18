# An account on a chat service that bots post with. Signing it in, its tokens and
# its encryption keys are the chat process's business (ChatProcess); this only
# knows which one it is.
#
# Either an instance's own, signed in by its owner, or the one the operator shares
# with all of them (bin/rails waterhole:chat:login).
class ChatAccount < ApplicationRecord
  # The operator hears of it as an error, since nobody else can do anything.
  SharedSignedOut = Class.new(StandardError)

  belongs_to :instance, optional: true
  has_many :chat_bots, dependent: :destroy

  validates :provider, inclusion: { in: ->(_) { Chat::PROVIDERS.keys } }
  validates :name, :server, :remote_id, presence: true

  scope :shared, -> { where(instance_id: nil) }
  scope :signed_in, -> { where(signed_out_at: nil) }
  scope :usable_by, ->(instance) { shared.or(where(instance:)) }
  # Signed in by an owner who then didn't go on.
  scope :abandoned, -> { where.not(instance_id: nil).where(updated_at: ..1.day.ago).where.missing(:chat_bots) }
  # Someone has a code to post, or may have just signed it in again.
  scope :needing_attention, -> {
    where.not(signed_out_at: nil).or(where(id: ChatBot.unconnected.joins(:identities).merge(ChatIdentity.awaiting_code).select(:chat_account_id)))
  }

  def shared? = instance_id.nil?
  def signed_out? = signed_out_at.present?
  def provider_label = Chat::PROVIDERS.fetch(provider)

  # Whoever runs this could write in the name of its users.
  def operator = URI(server).host || server

  def signed_out!
    return unless self.class.signed_in.where(id:).update_all(signed_out_at: Time.current, updated_at: Time.current) == 1

    reload
    Rails.error.report(SharedSignedOut.new("The shared chat bot #{name} was signed out. Run bin/rails waterhole:chat:login to sign it in again."),
      handled: true, severity: :error) if shared?
  end

  # What happened in between is old news to its bots, as after a pause. The codes
  # are read from the start, since after restoring a backup of the chat process's
  # database it counts from a lower number again. What was read is gone there.
  def signed_in_again!
    transaction do
      update!(signed_out_at: nil, cursor: 0)
      chat_bots.find_each { |bot| bot.tap(&:start_afresh).save!(validate: false) }
    end
  end

  # As the chat process sees it.
  def refresh!
    signed_out = ChatProcess.new.account(remote_id)["signed_out"]
    if signed_out then signed_out!
    elsif signed_out? then signed_in_again!
    end
  end
end
