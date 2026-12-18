require "test_helper"

# Over a real socket: what matters is that the two processes understand each other.
class ChatProcessTest < ActiveSupport::TestCase
  setup do
    # Short, since a socket's path may only be about 100 characters long.
    @dir = Dir.mktmpdir("wh")
    @socket = File.join(@dir, "chat.sock")
    ENV["WATERHOLE_CHAT_SOCKET"] = @socket
  end

  teardown do
    @thread&.kill
    ENV.delete("WATERHOLE_CHAT_SOCKET")
    FileUtils.remove_entry(@dir)
  end

  # Answers one request with this, and keeps what it was asked.
  def serve(answer)
    server = UNIXServer.new(@socket)
    @thread = Thread.new do
      client = server.accept
      head = +""
      head << client.gets until head.end_with?("\r\n\r\n")
      @asked = [ head.lines.first.strip, client.read(head[/content-length: (\d+)/i, 1].to_i) ]
      client << answer
      client.close
    end
  end

  def http(status, body) = "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"

  def error_from
    yield
    nil
  rescue => e
    e
  ensure
    @thread&.join(5)
  end

  test "sends and returns JSON" do
    serve http(200, { id: "$ö" }.to_json)

    assert_equal "$ö", ChatProcess.new.send_message(7, key: "k", text: "Grüße", url: "")
    assert_equal "POST /v1/channels/7/messages HTTP/1.1", @asked.first
    assert_equal({ "key" => "k", "text" => "Grüße", "url" => "" }, JSON.parse(@asked.last))
  end

  test "a message is deleted by what the body says" do
    serve http(200, "{}")
    ChatProcess.new.remove_message(7, "$a/b", key: "k")

    assert_equal "DELETE /v1/channels/7/messages HTTP/1.1", @asked.first
    assert_equal({ "key" => "k", "id" => "$a/b" }, JSON.parse(@asked.last))
  end

  test "its errors are the ones everyone here knows" do
    { "refused" => Chat::Refused, "signed_out" => Chat::SignedOut, "unavailable" => Chat::Unavailable, "not_found" => Chat::Unavailable,
      "unprocessable" => Chat::Unprocessable, "something_new" => Chat::Unavailable }.each do |kind, expected|
      serve http(422, { error: kind, message: "Because." }.to_json)
      error = error_from { ChatProcess.new.health }
      assert_instance_of expected, error
      assert_equal "Because.", error.message
      File.delete(@socket)
    end

    serve http(422, { error: "rate_limited", message: "Slow down.", retry_after: 5 }.to_json)
    assert_equal 5.seconds, error_from { ChatProcess.new.health }.retry_after
  end

  test "a request it doesn't understand is our mistake" do
    serve http(400, { error: "bad_request", message: "No." }.to_json)
    assert_instance_of ArgumentError, error_from { ChatProcess.new.health }
  end

  test "says so when it isn't running, or dies on the way" do
    missing = error_from { ChatProcess.new.health }
    assert_instance_of Chat::ProcessMissing, missing
    assert_match(/not running/, missing.message)

    serve "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{"
    assert_instance_of Chat::Unavailable, error_from { ChatProcess.new.health }
    File.delete(@socket)

    serve ""
    assert_instance_of Chat::Unavailable, error_from { ChatProcess.new.health }
  end

  test "doesn't wait forever" do
    serve(http(200, "{}").then { "HTTP/1.1 200 OK\r\n" })
    @thread.kill
    File.delete(@socket)
    server = UNIXServer.new(@socket)
    error = stub_const(ChatProcess, :TIMEOUT, 0.1) { error_from { ChatProcess.new.health } }

    assert_match(/too long/, error.message)
  ensure
    server&.close
  end

  # The same value is in chat/store/store_test.go.
  test "derives the secret as the chat process does" do
    ENV["WATERHOLE_CHAT_KEY"] = "0123456789abcdef0123456789abcdef"
    assert_equal NEWS_SECRET, ChatProcess.news_secret
    ENV.delete("WATERHOLE_CHAT_KEY")
    assert_nil ChatProcess.news_secret
  ensure
    ENV.delete("WATERHOLE_CHAT_KEY")
  end
  NEWS_SECRET = "7249928a250fe379d0110e3d6827d1140455b592fd0f1e2cd1e81ebb3ccb880e"
end
