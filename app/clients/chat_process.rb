# The process that does all communication with chat services (chat/, in Go), over
# its unix socket. It answers in JSON, and its errors become those of app/models/chat.rb.
class ChatProcess
  # It gives up on a chat service a little earlier (chat/api), and says so.
  TIMEOUT = 30 # seconds

  NOT_RUNNING = "Waterhole's chat process is not running. Its operator has to start it.".freeze

  ERRORS = {
    "refused" => Chat::Refused,
    "signed_out" => Chat::SignedOut,
    "unavailable" => Chat::Unavailable,
    "not_found" => Chat::Unavailable,
    "unprocessable" => Chat::Unprocessable
  }.freeze

  class << self
    def socket_path = ENV["WATERHOLE_CHAT_SOCKET"].presence || Rails.root.join("tmp/chat/chat.sock").to_s

    # What it proves itself with when it tells us something
    # (Internal::ChatNewsController). Derived the same way in chat/store/secrets.go.
    def news_secret
      key = Waterhole::Deployment.chat_key or return
      OpenSSL::KDF.hkdf(key, salt: "", info: "waterhole chat news", length: 32, hash: "SHA256").unpack1("H*")
    end
  end

  # --- signing in --------------------------------------------------------------

  # Without redirect_uri, for someone without a browser that could come back to us.
  # account: to sign in that one again.
  def begin_login(provider:, server: nil, redirect_uri: nil, account: nil)
    request(:post, "logins", { provider:, server:, redirect_uri:, account: }.compact)
  end

  # answer: what the sign-in came back with. Returns the account's name, or nil
  # while it is still waiting for someone.
  def finish_login(id, **answer) = request(:post, "logins/#{e(id)}/finish", answer)["name"]
  def confirm_login(id) = request(:post, "logins/#{e(id)}/confirm")
  def cancel_login(id) = request(:delete, "logins/#{e(id)}")

  # --- accounts ----------------------------------------------------------------

  def account(id) = request(:get, "accounts/#{id}")
  def remove_account(id) = request(:delete, "accounts/#{id}")

  # Accepts invitations to rooms until then.
  def expect_invitations(id, until_time) = request(:put, "accounts/#{id}/expecting", until: until_time.utc.iso8601)

  # Codes posted in rooms that aren't connected: [ events, number of the last ].
  def codes(id, after:) = events("accounts/#{id}/events", after)
  def answer(id, key:, room:, to:, text:) = request(:post, "accounts/#{id}/answers", key:, room:, to:, text:)
  def connect(id, room:) = request(:post, "accounts/#{id}/channels", room:)

  # --- channels ----------------------------------------------------------------

  def channel(id) = request(:get, "channels/#{id}")

  # after: nil means from now on.
  def channel_events(id, after:) = events("channels/#{id}/events", after)
  def send_message(id, key:, **message) = request(:post, "channels/#{id}/messages", key:, **message)["id"]
  def edit_message(id, message_id, text, url:, key:) = request(:put, "channels/#{id}/messages", key:, id: message_id, text:, url:)["id"]
  def remove_message(id, message_id, key:) = request(:delete, "channels/#{id}/messages", key:, id: message_id)

  # What we still have. It drops the rest.
  def inventory(accounts:, channels:) = request(:put, "inventory", accounts:, channels:)

  def health = request(:get, "health")

  private

  def events(path, after)
    answer = request(:get, after ? "#{path}?after=#{Integer(after)}" : path)
    [ answer["events"] || [], answer["last"] ]
  end

  def request(verb, path, body = nil)
    status, answer = exchange(verb, "/v1/#{path}", body)
    return answer if status == 200

    message = answer["message"].presence || "Something went wrong in the chat process."
    raise Chat::RateLimited.new(message, retry_after: answer["retry_after"]&.seconds) if answer["error"] == "rate_limited"
    # Ours to fix.
    raise ArgumentError, "The chat process did not understand #{verb} #{path.split("/").first}" if status == 400

    raise ERRORS.fetch(answer["error"], Chat::Unavailable), message
  end

  def exchange(verb, path, body)
    UNIXSocket.open(self.class.socket_path) do |socket|
      io = Net::BufferedIO.new(socket, read_timeout: TIMEOUT, write_timeout: TIMEOUT)
      request = Net::HTTP.const_get(verb.to_s.capitalize).new(path, "Host" => "chat", "Content-Type" => "application/json", "Connection" => "close")
      request.body = (body || {}).to_json unless verb == :get
      request.exec(io, "1.1", path)
      response = Net::HTTPResponse.read_new(io)
      response.reading_body(io, true) { response.body }
      [ response.code.to_i, JSON.parse(response.body) ]
    end
  rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::EACCES
    raise Chat::ProcessMissing, NOT_RUNNING
  rescue Timeout::Error
    raise Chat::Unavailable, "Waterhole's chat process took too long to answer."
  rescue SystemCallError, IOError, JSON::ParserError, Net::HTTPBadResponse
    raise Chat::Unavailable, "Waterhole's chat process stopped in the middle of an answer."
  end

  def e(text) = ERB::Util.url_encode(text)
end
