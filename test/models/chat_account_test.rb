require "test_helper"

class ChatAccountTest < ActiveSupport::TestCase
  teardown { restore_chat_process }

  test "an instance's own account goes with its last bot, the shared one stays" do
    first, second = create_chat_bot, create_chat_bot(room: "!2:x")
    shared = create_chat_account(nil, name: "@shared:x")
    on_shared = create_chat_bot(instances(:beta), owner: "casey", chat_account: shared)

    first.destroy!
    assert ChatAccount.exists?(second.chat_account_id)
    second.destroy!
    on_shared.destroy!
    assert_equal [ shared ], ChatAccount.all.to_a
  end

  test "an instance that starts over takes its accounts along" do
    create_chat_bot
    unused = create_chat_account(name: "@unused:x")
    instances(:alpha).forget_contents!

    assert_empty ChatBot.all
    refute ChatAccount.exists?(unused.id)
  end

  test "nobody uses another instance's account, and there is one shared account per service" do
    account = create_chat_account
    bot = instances(:beta).chat_bots.new(name: "Mine", chat_account: account)
    refute bot.valid?
    assert_not_includes ChatAccount.usable_by(instances(:beta)), account

    create_chat_account(nil, name: "@one:x")
    assert_raises(ActiveRecord::RecordNotUnique) { create_chat_account(nil, name: "@two:x") }
  end

  test "the operator hears once that the shared account was signed out" do
    shared = create_chat_account(nil)
    assert_error_reported(ChatAccount::SharedSignedOut) { shared.signed_out! }
    assert_no_error_reported { ChatAccount.find(shared.id).signed_out! }
    assert_no_error_reported { create_chat_account.signed_out! }
  end

  # As after restoring an old backup of the chat process's database: it counts from
  # a lower number then.
  test "signed in again, it reads all codes there are" do
    account = create_chat_account(cursor: 5000)
    account.signed_in_again!
    assert_equal 0, account.reload.cursor
  end

  test "believes the chat process on whether it is signed in" do
    account = create_chat_account
    stub_chat_process("get accounts" => { "signed_out" => true })
    account.refresh!
    assert account.reload.signed_out?

    stub_chat_process("get accounts" => { "signed_out" => false })
    account.refresh!
    refute account.reload.signed_out?
  end
end
