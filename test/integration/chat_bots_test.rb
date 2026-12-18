require "test_helper"

class ChatBotsTest < ActionDispatch::IntegrationTest
  setup do
    # For the whole test, since the routes ask too. test_helper clears it.
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    instances(:alpha).update!(owner_username: "Avery")
    @answers = { "get channels" => { "name" => "Moderators" }, "get channels/events" => { "events" => [], "last" => 5 } }
    @requests = stub_chat_process(@answers)
  end

  teardown do
    restore_chat_process
    ENV.delete("WATERHOLE_CHAT_BOTS")
  end

  FORM = { name: "Mo\u0000ds ", card_fields: [ "", "reason" ] }.freeze

  test "the owner sets up a bot and gets a code for its room" do
    account = create_chat_account
    sign_in_as moderators(:avery)
    get new_chat_bot_path(account: account.id)
    post chat_bots_path, params: { account: account.id, chat_bot: FORM.merge(channel_id: SecureRandom.uuid) }

    bot = instances(:alpha).chat_bots.sole
    assert_equal [ "Mods", %w[reason], nil ], [ bot.name, bot.card_fields, bot.channel_id ]
    assert_redirected_to room_chat_bot_path(bot)
    assert_equal [ "put accounts/expecting" ], @requests.map(&:first)
    follow_redirect!
    assert_select "code", "@bot:example.org"
    code = css_select("code").last.text
    assert_match(/\Aconnect #{bot.id}-\w{8}\z/, code)

    bot.connect!({ "id" => SecureRandom.uuid, "room" => ROOM, "name" => "Moderators" }, ChatIdentity.awaiting(bot, code.split("-").last), external_id: "@a:x")
    get room_chat_bot_path(bot)
    assert_select "h1", "Connected"
    assert_select "strong", "Moderators"
  end

  test "no code is shown that the bot wouldn't react to, and another one can be had" do
    bot = create_chat_bot(room: nil)
    sign_in_as moderators(:avery)
    get room_chat_bot_path(bot)
    assert_select "code", count: 0
    @answers["put accounts/expecting"] = Chat::Unavailable.new(ChatProcess::NOT_RUNNING)
    post connect_chat_bot_path(bot)
    follow_redirect!
    assert_select "code", count: 0
    assert_includes response.body, "chat process is not running"

    @answers.delete("put accounts/expecting")
    post connect_chat_bot_path(bot)
    follow_redirect!
    assert_select "code", text: /\Aconnect /
    travel 16.minutes
    get room_chat_bot_path(bot)
    assert_select "code", count: 0
  end

  test "which account: the shared one, their own, or a new one, but never another instance's" do
    shared = create_chat_account(nil, name: "@shared:x")
    own = create_chat_account
    other = create_chat_account(instances(:beta), name: "@other:x")
    sign_in_as moderators(:avery)
    get new_chat_bot_path
    assert_select "h2", "@shared:x"
    assert_select "h2", "@bot:example.org"
    assert_select "h2", { text: "@other:x", count: 0 }
    assert_select "a[href=?]", new_chat_login_path

    get new_chat_bot_path(account: other.id)
    assert_response :not_found
    post chat_bots_path, params: { account: other.id, chat_bot: FORM }
    assert_response :not_found

    shared.signed_out!
    get new_chat_bot_path
    assert_select "h2", { text: "@shared:x", count: 0 }
    assert own.reload
  end

  test "everyone sees the bots; only the owner can touch them" do
    bot = create_chat_bot
    sign_in_as moderators(:blake)
    get chat_bots_path
    assert_select "h2", /Mods/
    assert_select "p", /@bot:example.org in Moderators/
    assert_select "form[action=?]", pause_chat_bot_path(bot), count: 0

    get new_chat_bot_path
    assert_redirected_to herd_path(instances(:alpha), anchor: "owner")
    post chat_bots_path, params: { account: bot.chat_account_id, chat_bot: FORM }
    patch chat_bot_path(bot), params: { chat_bot: { name: "Mine" } }
    get room_chat_bot_path(bot)
    assert_redirected_to herd_path(instances(:alpha), anchor: "owner")
    %i[connect pause resume check].each { post public_send(:"#{it}_chat_bot_path", bot) }
    delete chat_bot_path(bot)

    assert_equal [ "Mods", true ], bot.reload.then { [ it.name, it.enabled? ] }
    assert_equal 1, ChatBot.count
    assert_empty @requests
  end

  test "while the owner is no moderator here, the page says that the bots wait for one" do
    create_chat_bot
    moderators(:avery).invalidate_token!
    sign_in_as moderators(:blake)
    get chat_bots_path

    assert_select "p", /names @avery as owner, but they are no moderator here at the moment/
    assert_select "h2 span", "waiting for an owner"
  end

  test "another instance's bots don't exist" do
    other = create_chat_bot(instances(:beta), owner: "casey")
    sign_in_as moderators(:avery)
    get chat_bots_path
    assert_select "h2", count: 0, text: /Mods/

    delete chat_bot_path(other)
    assert_response :not_found
    get room_chat_bot_path(other)
    assert_response :not_found
    post chat_bot_link_path(other)
    assert_response :not_found
  end

  test "checking says hello, or what is wrong" do
    bot = create_chat_bot
    sign_in_as moderators(:avery)
    post check_chat_bot_path(bot)
    assert_match(/this bot works/, @requests.last.last[:text])

    @answers["get channels"] = { "error" => "refused", "message" => "The room is public." }
    post check_chat_bot_path(bot)
    follow_redirect!
    assert_includes response.body, "The room is public."
  end

  test "pausing and resuming starts from now" do
    bot = create_chat_bot(cursor: "1", announce_from: 1.month.ago)
    bot.back_off!("No connection.")
    sign_in_as moderators(:avery)
    get chat_bots_path
    assert_select "p", /No connection\.\s+Trying again by itself/
    post pause_chat_bot_path(bot)
    refute bot.reload.enabled?
    get chat_bots_path
    assert_select "p", { text: /Trying again/, count: 0 }

    post resume_chat_bot_path(bot)
    assert bot.reload.enabled?
    assert_equal "5", bot.cursor
    assert_operator bot.announce_from, :>, 1.minute.ago
  end

  test "who has to sign a bot in again" do
    own = create_chat_bot
    own.chat_account.signed_out!
    sign_in_as moderators(:avery)
    get chat_bots_path
    assert_select "a", "Sign in again"
    assert_select "p", /until the owner signs it in again/
    assert_select "button", { text: "Link my chat account", count: 0 }

    own.destroy!
    shared = create_chat_bot(chat_account: create_chat_account(nil))
    shared.chat_account.signed_out!
    get chat_bots_path
    assert_select "a", { text: "Sign in again", count: 0 }
    assert_select "p", /its operator has to sign it in again/
  end

  test "any moderator links their own account, with a code only they see" do
    bot = create_chat_bot
    sign_in_as moderators(:blake)
    post chat_bot_link_path(bot)
    follow_redirect!
    code = css_select("code").first.text
    assert_match(/\Alink #{bot.id}-\w{8}\z/, code)

    ChatIdentity.redeem(bot, code.split("-").last, external_id: "@b:example.org")
    get chat_bots_path
    assert_select "code", count: 0
    assert_select "strong", "@b:example.org"

    delete chat_bot_link_path(bot)
    assert_empty bot.identities.reload
  end

  test "each bot has its own code, and none while nobody would read it" do
    bots = [ create_chat_bot, create_chat_bot(room: "!2:x") ]
    sign_in_as moderators(:blake)
    bots.each { post chat_bot_link_path(it) }
    get chat_bots_path
    assert_select "code", text: /\Alink /, count: 2

    bots.first.update!(enabled: false)
    bots.last.halt!("Not in the room.")
    get chat_bots_path
    assert_select "code", text: /\Alink /, count: 0
    assert_select "button", { text: "Link my chat account", count: 0 }
    assert_select "p", text: /once the bot is running/, count: 2
  end

  test "says which data cards show" do
    create_chat_bot(card_fields: %w[reason ip])
    sign_in_as moderators(:blake)
    get chat_bots_path

    assert_select "p", /the username, flags and country, reason for joining, IP address and network\./
  end

  test "at most three" do
    bot = create_chat_bot
    create_chat_bot(room: "!2:x")
    create_chat_bot(room: "!3:x")
    sign_in_as moderators(:avery)
    [ -> { get new_chat_bot_path }, -> { get new_chat_login_path }, -> { post chat_bots_path, params: { account: bot.chat_account_id, chat_bot: FORM } } ].each do |attempt|
      attempt.call
      assert_redirected_to chat_bots_path
    end
    assert_equal 3, ChatBot.count
  end

  test "a connected bot stays in its room" do
    bot = create_chat_bot
    refute bot.update(channel_id: SecureRandom.uuid)
    refute bot.reload.update(chat_account: create_chat_account(name: "@2:x"))
  end

  test "nothing of it without the operator's consent" do
    sign_in_as moderators(:avery)
    ENV.delete("WATERHOLE_CHAT_BOTS")
    [ "/chat_bots", "/chat_bots/login/new" ].each do |path|
      get path
      assert_response :not_found
    end
    get stats_path
    assert_select "a", count: 0, text: "Chat bots"
  end

  test "the help page" do
    sign_in_as moderators(:blake)
    get chat_bots_help_path
    assert_select "h1", "Chat bots"
  end
end
