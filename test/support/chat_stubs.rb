module ChatStubs
  # Chat bots are the operator's choice; the suite runs without, like a
  # deployment that never heard of them.
  def with_chat_bots
    previous = ENV["WATERHOLE_CHAT_BOTS"]
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    yield
  ensure
    ENV["WATERHOLE_CHAT_BOTS"] = previous
  end

  # /api/v2/instance, as far as the contact account goes.
  def stub_contact_account(domain, username)
    stub_request(:get, "https://#{domain}/api/v2/instance").to_return(status: 200,
      body: { domain:, contact: { email: "", account: username && { username:, acct: username } } }.to_json,
      headers: { "Content-Type" => "application/json" })
  end

  ROOM = "!room:example.org"

  def create_chat_account(instance = instances(:alpha), name: "@bot:example.org", **attributes)
    ChatAccount.create!(instance:, provider: "matrix", name:, server: "https://matrix.example.org", remote_id: SecureRandom.uuid, **attributes)
  end

  # Past the point where it would check its room first.
  def create_chat_bot(instance = instances(:alpha), room: ROOM, owner: "avery", chat_account: nil, **attributes)
    instance.update!(owner_username: owner)
    instance.chat_bots.create!(name: "Mods", announce_from: 1.day.ago, checked_at: Time.current,
      chat_account: chat_account || instance.chat_accounts.first || create_chat_account(instance),
      channel_id: (SecureRandom.uuid if room), room:, room_name: ("Moderators" if room), **attributes)
  end

  def link_chat_account(bot, moderator, as: "@#{moderator.username}:example.org")
    bot.identities.create!(moderator:, external_id: as)
  end

  # The chat process, as far as its answers go: "post logins" => what it says, an
  # error to raise, or a lambda that gets the request's body. Ids in paths are
  # left out. Returns the requests made, as [ "post logins", path, body ].
  def stub_chat_process(answers = {})
    requests = []
    ChatProcess.define_method(:exchange) do |verb, path, body|
      path = path.delete_prefix("/v1/")
      name = "#{verb} #{path.sub(/\?.*/, "").gsub(%r{/(\h{8}-\h{4}-\h{4}-\h{4}-\h{12}|\d+)(?=/|\z)}, "").sub(%r{\Alogins/[^/]+}, "logins/id")}"
      requests << [ name, path, body ]
      answer = answers.fetch(name) { {} }
      answer = answer.call(body) if answer.respond_to?(:call)
      raise answer if answer.is_a?(Exception)

      [ answer.key?("error") ? 422 : 200, answer ]
    end
    requests
  end

  ORIGINAL_EXCHANGE = ChatProcess.instance_method(:exchange)
  def restore_chat_process = ChatProcess.define_method(:exchange, ORIGINAL_EXCHANGE).then { ChatProcess.send(:private, :exchange) }

  # A chat service that remembers what it was told, for what doesn't depend on
  # which one it is. Same key, same message: as the real ones have to.
  class FakeAdapter
    attr_accessor :interactions
    attr_reader :sent, :removed, :polled, :links

    def initialize
      @interactions = []
      @handed = []
      @sent = {}
      @removed = []
      @polled = []
      @links = [] # of closed cards
      @failures = {}
      @lost = {}
    end

    def fail_on(method, error) = @failures[method] = error
    # It does what it is told, but we don't hear of it.
    def lose_answer(method) = @lost[method] = Chat::Unavailable.new("Timeout.")

    def works_again
      @failures.clear
      @lost.clear
    end

    def verify! = failing(:verify!)

    # Hands out the same again until the cursor that came with it is back.
    def poll(cursor)
      failing(:poll)
      @interactions -= @handed if cursor == "cursor-#{@polled.size}"
      @polled << cursor
      @handed = @interactions.dup
      [ @handed, "cursor-#{@polled.size}" ]
    end

    def post(card, key:) = deliver(:post, card, key)
    def announce(text, key:, url: nil) = deliver(:announce, text, key)
    def close(_id, text, url:, key:)
      links << url
      deliver(:close, text, key)
    end
    def reply(_interaction, text, key:, card_id: nil) = deliver(:reply, text, key)

    def remove(id, key:)
      failing(:remove)
      @removed << id
    end

    def told(kind) = sent.values.select { it[:kind] == kind }.map { it[:what] }

    private

    def deliver(kind, what, key)
      failing(kind)
      sent[key] ||= { kind:, what: }
      raise @lost[kind] if @lost[kind]

      "$#{key}"
    end

    def failing(method) = (raise @failures[method] if @failures[method])
  end

  def with_adapter(adapter)
    original = Chat::ProcessAdapter.method(:new)
    Chat::ProcessAdapter.define_singleton_method(:new) { |*| adapter }
    yield
  ensure
    Chat::ProcessAdapter.define_singleton_method(:new, original)
    Chat::ProcessAdapter.singleton_class.remove_method(:new)
  end
end
