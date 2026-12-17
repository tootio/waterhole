# Finds out whether an account is still signed in, and connects rooms someone
# posted a code in.
class CheckChatAccountJob < ApplicationJob
  queue_as :default
  queue_with_priority 5

  limits_concurrency to: 1, key: ->(account) { account }, duration: 5.minutes, on_conflict: :discard

  discard_on ActiveJob::DeserializationError

  def perform(account)
    account.refresh!
    Chat::ConnectRooms.call(account) unless account.signed_out?
  rescue Chat::SignedOut
    account.signed_out!
  rescue Chat::Error => e
    # Again in a few seconds, for as long as it matters (DispatchChatBotsJob).
    logger.warn("[waterhole] chat account #{account.id}: #{e.message}")
  end
end
