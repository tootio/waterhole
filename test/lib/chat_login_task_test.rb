require "test_helper"
require "rake"

class ChatLoginTaskTest < ActiveSupport::TestCase
  ACCOUNT = SecureRandom.uuid

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @answers = {
      "post logins" => { "id" => "L1", "method" => "device", "url" => "https://x/link", "code" => "ABC123", "expires_at" => 15.minutes.from_now.iso8601 },
      "post logins/id/finish" => { "name" => "@shared:x" },
      "post logins/id/confirm" => { "id" => ACCOUNT, "name" => "@shared:x", "server" => "https://x" }
    }
    @requests = stub_chat_process(@answers)
  end

  teardown { restore_chat_process }

  def run_task(name, *args, input: "")
    task = Rake::Task["waterhole:chat:#{name}"]
    task.reenable
    original, $stdin = $stdin, StringIO.new(input)
    capture_io { with_chat_bots { task.invoke(*args) } }.join
  rescue SystemExit => e
    e.message
  ensure
    $stdin = original
  end

  test "signs in the shared bot once the operator confirms" do
    output = run_task("login", "x", input: "y\n")

    assert_match(%r{Open https://x/link}, output)
    assert_match(/ABC123/, output)
    account = ChatAccount.shared.sole
    assert_equal [ ACCOUNT, "@shared:x" ], [ account.remote_id, account.name ]
    assert_nil @requests.first.last[:redirect_uri]
  end

  test "keeps nothing if they don't" do
    run_task("login", "x", input: "\n")

    assert_empty ChatAccount.all
    assert_equal "delete logins/id", @requests.last.first
  end

  test "signs the same one in again, without another question" do
    account = create_chat_account(nil, name: "@shared:x")
    account.signed_out!
    run_task("login")

    refute account.reload.signed_out?
    assert_equal account.remote_id, @requests.first.last[:account]
    assert_equal 1, ChatAccount.count
  end

  test "signing out takes its bots along, even while the chat process is down" do
    create_chat_bot(chat_account: create_chat_account(nil))
    assert_match(/Nothing changed/, run_task("logout", input: "n\n"))
    assert_equal 1, ChatBot.count

    @answers["delete accounts"] = Chat::Unavailable.new("Not running.")
    run_task("logout", input: "y\n")
    assert_empty ChatAccount.all
    assert_empty ChatBot.all
  end

  test "the status" do
    create_chat_bot(chat_account: create_chat_account(nil, name: "@shared:x"))
    @answers["get accounts"] = { "signed_out" => false }
    assert_match(/Shared bot: @shared:x, signed in\nUsed by 1 instance\(s\), in 1 room/, run_task("status"))
  end
end
