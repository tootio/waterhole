module Chat
  # Gives bots their room: the owner invites the account and posts a one-time code
  # there. The code comes from a signed-in Waterhole session and the message from
  # inside the room, so it takes both. Only listing the rooms an account was
  # invited to would not do: anyone can invite it, and with the shared account
  # one instance would see the rooms of others.
  #
  # It links the owner's chat account in the same go, since this is the same proof
  # (ChatIdentity).
  class ConnectRooms
    COMMAND = /\A!?connect\s+(\d+)-([0-9a-z]+)\z/i

    def self.call(account) = new(account).call

    def initialize(account)
      @account = account
      @process = ChatProcess.new
    end

    def call
      events, = @process.codes(@account.remote_id, after: @account.cursor)
      events.each do |event|
        if (text = connect(event))
          # Apart, since it may have to wait its turn. Nobody needs it to go on: the
          # page shows how it went, too.
          AnswerConnectCodeJob.perform_later(@account, event.slice("id", "room", "sender"), text)
        end
        @account.update_columns(cursor: event["number"])
      end
    end

    private

    # What to answer. Only what concerns the whole account ends this, and the code is
    # read again later.
    def connect(event)
      bot_id, secret = event["text"].match(COMMAND)&.captures
      return unless bot_id

      room = event["room"]
      bot = @account.chat_bots.find_by(id: bot_id)
      return if bot&.room == room # done, and interrupted before it was noted

      identity = ChatIdentity.awaiting(bot, secret) if bot && !bot.connected?
      return "That code is not valid any more. Get a new one at #{Chat.bots_url}" unless identity && may_connect?(bot, identity.moderator)
      return "Another of your bots is already in this room." if bot.instance.chat_bots.joins(:chat_account).exists?(room:, chat_accounts: { provider: @account.provider })

      bot.connect!(@process.connect(@account.remote_id, room:), identity, external_id: event["sender"])
      "Connected. New registrations will show up here, and your account is linked, so you can decide on them. " \
        "Everyone else who wants to first links theirs: #{Chat.bots_url}"
    rescue SignedOut
      raise
    rescue Refused => e
      "I can't post registrations here yet. #{e.message} Then post the same code again."
    rescue Unavailable => e
      # It may be down to this room. Trying again by ourselves would keep everybody
      # else who shares the account waiting for it.
      "That didn't work. #{e.message} Post the same code again in a minute."
    end

    def may_connect?(bot, moderator)
      bot.instance.admitted? && moderator.instance_owner? && moderator.token_usable? && moderator.consent_current?
    end
  end
end
