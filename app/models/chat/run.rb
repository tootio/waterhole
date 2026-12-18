module Chat
  # One round of a bot's work. A reconcile rather than a reaction to events, like
  # SyncInstanceJob: it compares what the room was told with how things stand,
  # so it does not matter where a request was decided, or what a crash, a
  # restart or an outage got in the way of.
  #
  # Only one runs per bot at a time (RunChatBotJob).
  class Run
    # Homeservers allow a few messages a second at best, and the next round is
    # only seconds away.
    CARDS_PER_RUN = 3
    CLOSES_PER_RUN = 5
    REMOVALS_PER_RUN = 10

    # A spam wave gets one message, not hundreds.
    MAX_WAITING = 20

    # Lets the first sync finish with a request: the mail server lookup and the
    # flags it brings arrive a moment after the request does.
    SETTLE_FOR = 1.minute
    # When the chat process isn't there. DispatchChatBotsJob looks every few
    # seconds, so the bots go on within half a minute of it being back.
    PROCESS_MISSING_WAIT = 15.seconds

    # That lookup waits for all other jobs, and may fail. Cards are not corrected
    # afterwards, so they wait for it, but only this long. Then they say that it
    # is missing (Card.for).
    SETTLE_AT_MOST = 10.minutes

    # Rooms change: someone may have made it public since.
    RECHECK_EVERY = 1.hour

    # A bot that was out of work for this long -- no owner named, no access, chat
    # bots turned off -- reads from now on, as after a pause: a reaction from back
    # then must not decide today.
    OLD_NEWS = 1.day

    # A slow service gets to finish what is under way, and no more: the job
    # threads are there for every instance. See also ChatBot#rest!.
    BUDGET = 30 # seconds

    def self.call(bot) = new(bot).call

    def initialize(bot)
      @bot = bot
      @adapter = bot.adapter
      @started = now
    end

    def call
      if @bot.active?
        check_room
        finish_posting
        receive
        close_decided
        report_failed
        disown_reopened
        post_waiting
      end
      # Last, since there can be hundreds after a purge, and the homeserver may
      # only take a few a minute.
      remove_purged
      @bot.recovered!
    rescue SignedOut
      # All bots with this account are quiet now, until someone signs it in again.
      @bot.chat_account.signed_out!
    rescue Refused => e
      @bot.halt!(e.message)
    rescue RateLimited => e
      @bot.slow_down!(e.retry_after)
    rescue ProcessMissing => e
      @bot.back_off!(e.message, at_most: PROCESS_MISSING_WAIT)
    rescue Unavailable => e
      @bot.back_off!(e.message)
    rescue Timeout::Error
      @bot.back_off!("The chat server took too long to answer.")
    rescue
      # Ours to fix, so the job fails. But not again every few seconds, and the
      # team gets to know why the bot is quiet.
      @bot.back_off!("Something went wrong in Waterhole.")
      raise
    ensure
      @bot.rest!(now - @started)
    end

    private

    def check_room
      return if @bot.checked_at&.after?(RECHECK_EVERY.ago)

      @adapter.verify!
      @bot.update_columns(cursor: nil, answers: {}) if @bot.checked_at&.before?(OLD_NEWS.ago)
      @bot.update_columns(checked_at: Time.current)
    end

    # Cut off while posting. It may be in the room already, for the service's
    # answer can get lost, and so before reading what people say to it: posting
    # it again gives us the id they refer to.
    def finish_posting
      @bot.cards.state_posting.where.not(registration_request_id: nil).each do |card|
        card.registration_request&.awaiting_review? ? post(card) : card.update!(registration_request: nil)
      end
    end

    def receive
      interactions, cursor = Timeout.timeout(BUDGET) { @adapter.poll(@bot.cursor) }
      work_off(interactions.reject { done?(it) }) { HandleInteraction.call(@bot, @adapter, it) }
      # Only once all are done: until then, the next round gets them all again.
      @bot.update_columns(cursor:, answers: {}) if cursor != @bot.cursor && interactions.all? { done?(it) }
    end

    def done?(interaction) = @bot.answers.fetch(interaction.id, :new).nil?

    def close_decided
      decided = @bot.cards.state_open.joins(:registration_request).merge(RegistrationRequest.resolved)
        .includes(registration_request: [ :instance, { decision: :moderator } ])
      work_off(decided.limit(CLOSES_PER_RUN)) do |card|
        request = card.registration_request
        id = @adapter.close(card.message_ids.first, Card.verdict(request), url: Card.url(request), key: card.key("close"))
        card.remember_message(id, state: "closed")
      rescue Unprocessable => e
        # The service may not have that message any more.
        skip(card, e, state: "closed")
      end
    end

    # Someone decided here while Mastodon was down, and was told that we keep
    # trying (PushDecisionJob). In the end it didn't work.
    def report_failed
      failed = @bot.cards.where(queued: true).joins(registration_request: :decision)
        .merge(RegistrationRequest.pending).merge(Decision.state_failed).includes(registration_request: [ :instance, :decision ])
      work_off(failed.limit(CLOSES_PER_RUN)) do |card|
        request = card.registration_request
        id = @adapter.announce(Card.failure(request), url: Card.url(request), key: card.key("failed", request.decision.attempts))
        card.remember_message(id, queued: false)
      rescue Unprocessable => e
        skip(card, e, queued: false)
      end
    end

    # Mastodon lists it as pending after all, so the card that calls it settled is
    # wrong. It goes like that of a purged request, and a new one gets posted.
    def disown_reopened
      @bot.cards.where(id: @bot.cards.state_closed.joins(:registration_request).merge(RegistrationRequest.pending).select(:id))
        .update_all(registration_request_id: nil)
    end

    def post_waiting
      waiting = waiting_requests
      return summarise(waiting.pluck(:id, :awaiting_since)) if waiting.count > MAX_WAITING

      settled = waiting.mail_infrastructure_known.or(waiting.where(awaiting_since: ..SETTLE_AT_MOST.ago))
      work_off(settled.limit(CARDS_PER_RUN)) do |request|
        post(@bot.cards.create!(registration_request: request))
      rescue ActiveRecord::InvalidForeignKey
        next # purged since we looked
      end
    end

    def waiting_requests
      @bot.instance.registration_requests.awaiting_review
        .where(awaiting_since: @bot.announce_from..SETTLE_FOR.ago)
        .where.not(id: @bot.cards.where.not(registration_request_id: nil).select(:registration_request_id))
        # Someone has decided on these already.
        .where.not(id: Decision.on_its_way.select(:registration_request_id))
        .order(:awaiting_since, :id)
    end

    def post(card)
      id = @adapter.post(Card.for(card.registration_request, @bot), key: card.key("card"))
      card.remember_message(id, state: "open")
    rescue Unprocessable => e
      skip(card, e, state: "summarised")
    end

    # The key comes from the first in line, so that one who joined it before we
    # got to repeat this doesn't make it a new message. For the time, see ChatCard#key.
    def summarise(requests)
      request_ids = requests.map(&:first)
      @adapter.announce("#{requests.size} new registrations are waiting, too many to post one by one.",
        url: "#{Waterhole::Deployment.base_url}/", key: "summary-#{requests.first.map(&:to_i).join("-")}")
      now = Time.current
      # Without those purged since we counted.
      ChatCard.insert_all(RegistrationRequest.where(id: request_ids).ids.map {
        { chat_bot_id: @bot.id, registration_request_id: it, state: "summarised", created_at: now, updated_at: now }
      })
    end

    # Best effort by nature: the service may keep copies, and people do.
    def remove_purged
      work_off(@bot.cards.orphaned.limit(REMOVALS_PER_RUN)) do |card|
        # Cut off while posting, so we don't know whether it went out. Sending the
        # key again gets the id of the original if it did.
        card.remember_message(@adapter.announce("…", key: card.key("card"))) if card.state_posting?

        card.message_ids.each_with_index { |id, index| @adapter.remove(id, key: card.key("remove", index)) }
        card.destroy!
      end
    end

    # At least one, or nothing would ever get done with a slow service.
    def work_off(items)
      items.each do |item|
        yield item
        break if now - @started > BUDGET
      end
    end

    # The service won't take this one, so trying again would only keep it from
    # taking the next.
    def skip(card, error, **attributes)
      Rails.logger.warn("[waterhole] chat bot #{@bot.id} skips card #{card.id}: #{error.message}")
      card.update!(attributes)
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
