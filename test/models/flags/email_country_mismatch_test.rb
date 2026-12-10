require "test_helper"

class Flags::EmailCountryMismatchTest < ActiveSupport::TestCase
  setup { @request = registration_requests(:pending_alpha) }

  def flag_for(email:, ip_country:, ip_relay: nil)
    @request.update!(email:, ip_country:, ip_relay:)
    @request.recompute_flags!
    @request.reload.flags.find_by(rule: "email_country_mismatch")
  end

  test "a country's address used from another country is noted, as info" do
    flag = flag_for(email: "s2501778@edu.moe.om", ip_country: "VN")

    assert_equal "info", flag.severity
    assert_equal({ "email_country" => "OM", "ip_country" => "VN", "tld" => "om" }, flag.details)
  end

  test ".uk counts as the United Kingdom" do
    assert_nil flag_for(email: "someone@example.co.uk", ip_country: "GB")
  end

  test "the same country, generic domains and country domains sold as generic raise nothing" do
    assert_nil flag_for(email: "someone@example.de", ip_country: "de")
    assert_nil flag_for(email: "someone@fastmail.com", ip_country: "VN")
    assert_nil flag_for(email: "someone@example.io", ip_country: "VN")
    assert_nil flag_for(email: "someone@example.eu", ip_country: "VN")
  end

  test "nothing without a country, or behind a relay" do
    assert_nil flag_for(email: "someone@example.de", ip_country: nil)
    assert_nil flag_for(email: "someone@example.de", ip_country: "EU")
    assert_nil flag_for(email: "someone@example.de", ip_country: "US", ip_relay: "tor")
  end
end
