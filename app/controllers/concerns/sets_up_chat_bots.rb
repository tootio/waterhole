# What the pages for setting up a bot have in common.
module SetsUpChatBots
  extend ActiveSupport::Concern

  # For someone waiting for the page, who can always try again.
  def chat_error(error)
    case error
    when Chat::RateLimited then "#{error.message} Try again in a minute."
    else error.message
    end
  end

  def at_the_limit? = current_instance.chat_bots.count >= ChatBot::MAX_PER_INSTANCE

  def require_room_for_one_more
    redirect_to chat_bots_path, alert: "An instance can have at most #{ChatBot::MAX_PER_INSTANCE} chat bots." if at_the_limit?
  end
end
