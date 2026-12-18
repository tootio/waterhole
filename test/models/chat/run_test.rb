require "test_helper"

class Chat::RunTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include ChatStubs
  include PushTestHelper # waiting_request

  setup do
    @instance = instances(:alpha)
    # Only the requests a test makes.
    @instance.registration_requests.find_each(&:destroy!)
    @bot = create_chat_bot
    @chat = FakeAdapter.new
  end

  def run_bot(bot = @bot) = with_adapter(@chat) { Chat::Run.call(bot.reload) }

  def waiting(**attributes)
    waiting_request(@instance, username: "u#{SecureRandom.hex(4)}", **attributes).tap { it.update_columns(awaiting_since: 5.minutes.ago) }
  end

  def react(request, action, by:)
    card = @bot.cards.find_by!(registration_request: request)
    @chat.interactions << Chat::Interaction.new(id: "$#{SecureRandom.hex(4)}", sender: by, action:, target: card.message_ids.first)
  end

  test "posts a waiting registration once" do
    request = waiting
    2.times { run_bot }

    assert_equal [ "New registration: @#{request.username}@alpha.example" ], @chat.told(:post).map(&:title)
    assert @bot.cards.sole.state_open?
  end

  test "leaves out what is new, unconfirmed, or was waiting before the bot" do
    waiting.update_columns(awaiting_since: 10.seconds.ago)
    waiting.update_columns(awaiting_since: 2.days.ago)
    waiting(confirmed: false)
    run_bot

    assert_empty @chat.told(:post)
  end

  # Cards aren't corrected, and "Flags: none" would be wrong a minute later.
  test "waits a while for the mail servers to be looked up" do
    request = waiting(email: "someone@mail.example")
    run_bot
    assert_empty @chat.told(:post)

    request.update_columns(email_mx_checked_at: Time.current)
    run_bot
    assert_equal 1, @chat.told(:post).size

    waiting(email: "other@mail.example").update_columns(awaiting_since: 11.minutes.ago)
    run_bot
    assert_match "not been checked yet", @chat.told(:post).last.notes.first
  end

  test "a wave counts before its mail servers are looked up" do
    (Chat::Run::MAX_WAITING + 1).times { waiting(email: "someone@mail.example") }
    run_bot

    assert_equal [ "21 new registrations are waiting, too many to post one by one." ], @chat.told(:announce)
  end

  test "finishes a card that a crash left without a message, under the same key" do
    request = waiting
    card = @bot.cards.create!(registration_request: request)
    run_bot

    assert_equal [ card.key("card") ], @chat.sent.keys
    assert card.reload.state_open?
  end

  # After restoring a backup, ids are given out again, but the chat process still
  # knows what it sent under them.
  test "never takes another card's message for its own" do
    id = @bot.cards.maximum(:id).to_i + 1000
    cards = [ 2.days.ago, Time.current ].map do |created_at|
      @bot.cards.create!(id:, created_at:, registration_request: waiting).tap do
        run_bot
        it.reload.delete
      end
    end

    assert_equal id, cards.map(&:id).uniq.sole
    assert_equal 2, cards.map { it.message_ids.first }.uniq.size
  end

  test "a few cards per round, and a wave only as a number" do
    5.times { waiting }
    run_bot
    assert_equal Chat::Run::CARDS_PER_RUN, @chat.told(:post).size

    (Chat::Run::MAX_WAITING + 1).times { waiting }
    2.times { run_bot }
    assert_equal Chat::Run::CARDS_PER_RUN, @chat.told(:post).size
    assert_equal [ "23 new registrations are waiting, too many to post one by one." ], @chat.told(:announce)
  end

  test "a linked moderator decides with their own token, and the card shows it" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    approve = stub_decision(@instance, id: request.mastodon_account_id)
      .with(headers: { "Authorization" => "Bearer token-blake" })
    react(request, "approve", by: "@b:example.org")
    run_bot

    assert_requested approve
    assert_equal moderators(:blake), request.reload.decision.moderator
    assert_equal [ "✅ @#{request.username}@alpha.example was approved by Blake." ], @chat.told(:close)
    assert_equal [ Chat::Card.url(request) ], @chat.links
    assert_empty @chat.told(:reply)
  end

  test "someone who hasn't linked can't decide" do
    request = waiting
    run_bot
    react(request, "approve", by: "@stranger:example.org")
    run_bot

    assert request.reload.pending?
    assert_match "first link your chat account", @chat.told(:reply).sole
  end

  test "neither can a moderator who would have to sign in or consent again" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:dana), as: "@d:example.org")
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    moderators(:blake).update!(consented_at: nil)
    react(request, "reject", by: "@d:example.org")
    react(request, "reject", by: "@b:example.org")
    run_bot

    assert request.reload.pending?
    assert_equal 2, @chat.told(:reply).grep(/sign in again/).size
  end

  test "a link on one bot is worth nothing on another instance's" do
    request = waiting
    run_bot
    other = create_chat_bot(instances(:beta), owner: "casey")
    link_chat_account(other, moderators(:casey), as: "@c:example.org")
    react(request, "approve", by: "@c:example.org")
    run_bot

    assert request.reload.pending?
  end

  test "reactions to anything but a card do nothing" do
    waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    card = @bot.cards.sole
    card.remember_message("$reply")
    @chat.interactions << Chat::Interaction.new(id: "$1", sender: "@b:example.org", action: "reject", target: "$reply")
    @chat.interactions << Chat::Interaction.new(id: "$2", sender: "@b:example.org", action: "reject", target: "$else")
    run_bot

    assert card.registration_request.reload.pending?
    assert_empty @chat.told(:reply)
  end

  # The answer may have got lost on its way, while people already react.
  test "a reaction to a card we never got the id of counts" do
    request = waiting
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    @chat.lose_answer(:post)
    run_bot
    assert_empty @bot.cards.sole.message_ids

    @chat.works_again
    approve = stub_decision(@instance, id: request.mastodon_account_id)
    @chat.interactions << Chat::Interaction.new(id: "$1", sender: "@b:example.org", action: "approve", target: "$#{@bot.cards.sole.key("card")}")
    run_bot

    assert_requested approve
    assert_equal 1, @chat.told(:post).size
  end

  test "an answer that doesn't get through is sent later, without deciding again" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    stub_request(:post, %r{/api/v1/admin/accounts/#{request.mastodon_account_id}/}).to_timeout
    react(request, "approve", by: "@b:example.org")
    @chat.fail_on(:reply, Chat::RateLimited.new(retry_after: 5.seconds))
    run_bot
    assert_equal [ "approve", moderators(:blake) ], request.reload.decision.then { [ it.action, it.moderator ] }

    # Someone else thinks otherwise before Mastodon is back.
    RegistrationRequests::Decide.call(request, moderator: moderators(:avery), action: "reject")
    @chat.works_again
    run_bot

    assert_equal [ "reject", moderators(:avery) ], request.reload.decision.then { [ it.action, it.moderator ] }
    assert_match "queued", @chat.told(:reply).sole
    run_bot
    assert_equal 1, @chat.told(:reply).size
    assert_empty @bot.reload.answers
  end

  # It may have been said before that, while we couldn't read it.
  test "a reaction doesn't overturn a decision that Mastodon has yet to hear of" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    stub_request(:post, %r{/api/v1/admin/accounts/#{request.mastodon_account_id}/}).to_timeout
    RegistrationRequests::Decide.call(request, moderator: moderators(:avery), action: "reject")
    react(request, "approve", by: "@b:example.org")
    run_bot

    assert_equal [ "reject", moderators(:avery) ], request.reload.decision.then { [ it.action, it.moderator ] }
    assert_equal "Avery already decided to reject this. Mastodon has yet to hear of it.", @chat.told(:reply).sole

    link_chat_account(@bot, moderators(:avery), as: "@a:example.org")
    react(request, "approve", by: "@a:example.org")
    run_bot
    assert_equal "You already decided to reject this. Mastodon has yet to hear of it.", @chat.told(:reply).last
  end

  test "a registration someone decided on already is not announced as new, unless that fails" do
    request = waiting
    decision = Decision.create!(registration_request: request, moderator: moderators(:avery), action: "approve", state: "pending")
    run_bot
    assert_empty @chat.told(:post)

    decision.update!(state: "failed")
    run_bot
    assert_equal 1, @chat.told(:post).size
  end

  # By a restart, say. Nobody tries any more, though it still says "pending".
  test "a decision that was cut off doesn't keep a registration from the room" do
    request = waiting
    Decision.create!(registration_request: request, moderator: moderators(:avery), action: "approve", state: "pending", updated_at: 2.days.ago)
    run_bot
    assert_equal 1, @chat.told(:post).size

    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    reject = stub_decision(@instance, id: request.mastodon_account_id, action: "reject")
    react(request, "reject", by: "@b:example.org")
    run_bot
    assert_requested reject
    assert request.reload.rejected?
  end

  # They'd see it on the web, and may have written to the applicant.
  test "a registration that a colleague has claimed is not decided from the chat" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    reject = stub_decision(@instance, id: request.mastodon_account_id, action: "reject")
    request.update!(claimed_by: moderators(:avery), claimed_at: 5.minutes.ago)
    react(request, "reject", by: "@b:example.org")
    run_bot

    assert_not_requested reject
    assert_match %r{A colleague has claimed this .*/requests/#{request.id}\z}, @chat.told(:reply).sole

    # A forgotten claim, or one's own, stands in nobody's way.
    request.update!(claimed_at: 1.day.ago)
    react(request, "reject", by: "@b:example.org")
    run_bot
    assert_requested reject
    assert request.reload.rejected?
  end

  test "says so when a decision made here fails in the end" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    stub_request(:post, %r{/api/v1/admin/accounts/#{request.mastodon_account_id}/}).to_timeout
    react(request, "approve", by: "@b:example.org")
    2.times { run_bot }
    assert_empty @chat.told(:announce)

    request.reload.decision.update!(state: "failed", error_message: "Gave up after 6 attempts.")
    @chat.fail_on(:announce, Chat::RateLimited.new)
    run_bot
    @chat.works_again
    2.times { run_bot }
    assert_equal [ "⚠️ @#{request.username}@alpha.example could not be approved: Gave up after 6 attempts." ], @chat.told(:announce)
    assert_equal 3, @bot.cards.sole.message_ids.size
  end

  test "one message nobody foresaw doesn't hold up the others" do
    odd, other = waiting, waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    stub_request(:post, %r{/api/v1/admin/accounts/#{odd.mastodon_account_id}/}).to_raise(RuntimeError)
    approve = stub_decision(@instance, id: other.mastodon_account_id)
    react(odd, "approve", by: "@b:example.org")
    react(other, "approve", by: "@b:example.org")
    assert_error_reported(RuntimeError) { run_bot }

    assert_requested approve
    assert_match "Something went wrong", @chat.told(:reply).sole
  end

  test "Mastodon failing while we ask why it refused is like Mastodon failing" do
    request = waiting
    run_bot
    link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    stub_request(:post, %r{/api/v1/admin/accounts/#{request.mastodon_account_id}/}).to_return(status: 403, body: "{}")
    stub_request(:get, %r{/api/v1/admin/accounts/#{request.mastodon_account_id}\z}).to_return(status: 503)
    react(request, "approve", by: "@b:example.org")

    assert_enqueued_with(job: PushDecisionJob) { run_bot }
    assert_match "queued", @chat.told(:reply).sole
  end

  test "says when it doesn't understand, but only while there is something to decide" do
    request = waiting
    run_bot
    react(request, "unclear", by: "@stranger:example.org")
    run_bot

    assert request.reload.pending?
    assert_match "I didn't understand that. React with ✅ or 👍", @chat.told(:reply).sole

    request.update!(status: "rejected_elsewhere")
    run_bot
    react(request, "unclear", by: "@stranger:example.org")
    run_bot
    assert_equal 1, @chat.told(:reply).size
  end

  test "closes the card of a request decided anywhere else" do
    request = waiting
    run_bot
    request.update!(status: "rejected_elsewhere")
    2.times { run_bot }

    assert_equal [ "❌ @#{request.username}@alpha.example was rejected directly in Mastodon." ], @chat.told(:close)
  end

  # Mastodon listed it again, so what we said of it was wrong (SyncInstanceJob).
  test "a request that is back in the queue is posted again, and the old message goes" do
    request = waiting
    run_bot
    request.update!(status: "rejected_elsewhere")
    run_bot
    card = @bot.cards.sole
    request.update!(status: "pending")
    travel 2.minutes
    run_bot

    assert_equal card.message_ids, @chat.removed
    assert_equal 2, @chat.told(:post).size
    request.update!(status: "approved_elsewhere")
    run_bot
    assert_match "approved directly", @chat.told(:close).last
  end

  test "a card left unfinished is not posted once nobody needs it" do
    request = waiting
    card = @bot.cards.create!(registration_request: request)
    request.update!(status: "approved_elsewhere")
    run_bot

    assert_empty @chat.told(:post)
    assert_equal [ "$#{card.key("card")}" ], @chat.removed
  end

  test "one message the service won't take doesn't hold up the others" do
    request = waiting
    run_bot
    request.update!(status: "approved_elsewhere")
    @chat.fail_on(:close, Chat::Unprocessable.new("Unknown event."))
    waiting
    run_bot

    assert @bot.cards.find_by(registration_request: request).state_closed?
    assert_equal 2, @chat.told(:post).size
    assert_nil @bot.reload.last_error
  end

  test "new registrations don't wait for old ones to be deleted" do
    request = waiting
    run_bot
    request.purge!
    waiting
    @chat.fail_on(:remove, Chat::RateLimited.new(retry_after: 5.seconds))
    run_bot

    assert_equal 2, @chat.told(:post).size
  end

  test "a wave announced twice is the same message" do
    (Chat::Run::MAX_WAITING + 1).times { waiting }
    @chat.lose_answer(:announce)
    run_bot
    @chat.works_again
    waiting.update_columns(awaiting_since: 2.minutes.ago)
    run_bot

    assert_equal 1, @chat.told(:announce).size
  end

  test "a registration purged while its wave is being announced" do
    requests = Array.new(Chat::Run::MAX_WAITING + 1) { waiting }
    original = @chat.method(:announce)
    @chat.define_singleton_method(:announce) { |*args, **options| requests.first.purge!; original.call(*args, **options) }
    run_bot

    assert_nil @bot.reload.last_error
    assert_equal Chat::Run::MAX_WAITING, @bot.cards.state_summarised.count
  end

  test "removes every message about a purged request, also while paused" do
    request = waiting
    run_bot
    react(request, "approve", by: "@stranger:example.org")
    run_bot
    ids = @bot.cards.sole.message_ids
    assert_equal 2, ids.size

    request.purge!
    @bot.update!(enabled: false)
    assert_includes ChatBot.with_removals, @bot
    run_bot

    assert_equal ids, @chat.removed
    assert_empty @bot.cards.reload
  end

  # Its room may have become public: all the more reason.
  test "a stopped bot and one without access still delete, and keep to what stopped them" do
    request = waiting
    run_bot
    request.purge!
    @bot.halt!("Anyone can read this room.")
    @instance.update!(status: "revoked")
    assert_includes ChatBot.with_removals, @bot
    assert_not_includes ChatBot.due, @bot.reload

    run_bot
    assert_equal 1, @chat.removed.size
    assert_equal "Anyone can read this room.", @bot.reload.last_error
    assert @bot.halted?
  end

  test "a request purged while its card was being posted" do
    request = waiting
    card = @bot.cards.create!(registration_request: request)
    request.purge!
    run_bot

    assert_equal [ "$#{card.key("card")}" ], @chat.removed
    assert_empty @chat.told(:post)
  end

  test "backs off when the service is down, and recovers" do
    @chat.fail_on(:poll, Chat::Unavailable.new("Down."))
    2.times { run_bot }
    assert_equal 2, @bot.reload.consecutive_failures
    assert_not_includes ChatBot.due, @bot
    assert_operator @bot.next_run_at, :<=, ChatBot::MAX_BACKOFF.from_now

    @chat.works_again
    run_bot
    assert_nil @bot.reload.last_error
    assert_includes ChatBot.due, @bot
  end

  # It isn't someone else's server that needs a rest, and nobody should have to
  # wait minutes after a restart of it.
  test "looks again soon for a chat process that isn't there" do
    @chat.fail_on(:poll, Chat::ProcessMissing.new(ChatProcess::NOT_RUNNING))
    5.times { run_bot }
    assert_equal 5, @bot.reload.consecutive_failures
    assert_operator @bot.next_run_at, :<=, Chat::Run::PROCESS_MISSING_WAIT.from_now
    assert_equal ChatProcess::NOT_RUNNING, @bot.last_error
  end

  test "a service that takes forever to say what's new is one that is down" do
    @chat.define_singleton_method(:poll) { |_| sleep 1 }
    stub_const(Chat::Run, :BUDGET, 0.05) { run_bot }

    assert_match "too long", @bot.reload.last_error
    assert_equal 1, @bot.consecutive_failures
  end

  test "waits as long as it is asked to" do
    @chat.fail_on(:poll, Chat::RateLimited.new(retry_after: 90.seconds))
    freeze_time do
      run_bot
      assert_equal 90.seconds.from_now, @bot.reload.next_run_at
      assert_nil @bot.last_error
    end
  end

  test "stops when refused" do
    @chat.fail_on(:poll, Chat::Refused.new("No such token."))
    run_bot

    assert @bot.reload.halted?
    assert_not_includes ChatBot.active, @bot
  end

  test "doesn't stop again over what the owner fixed in the meantime" do
    @bot.cards.create!(registration_request: nil, message_ids: [ "$1" ], state: "closed")
    @bot.halt!("Not in the room.")
    running = ChatBot.find(@bot.id)
    @bot.tap(&:start_afresh).save!
    @chat.fail_on(:remove, Chat::Refused.new("Not in the room."))
    with_adapter(@chat) { Chat::Run.call(running) }

    refute @bot.reload.halted?
  end

  test "an account that was signed out silences all its bots, and they start afresh when it is back" do
    other = create_chat_bot(room: "!2:x")
    @chat.fail_on(:poll, Chat::SignedOut.new("Signed out."))
    run_bot

    assert @bot.chat_account.reload.signed_out?
    refute @bot.reload.halted?
    assert_empty ChatBot.active.where(id: [ @bot, other ])

    travel 1.hour
    @bot.chat_account.signed_in_again!
    assert_equal 2, ChatBot.active.where(id: [ @bot, other ]).count
    assert_operator @bot.reload.announce_from, :>, 1.minute.ago
    assert_nil @bot.cursor
  end

  test "our own mistakes make the job fail, but not every few seconds" do
    @chat.fail_on(:poll, ArgumentError.new("string contains null byte"))

    assert_raises(ArgumentError) { run_bot }
    assert_equal 1, @bot.reload.consecutive_failures
    assert_not_includes ChatBot.due, @bot
  end

  test "a slow service gets its turn less often" do
    freeze_time do
      @bot.rest!(1.2)
      assert_nil @bot.next_run_at
      @bot.rest!(30)
      assert_equal 2.minutes.from_now, @bot.next_run_at
      @bot.slow_down!(1.hour)
      @bot.rest!(30)
      assert_equal 1.hour.from_now, @bot.next_run_at
    end
  end

  test "a round that takes too long leaves the rest for the next one" do
    request = waiting
    waiting
    stub_const(Chat::Run, :BUDGET, 0) { run_bot }
    assert_equal 1, @chat.told(:post).size

    react(request, "approve", by: "@stranger:example.org")
    react(request, "reject", by: "@stranger:example.org")
    stub_const(Chat::Run, :BUDGET, 0) { run_bot }
    assert_equal 1, @chat.told(:reply).size
    run_bot
    assert_equal 2, @chat.told(:reply).size
  end

  # The owner was gone from the DNS record, say.
  test "what was said while a bot had nothing to do is not acted on" do
    @bot.update_columns(cursor: "ancient", checked_at: 3.weeks.ago)
    run_bot

    assert_equal [ nil ], @chat.polled
  end

  test "a failed round keeps its place in the room" do
    @bot.update_columns(cursor: "before")
    @chat.interactions << Chat::Interaction.new(id: "$1", sender: "@x:y", action: "link", code: [ @bot.id, "NOPE" ])
    @chat.fail_on(:reply, Chat::Unavailable.new("Down."))
    run_bot

    assert_equal "before", @bot.reload.cursor
  end

  test "runs only for an admitted instance whose owner is a moderator there" do
    waiting
    { "an owner" => -> { }, "another case" => -> { @instance.update!(owner_username: "AVERY") } }.each do |name, change|
      change.call
      assert_includes ChatBot.active, @bot, name
      assert @bot.reload.active?, name
    end

    { "nobody" => -> { @instance.update!(owner_username: nil) },
      "someone who never signed in" => -> { @instance.update!(owner_username: "stranger") },
      "a moderator of another instance" => -> { @instance.update!(owner_username: moderators(:casey).username) },
      "someone who lost the role" => -> { @instance.update!(owner_username: "avery") && moderators(:avery).invalidate_token! },
      "someone who declined" => -> { @instance.update!(owner_username: "blake") && moderators(:blake).update!(consented_at: nil) } }.each do |name, change|
      change.call
      assert_not_includes ChatBot.active, @bot, name
      refute @bot.reload.active?, name
      run_bot
      assert_empty @chat.told(:post), name
    end
  end

  test "linking: the code works once, in its bot, until it expires" do
    moderator = moderators(:blake)
    code = @bot.identities.create!(moderator:).issue_code!
    post = lambda do |text, sender: "@b:example.org"|
      @chat.interactions << Chat::Interaction.from_text(text, id: "$#{SecureRandom.hex(4)}", sender:, target: nil)
      run_bot
    end

    post.("link #{@bot.id + 1}-#{code.split("-").last}")
    assert_empty @chat.told(:reply)

    post.("link #{code.downcase}")
    assert_equal "@b:example.org", @bot.identities.sole.external_id
    assert_equal "Linked. You can now approve and reject here.", @chat.told(:reply).sole

    post.("link #{code}", sender: "@thief:example.org")
    assert_equal "@b:example.org", @bot.identities.sole.external_id
    assert_match "not valid any more", @chat.told(:reply).last

    expired = @bot.identities.sole.issue_code!
    travel ChatIdentity::CODE_TTL + 1.second
    post.("link #{expired}", sender: "@new:example.org")
    assert_equal "@b:example.org", @bot.identities.sole.external_id
  end

  test "the page that shows the code updates, also when the same account is linked again" do
    identity = link_chat_account(@bot, moderators(:blake), as: "@b:example.org")
    code = identity.issue_code!

    assert_enqueued_with(job: Turbo::Streams::BroadcastStreamJob) do
      ChatIdentity.redeem(@bot, code.split("-").last, external_id: "@b:example.org")
    end
  end

  test "linking an account that another moderator had moves it" do
    link_chat_account(@bot, moderators(:avery), as: "@shared:example.org")
    code = @bot.identities.create!(moderator: moderators(:blake)).issue_code!
    ChatIdentity.redeem(@bot, code.split("-").last, external_id: "@shared:example.org")

    assert_equal moderators(:blake), @bot.identities.sole.moderator
  end

  test "forgetting a moderator unlinks them, and starting over drops the bots" do
    link_chat_account(@bot, moderators(:blake))
    moderators(:blake).forget!
    assert_empty @bot.identities.reload

    link_chat_account(@bot, moderators(:avery))
    @instance.forget_contents!
    refute ChatBot.exists?(@bot.id)
  end
end
