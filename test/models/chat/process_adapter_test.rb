require "test_helper"

class Chat::ProcessAdapterTest < ActiveSupport::TestCase
  setup do
    @bot = create_chat_bot
    @adapter = @bot.adapter
  end

  teardown { restore_chat_process }

  def event(**attributes) = { "number" => 1, "id" => "$1", "room" => ROOM, "sender" => "@a:x", "target" => "$card" }.merge(attributes.stringify_keys)

  test "reads reactions and texts, and leaves out the rest" do
    requests = stub_chat_process("get channels/events" => { "events" => [
      event(kind: "reaction", text: "✅"), event(id: "$2", kind: "reaction", text: "❌"), event(id: "$3", kind: "reaction", text: "👀"),
      event(id: "$4", kind: "text", text: "Reject"), event(id: "$5", kind: "text", text: "approve", target: ""),
      event(id: "$6", kind: "text", text: "link 12-ABCD1234", target: ""),
      event(id: "$7", kind: "reaction", text: "👍"), event(id: "$8", kind: "reaction", text: "👎"),
      event(id: "$9", kind: "unclear", text: "")
    ], "last" => 9 })

    interactions, cursor = @adapter.poll("3")
    assert_equal [ %w[$1 approve], %w[$2 reject], %w[$4 reject], %w[$6 link], %w[$7 approve], %w[$8 reject], %w[$9 unclear] ],
      interactions.map { [ it.id, it.action ] }
    assert_equal "$card", interactions.last.target
    assert_equal "9", cursor
    assert_equal "channels/#{@bot.channel_id}/events?after=3", requests.sole[1]
  end

  test "begins from now on without a cursor" do
    requests = stub_chat_process("get channels/events" => { "events" => [], "last" => 4 })

    assert_equal [ [], "4" ], @adapter.poll(nil)
    assert_equal "channels/#{@bot.channel_id}/events", requests.sole[1]
  end

  test "what applicants wrote can't be clicked or turn the text around" do
    requests = stub_chat_process("post channels/messages" => { "id" => "$1" })
    card = Chat::Card.new(title: "T", url: "https://w/1", notes: [ "N" ], rows: [
      [ "Reason", "see https://evil.example/x or evil.example‮\u0007" ], [ "Email", "a.b@mail.example" ]
    ])

    assert_equal "$1", @adapter.post(card, key: "card-1")
    assert_equal({ title: "T", url: "https://w/1", notes: [ "N" ], rows: [
      [ "Reason", "see https[:]//evil[.]example/x or evil[.]example" ], [ "Email", "a.b@mail.example" ]
    ] }, requests.sole.last[:card])
  end

  test "a closed card still links to the registration" do
    requests = stub_chat_process("put channels/messages" => { "id" => "$2" })

    assert_equal "$2", @adapter.close("$1", "Done.", url: "https://w/1", key: "close-1")
    assert_equal({ key: "close-1", id: "$1", text: "Done.", url: "https://w/1" }, requests.sole.last)
  end

  test "answers in the thread of the card" do
    requests = stub_chat_process
    @adapter.reply(Chat::Interaction.new(id: "$2", sender: "@a:x", action: "approve"), "No.", key: "k", card_id: "$card")

    assert_equal({ event: "$2", sender: "@a:x", thread: "$card" }, requests.sole.last[:reply_to])
  end

  test "keeps the room's name as it is now" do
    stub_chat_process("get channels" => { "name" => "New\u0000 name " })
    @adapter.verify!

    assert_equal "New name", @bot.reload.room_name
  end
end
