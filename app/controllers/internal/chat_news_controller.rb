# Where the chat process says that there is something to fetch from it, and no more
# than that. So nothing is lost if this doesn't get through, or if someone else
# could say it: DispatchChatBotsJob also looks every few seconds.
#
# Not an ApplicationController: there is no browser and no session here.
class Internal::ChatNewsController < ActionController::API
  before_action :require_chat_process

  # Anything else would be cast to nil, and find what has no id yet.
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  def create
    if (channel = id(:channel))
      bots = ChatBot.where(channel_id: channel)
      # Thrown out of the room. Without this, the next round would only look at that
      # when an hour is over.
      bots.update_all(checked_at: nil) if params[:lost]
      bots.due.each { RunChatBotJob.perform_later(it) }
    elsif (remote_id = id(:account))
      account = ChatAccount.find_by(remote_id:)
      CheckChatAccountJob.perform_later(account) if account
    end
    head :no_content
  end

  private

  def id(name) = params[name].to_s.then { it if it.match?(UUID) }

  def require_chat_process
    secret = ChatProcess.news_secret
    given = request.authorization.to_s.delete_prefix("Bearer ")
    head :forbidden unless secret && ActiveSupport::SecurityUtils.secure_compare(given, secret)
  end
end
