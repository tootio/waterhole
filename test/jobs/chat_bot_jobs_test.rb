require "test_helper"
require "fugit"

class ChatBotJobsTest < ActiveJob::TestCase
  teardown { restore_chat_process }

  def dispatch = with_chat_bots { DispatchChatBotsJob.perform_now }

  test "runs the bots that are due" do
    stub_chat_process
    due = create_chat_bot
    create_chat_bot(instances(:beta), owner: "casey", next_run_at: 5.minutes.from_now)
    create_chat_bot(room: nil)

    assert_enqueued_jobs(1, only: RunChatBotJob) { dispatch }
    assert_enqueued_with(job: RunChatBotJob, args: [ due ])
  end

  test "runs nothing unless the operator allows it" do
    create_chat_bot

    assert_no_enqueued_jobs { DispatchChatBotsJob.perform_now }
  end

  test "tells the chat process what is left, also when that is nothing" do
    bot = create_chat_bot
    requests = stub_chat_process
    dispatch
    assert_equal({ accounts: [ bot.chat_account.remote_id ], channels: [ bot.channel_id ] }, requests.sole.last)

    bot.destroy!
    dispatch
    assert_equal({ accounts: [], channels: [] }, requests.last.last)
  end

  test "a chat process that is down is no reason to fail" do
    create_chat_bot
    stub_chat_process("put inventory" => Chat::Unavailable.new("Not running."))

    assert_nothing_raised { dispatch }
    assert_enqueued_jobs 1, only: RunChatBotJob
  end

  test "an account signed in by an owner who didn't go on is dropped after a day" do
    stub_chat_process
    create_chat_account
    shared = create_chat_account(nil, name: "@shared:x")
    dispatch
    assert_equal 2, ChatAccount.count

    travel(25.hours) { dispatch }
    assert_equal [ shared ], ChatAccount.all.to_a
  end

  test "looks for codes only while one is out, and after signed-out accounts" do
    stub_chat_process
    bot = create_chat_bot(room: nil)
    assert_no_enqueued_jobs(only: CheckChatAccountJob) { dispatch }

    bot.identities.create!(moderator: moderators(:avery)).issue_code!
    assert_enqueued_with(job: CheckChatAccountJob, args: [ bot.chat_account ]) { dispatch }

    bot.identities.delete_all
    bot.chat_account.signed_out!
    assert_enqueued_with(job: CheckChatAccountJob, args: [ bot.chat_account ]) { dispatch }
  end

  test "an account signed out is noted, and its codes not asked for" do
    account = create_chat_account
    requests = stub_chat_process("get accounts" => { "signed_out" => true })
    CheckChatAccountJob.perform_now(account)

    assert account.reload.signed_out?
    assert_equal [ "get accounts" ], requests.map(&:first)
  end

  test "an answer to a code waits its turn, and is given up when refused" do
    account = create_chat_account
    event = { "id" => "$1", "room" => ROOM, "sender" => "@a:x" }
    stub_chat_process("post accounts/answers" => Chat::RateLimited.new)
    assert_enqueued_jobs(1, only: AnswerConnectCodeJob) { AnswerConnectCodeJob.perform_now(account, event, "Connected.") }

    stub_chat_process("post accounts/answers" => Chat::Refused.new("No."))
    assert_no_enqueued_jobs { AnswerConnectCodeJob.perform_now(account, event, "Connected.") }
  end

  test "the recurring task is only scheduled when chat bots are on, and means what it says" do
    tasks = -> { ActiveSupport::ConfigurationFile.parse(Rails.root.join("config/recurring.yml")).dig("production") }
    assert_not_includes tasks.call.keys, "dispatch_chat_bots"

    with_chat_bots do
      schedule = Fugit.parse(tasks.call.dig("dispatch_chat_bots", "schedule"))
      assert_kind_of Fugit::Cron, schedule
      assert_equal DispatchChatBotsJob::INTERVAL.to_i, schedule.rough_frequency
    end
  end
end
