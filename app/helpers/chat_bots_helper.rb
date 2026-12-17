module ChatBotsHelper
  # As in the middle of a sentence.
  CARD_FIELD_LABELS = {
    "reason" => "reason for joining",
    "email" => "email address",
    "ip" => "IP address and network"
  }.freeze

  def card_field_label(field) = CARD_FIELD_LABELS.fetch(field)

  # The code this browser asked for, while it can still be used. Nobody reads the
  # room for a bot that isn't running.
  def pending_link_code(bot, identity) = (pending_code(bot, identity) if bot.active?)

  # The same, for giving the bot its room.
  def pending_connect_code(bot)
    pending_code(bot, bot.identities.find_by(moderator: current_moderator)) unless bot.connected?
  end

  def chat_bot_status(bot)
    if !bot.connected? then "not in a room yet"
    elsif bot.chat_account.signed_out? then "signed out"
    elsif bot.halted? then "stopped"
    elsif !bot.enabled? then "paused"
    elsif bot.instance.owner.nil? then "waiting for an owner"
    elsif bot.consecutive_failures.positive? then "having trouble"
    # The chat service asked for a break, or is so slow that it gets one.
    elsif bot.next_run_at&.after?(1.minute.from_now) then "takes a break for #{distance_of_time_in_words_to_now(bot.next_run_at)}"
    else "running"
    end
  end

  private

  def pending_code(bot, identity)
    code = session[:chat_links].to_h[bot.id.to_s]
    return unless code && identity&.link_code_expires_at&.future?

    code if identity.link_code_digest == ChatIdentity.digest(code.split("-", 2).last)
  end
end
