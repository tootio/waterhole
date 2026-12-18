# One round of one bot, in a job of its own so that a slow chat service only
# holds up its own bot.
class RunChatBotJob < ApplicationJob
  queue_as :default
  # Ahead of syncs (SyncInstanceJob): someone may be waiting for an answer.
  queue_with_priority 5

  # Two at once would post every card twice. The next tick is seconds away, so
  # discard rather than queue up.
  limits_concurrency to: 1, key: ->(bot) { bot }, duration: 10.minutes, on_conflict: :discard

  discard_on ActiveJob::DeserializationError

  def perform(bot) = Chat::Run.call(bot)
end
