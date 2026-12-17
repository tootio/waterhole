require "test_helper"

class ChatLoginsTest < ActionDispatch::IntegrationTest
  ACCOUNT = SecureRandom.uuid

  setup do
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    instances(:alpha).update!(owner_username: "Avery")
    sign_in_as moderators(:avery)
    @answers = {
      "post logins" => { "id" => "L1", "method" => "browser", "url" => "https://login.example.org/authorize?x=1", "state" => "S1", "expires_at" => 15.minutes.from_now.iso8601 },
      "post logins/id/finish" => { "name" => "@bot:example.org" },
      "post logins/id/confirm" => { "id" => ACCOUNT, "name" => "@bot:example.org", "server" => "https://matrix.example.org" }
    }
    @requests = stub_chat_process(@answers)
  end

  teardown do
    restore_chat_process
    ENV.delete("WATERHOLE_CHAT_BOTS")
  end

  def asked(name) = @requests.select { it.first == name }.map(&:last)

  test "the owner signs an account in at its homeserver and confirms it" do
    get new_chat_bot_path
    assert_redirected_to new_chat_login_path
    get new_chat_login_path
    assert_match(/form-action 'self' https:/, response.headers["Content-Security-Policy"])

    post chat_login_path, params: { server: " example.org\n" }
    assert_redirected_to "https://login.example.org/authorize?x=1"
    assert_equal({ provider: "matrix", server: "example.org", redirect_uri: "#{Waterhole::Deployment.base_url}/chat_bots/login/callback" }, asked("post logins").sole)

    get callback_chat_login_path(state: "S1", code: "C1")
    assert_equal({ code: "C1" }, asked("post logins/id/finish").sole)
    follow_redirect!
    assert_select "strong", "@bot:example.org"
    assert_empty ChatAccount.all

    patch chat_login_path
    account = instances(:alpha).chat_accounts.sole
    assert_equal [ ACCOUNT, "@bot:example.org" ], [ account.remote_id, account.name ]
    assert_redirected_to new_chat_bot_path(account: account.id)
  end

  test "a sign-in started in another browser is not finished in this one" do
    post chat_login_path, params: { server: "example.org" }
    [ "S2", "", nil ].each do |state|
      get callback_chat_login_path(state:, code: "C1")
      assert_redirected_to new_chat_login_path
    end

    assert_empty asked("post logins/id/finish")
    assert_equal 1, asked("delete logins/id").size
  end

  test "the address can't be used a second time" do
    post chat_login_path, params: { server: "example.org" }
    2.times { get callback_chat_login_path(state: "S1", code: "C1") }

    assert_equal 1, asked("post logins/id/finish").size
  end

  test "it expires" do
    post chat_login_path, params: { server: "example.org" }
    travel(16.minutes) { get callback_chat_login_path(state: "S1", code: "C1") }

    assert_redirected_to new_chat_login_path
    assert_empty asked("post logins/id/finish")
  end

  test "why an account won't do is said where to try another one" do
    @answers["post logins/id/finish"] = { "error" => "refused", "message" => "Already used in an app." }
    post chat_login_path, params: { server: "example.org" }
    get callback_chat_login_path(state: "S1", code: "C1")
    follow_redirect!

    assert_select "[role=alert], [role=status], p, div", /Already used in an app/
    assert_select "input[name=server]"
  end

  test "declining at the homeserver, and a homeserver that isn't one" do
    post chat_login_path, params: { server: "example.org" }
    get callback_chat_login_path(state: "S1", error: "access_denied")
    assert_redirected_to new_chat_login_path

    @answers["post logins"] = { "error" => "unavailable", "message" => "No homeserver there." }
    post chat_login_path, params: { server: "nowhere.example" }
    assert_response :unprocessable_entity
    assert_select "input[name=server][value=?]", "nowhere.example"
  end

  test "cancelling signs out again" do
    post chat_login_path, params: { server: "example.org" }
    get callback_chat_login_path(state: "S1", code: "C1")
    delete chat_login_path

    assert_equal 1, asked("delete logins/id").size
    assert_empty ChatAccount.all
    patch chat_login_path
    assert_redirected_to new_chat_login_path
  end

  test "a homeserver with single sign-on only" do
    post chat_login_path, params: { server: "example.org" }
    get callback_chat_login_path(state: "S1", loginToken: "T1")

    assert_equal({ token: "T1" }, asked("post logins/id/finish").sole)
  end

  test "a homeserver that takes a password, which is kept nowhere" do
    @answers["post logins"] = @answers["post logins"].merge("method" => "password", "url" => "https://sso.example.org/")
    post chat_login_path, params: { server: "example.org" }
    follow_redirect!
    assert_select "input[type=password]"
    assert_select "a[href=?]", "https://sso.example.org/"

    @answers["post logins/id/finish"] = { "error" => "refused", "message" => "Wrong password." }
    log = capture_log { post password_chat_login_path, params: { user: "bot", password: "hunter22" } }
    follow_redirect!
    assert_select "input[type=password]"
    assert_not_includes response.body + log, "hunter22"

    @answers["post logins/id/finish"] = { "name" => "@bot:example.org" }
    post password_chat_login_path, params: { user: "bot", password: "hunter23" }
    assert_equal({ user: "bot", password: "hunter23" }, asked("post logins/id/finish").last)
    follow_redirect!
    assert_select "strong", "@bot:example.org"
  end

  test "signing in again wakes the bots, without asking which account it is" do
    bot = create_chat_bot
    bot.chat_account.signed_out!
    get chat_bots_path
    assert_select "a", "Sign in again"

    post chat_login_path, params: { account: bot.chat_account_id }
    assert_equal bot.chat_account.remote_id, asked("post logins").sole[:account]
    get callback_chat_login_path(state: "S1", code: "C1")

    assert_redirected_to chat_bots_path
    assert_includes ChatBot.active, bot
    assert_equal 1, ChatAccount.count
  end

  test "only the owner, and only their own accounts" do
    other = create_chat_account(instances(:beta))
    shared = create_chat_account(nil, name: "@shared:x")
    [ other, shared ].each do |account|
      post chat_login_path, params: { account: account.id }
      assert_response :not_found
    end

    sign_in_as moderators(:blake)
    [ -> { get new_chat_login_path }, -> { post chat_login_path, params: { server: "example.org" } },
      -> { get callback_chat_login_path }, -> { patch chat_login_path } ].each do |attempt|
      attempt.call
      assert_redirected_to herd_path(instances(:alpha), anchor: "owner")
    end
    assert_empty @requests
  end

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end
end
