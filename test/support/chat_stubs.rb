module ChatStubs
  # Chat bots are the operator's choice; the suite runs without, like a
  # deployment that never heard of them.
  def with_chat_bots
    previous = ENV["WATERHOLE_CHAT_BOTS"]
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    yield
  ensure
    ENV["WATERHOLE_CHAT_BOTS"] = previous
  end

  # /api/v2/instance, as far as the contact account goes.
  def stub_contact_account(domain, username)
    stub_request(:get, "https://#{domain}/api/v2/instance").to_return(status: 200,
      body: { domain:, contact: { email: "", account: username && { username:, acct: username } } }.to_json,
      headers: { "Content-Type" => "application/json" })
  end
end
