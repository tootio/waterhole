require "test_helper"

class Chat::ConnectRoomsTest < ActiveJob::TestCase
  setup do
    @bot = create_chat_bot(room: nil)
    @account = @bot.chat_account
    @identity = @bot.identities.create!(moderator: moderators(:avery))
    @code = @identity.issue_code!
    @channel = { "id" => SecureRandom.uuid, "room" => ROOM, "name" => "Moderators" }
  end

  teardown { restore_chat_process }

  def code_event(text, number: 1, room: ROOM)
    { "number" => number, "id" => "$#{number}", "room" => room, "sender" => "@a:x", "kind" => "text", "text" => text }
  end

  def connect(*events, answer: @channel)
    @requests = stub_chat_process("get accounts/events" => { "events" => events, "last" => events.size }, "post accounts/channels" => answer)
    Chat::ConnectRooms.call(@account)
  end

  def answers = enqueued_jobs.select { it["job_class"] == "AnswerConnectCodeJob" }.map { it["arguments"].last }

  test "the owner's code gives the bot its room and links the owner" do
    connect(code_event("Connect #{@code.downcase}"))

    @bot.reload
    assert_equal [ @channel["id"], ROOM, "Moderators" ], [ @bot.channel_id, @bot.room, @bot.room_name ]
    assert_equal "@a:x", @identity.reload.external_id
    assert_includes ChatBot.active, @bot
    # A code to link an account may already be waiting there.
    assert_equal "0", @bot.cursor
    assert_match(/\AConnected/, answers.sole)
    assert_equal 1, @account.reload.cursor
  end

  test "a code works once" do
    connect(code_event("connect #{@code}"))
    other = create_chat_bot(room: nil)
    connect(code_event("connect #{@code}", number: 2, room: "!other:x"), code_event("connect #{other.id}-#{@code.split("-").last}", number: 3))

    assert_equal ROOM, @bot.reload.room
    refute other.reload.connected?
    assert_equal 2, answers.grep(/not valid any more/).size
  end

  test "an expired code, and one the owner got who is no longer" do
    travel(ChatIdentity::CODE_TTL + 1.minute) { connect(code_event("connect #{@code}")) }
    instances(:alpha).update!(owner_username: "blake")
    connect(code_event("connect #{@code}", number: 2))

    refute @bot.reload.connected?
    assert_equal 2, answers.grep(/not valid any more/).size
  end

  test "a code for another account's bot does nothing" do
    beta = create_chat_bot(instances(:beta), owner: "casey", room: nil, chat_account: create_chat_account(instances(:beta), name: "@b:x"))
    code = beta.identities.create!(moderator: moderators(:casey)).issue_code!
    connect(code_event("connect #{code}"))

    refute beta.reload.connected?
    assert_match(/not valid/, answers.sole)
  end

  test "an unsuitable room is explained, and the same code works after that" do
    connect(code_event("connect #{@code}"), answer: { "error" => "refused", "message" => "The room is not encrypted." })
    refute @bot.reload.connected?
    assert_equal "I can't post registrations here yet. The room is not encrypted. Then post the same code again.", answers.sole

    connect(code_event("connect #{@code}", number: 2))
    assert @bot.reload.connected?
  end

  test "while the homeserver wants a break, the code is kept for later" do
    assert_raises(Chat::RateLimited) { connect(code_event("connect #{@code}"), answer: { "error" => "rate_limited", "message" => "Slow down." }) }

    assert_equal 0, @account.reload.cursor
    assert_empty answers
    assert ChatIdentity.awaiting(@bot, @code.split("-").last)
  end

  test "a room that can't be checked doesn't keep others from connecting theirs" do
    @account = create_chat_account(nil, name: "@shared:x")
    codes = { alpha: :avery, beta: :casey }.map do |instance, owner|
      bot = create_chat_bot(instances(instance), owner: owner.to_s, room: nil, chat_account: @account)
      [ bot, bot.identities.create!(moderator: moderators(owner)).issue_code! ]
    end
    connect(code_event("connect #{codes[0].last}", room: "!broken:x"), code_event("connect #{codes[1].last}", number: 2),
      answer: ->(body) { body[:room] == ROOM ? @channel : { "error" => "unavailable", "message" => "Down." } })

    assert_equal [ false, true ], codes.map { |bot, _| bot.reload.connected? }
    assert_equal "That didn't work. Down. Post the same code again in a minute.", answers.first
    assert ChatIdentity.awaiting(codes[0].first, codes[0].last.split("-").last)
  end

  test "two bots of one instance don't share a room, two instances may" do
    create_chat_bot
    connect(code_event("connect #{@code}"))
    refute @bot.reload.connected?
    assert_match(/already in this room/, answers.sole)

    shared = create_chat_account(nil, name: "@shared:x")
    beta = create_chat_bot(instances(:beta), owner: "casey", room: nil, chat_account: shared)
    code = beta.identities.create!(moderator: moderators(:casey)).issue_code!
    @account = shared
    connect(code_event("connect #{code}"))
    assert_equal ROOM, beta.reload.room
  end
end
