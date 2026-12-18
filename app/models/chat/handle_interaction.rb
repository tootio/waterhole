module Chat
  # Acts on what someone did in a bot's room: links their account, or decides a
  # request as the moderator they are linked to.
  #
  # Being in the room is not enough to decide. What the web UI checks of whoever is
  # signed in is checked here of whoever is linked, each time. All but how long ago
  # they signed in: a link is meant to last, and who wrote a message is for the
  # chat service to say.
  class HandleInteraction
    HINT = "React with ✅ or 👍 to approve, ❌ or 👎 to reject, or reply with approve or reject.".freeze

    def self.call(bot, adapter, interaction) = new(bot, adapter, interaction).call

    def initialize(bot, adapter, interaction)
      @bot = bot
      @adapter = adapter
      @interaction = interaction
    end

    # Acting and answering are two steps, with a note in between: the answer may
    # not get through, and then this is called again. Deciding twice could undo
    # what someone else decided since.
    def call
      answer = @bot.answers.fetch(@interaction.id) { note(act) }
      return unless answer

      reply(answer)
      note(nil)
    end

    private

    def note(answer)
      @bot.update_columns(answers: @bot.answers.merge(@interaction.id => answer))
      answer
    end

    # What to answer, or nil.
    def act
      if @interaction.link? then link
      elsif @interaction.unclear? then unclear
      else decide
      end
    rescue => e
      # One message must not hold up all that follow it. The operator hears of
      # it, and so does whoever is waiting for an answer.
      Rails.error.report(e, handled: true)
      "Something went wrong in Waterhole. Please decide there: #{Waterhole::Deployment.base_url}"
    end

    def link
      bot_id, secret = @interaction.code
      # Meant for another bot in the same room.
      return unless bot_id == @bot.id

      identity = ChatIdentity.redeem(@bot, secret, external_id: @interaction.sender)
      return "That code is not valid any more. Get a new one at #{Chat.bots_url}" unless identity

      # Not to whom: this message stays, whatever becomes of their record.
      "Linked. You can now approve and reject here."
    end

    # Only where there is something to decide: on a closed card, a 👍 or a
    # "thanks" is just that.
    def unclear
      request = card&.registration_request
      return if request.nil? || request.resolved?

      "I didn't understand that. #{HINT}"
    end

    def decide
      # A reaction to something that is not one of our cards.
      return unless card

      request = card.registration_request
      return "This registration was deleted from Waterhole." unless request

      identity = @bot.identities.linked.find_by(external_id: @interaction.sender)
      return "To decide here, first link your chat account to Waterhole: #{Chat.bots_url}" unless identity

      moderator = identity.moderator
      unless may_decide?(moderator, request)
        return "Waterhole needs you to sign in again before you can decide here: #{Waterhole::Deployment.base_url}"
      end

      if (objection = objection(request, moderator))
        return objection
      end

      result = RegistrationRequests::Decide.call(request, moderator:, action: @interaction.action)
      card.update!(queued: true) if result.queued?
      # A decision that went through shows on the card itself (Chat::Run#close_decided).
      result.message unless result.succeeded?
    end

    # What the web UI shows before anyone decides, and the room doesn't.
    def objection(request, moderator)
      return if request.resolved? # Decide says so.

      decision = request.decision
      if decision&.on_its_way? && decision.action != @interaction.action
        who = decision.moderator_id == moderator.id ? "You" : decision.moderator.name
        "#{who} already decided to #{decision.action} this. Mastodon has yet to hear of it."
      elsif request.claimed? && !request.claim_stale? && request.claimed_by_id != moderator.id
        # Not who: the room has only been told who decides.
        "A colleague has claimed this and is working on it. To decide anyway, do it in Waterhole: #{Card.url(request)}"
      end
    end

    def may_decide?(moderator, request)
      moderator.instance_id == @bot.instance_id && request.instance_id == @bot.instance_id &&
        moderator.token_usable? && moderator.consent_current?
    end

    def reply(text)
      id = @adapter.reply(@interaction, text, card_id: card&.message_ids&.first,
        key: "reply-#{Digest::SHA256.hexdigest(@interaction.id).first(32)}")
      # Deleted along with the card. Not if that is about to happen: then this
      # says so, and nothing else.
      card.remember_message(id) if card&.registration_request_id
    rescue Unprocessable => e
      Rails.logger.warn("[waterhole] chat bot #{@bot.id} can't answer #{@interaction.id}: #{e.message}")
    end

    def card
      return if @interaction.link?

      @card ||= @bot.cards.posted_as(@interaction.target).first
    end
  end
end
