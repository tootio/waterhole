require "test_helper"

class ChatNewsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    ENV["WATERHOLE_CHAT_KEY"] = "0123456789abcdef0123456789abcdef"
  end

  teardown { %w[WATERHOLE_CHAT_BOTS WATERHOLE_CHAT_KEY].each { ENV.delete(it) } }

  def tell(news, secret: ChatProcess.news_secret)
    post "/internal/chat/news", params: news, as: :json, headers: { "Authorization" => "Bearer #{secret}" }
  end

  test "sends the right bot or account to look" do
    bot = create_chat_bot
    assert_enqueued_with(job: RunChatBotJob, args: [ bot ]) { tell({ channel: bot.channel_id }) }
    assert_response :no_content
    assert_enqueued_with(job: CheckChatAccountJob, args: [ bot.chat_account ]) { tell({ account: bot.chat_account.remote_id }) }
  end

  test "a bot that was thrown out of its room looks at that first" do
    bot = create_chat_bot
    tell({ channel: bot.channel_id })
    assert bot.reload.checked_at
    assert_enqueued_with(job: RunChatBotJob, args: [ bot ]) { tell({ channel: bot.channel_id, lost: true }) }
    assert_nil bot.reload.checked_at
  end

  test "a bot that has been asked to wait does" do
    bot = create_chat_bot(next_run_at: 1.minute.from_now)
    assert_no_enqueued_jobs { tell({ channel: bot.channel_id }) }
    assert_no_enqueued_jobs { tell({ channel: SecureRandom.uuid }) }
    assert_response :no_content
  end

  test "what isn't an id finds nothing, not the bots without one" do
    create_chat_bot(room: nil)
    assert_no_enqueued_jobs do
      [ 1, "", "x", nil ].each { tell({ channel: it }) && tell({ account: it }) }
    end
    assert_response :no_content
  end

  test "only the chat process may" do
    bot = create_chat_bot
    assert_no_enqueued_jobs do
      tell({ channel: bot.channel_id }, secret: "guess")
      assert_response :forbidden
      tell({ channel: bot.channel_id }, secret: "")
      assert_response :forbidden
      ENV.delete("WATERHOLE_CHAT_KEY")
      tell({ channel: bot.channel_id }, secret: "")
      assert_response :forbidden
    end
  end
end
