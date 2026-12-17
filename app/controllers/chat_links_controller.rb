# A moderator linking their own account on a bot's chat service, and unlinking it.
# See ChatIdentity for how that works.
class ChatLinksController < ApplicationController
  before_action :set_chat_bot

  throttle to: 10, within: 1.minute, name: "chat_link",
    by: -> { current_moderator.id }, only: :create

  def create
    identity = @chat_bot.identities.find_or_create_by!(moderator: current_moderator)
    # In the session rather than a flash, to survive a reload; we only keep a digest.
    session[:chat_links] = session[:chat_links].to_h.merge(@chat_bot.id.to_s => identity.issue_code!)
    redirect_to chat_bots_path(anchor: helpers.dom_id(@chat_bot))
  end

  def destroy
    @chat_bot.identities.where(moderator: current_moderator).delete_all
    session[:chat_links]&.delete(@chat_bot.id.to_s)
    redirect_to chat_bots_path, notice: "Unlinked. You can no longer decide from that chat account."
  end

  private

  def set_chat_bot
    @chat_bot = current_instance.chat_bots.find(params[:chat_bot_id])
  end
end
