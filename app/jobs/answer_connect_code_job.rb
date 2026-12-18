# Tells whoever posted a code for connecting a room what came of it.
class AnswerConnectCodeJob < ApplicationJob
  queue_as :default
  queue_with_priority 5

  # The room may not be one to talk in, or it's gone.
  discard_on Chat::Error, ActiveJob::DeserializationError
  retry_on Chat::RateLimited, Chat::Unavailable, wait: 5.seconds, attempts: 12 do |job, error|
    job.logger.warn("[waterhole] can't answer a connect code: #{error.message}")
  end

  def perform(account, event, text)
    ChatProcess.new.answer(account.remote_id, room: event["room"], text:,
      key: "connect-#{Digest::SHA256.hexdigest(event["id"]).first(32)}",
      to: { event: event["id"], sender: event["sender"] })
  end
end
