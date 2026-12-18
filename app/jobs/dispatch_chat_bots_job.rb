# Runs every few seconds and looks after all bots. The chat process also tells us
# when someone did something (Internal::ChatNewsController), so this is not how long
# people wait for an answer. But such a message may get lost, and new registrations,
# decisions made here and purges reach the rooms this way.
class DispatchChatBotsJob < ApplicationJob
  queue_as :default
  queue_with_priority 5

  # Also the schedule of `dispatch_chat_bots` in config/recurring.yml.
  INTERVAL = 10.seconds

  def perform
    return unless Waterhole::Deployment.chat_bots_enabled?

    ids = ChatBot.due.active.ids | ChatBot.due.with_removals.ids
    ChatBot.where(id: ids).find_each { RunChatBotJob.perform_later(it) }
    ChatAccount.needing_attention.find_each { CheckChatAccountJob.perform_later(it) }
    take_stock
  end

  private

  # Bots go in many ways, also while the chat process is down. So rather than being
  # told of each, it gets to know what is left.
  def take_stock
    ChatAccount.abandoned.destroy_all
    ChatProcess.new.inventory(accounts: ChatAccount.pluck(:remote_id), channels: ChatBot.where.not(channel_id: nil).pluck(:channel_id))
  rescue Chat::Error => e
    logger.warn("[waterhole] no inventory for the chat process: #{e.message}")
  end
end
