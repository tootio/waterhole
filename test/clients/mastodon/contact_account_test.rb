require "test_helper"

class Mastodon::ContactAccountTest < ActiveSupport::TestCase
  URL = "https://newcomer.example/api/v2/instance"

  def username(domain = "newcomer.example") = Mastodon::ContactAccount.username(domain)

  test "reads the contact account" do
    stub_contact_account("newcomer.example", "hosting")
    assert_equal "hosting", username
  end

  test "an instance without one has none" do
    stub_contact_account("newcomer.example", nil)
    assert_nil username
  end

  test "whatever else the server answers is no account, never an error" do
    [ "<html>", "[]", "[1]", "null", '"text"', "{\"contact\":\"x\"}", "{\"contact\":{\"account\":[]}}",
      "{\"contact\":{\"account\":{\"username\":{\"a\":1}}}}",
      "{\"contact\":{\"account\":{\"username\":\"x; signals=on\"}}}", "\xff\xfe", "" ].each do |body|
      stub_request(:get, URL).to_return(status: 200, body:)
      assert_nil username, body.inspect
    end
  end

  test "failures and redirects are not followed up" do
    [ { status: 404 }, { status: 500 }, { status: 302, headers: { "Location" => "https://elsewhere.example/" } } ].each do |answer|
      stub = stub_request(:get, URL).to_return(answer)
      assert_nil username
      assert_requested stub, times: 1
      WebMock.reset!
    end

    stub_request(:get, URL).to_timeout
    assert_nil username
  end

  test "an oversized answer is abandoned" do
    stub_request(:get, URL).to_return(status: 200, body: "{\"contact\":{\"account\":{\"username\":\"a\"}},\"x\":\"#{"y" * Mastodon::ContactAccount::MAX_BYTES}\"}")
    assert_nil username
  end

  test "something that is not a domain is never contacted" do
    [ "localhost", "", nil, "a.example/path", "a.example?x=" ].each { assert_nil username(it) }
  end

  test "the answer is remembered, a missing one too" do
    original, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    stub = stub_request(:get, URL).to_return(status: 404)
    2.times { assert_nil username }
    assert_requested stub, times: 1
  ensure
    Rails.cache = original
  end
end
