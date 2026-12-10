require "test_helper"

class Flags::ContactListingTest < ActiveSupport::TestCase
  setup { @request = registration_requests(:pending_alpha) }

  def flag_for(reason)
    @request.update!(invite_request: reason)
    @request.recompute_flags!
    @request.reload.flags.find_by(rule: "contact_listing")
  end

  test "a business listing pasted as the reason is flagged, naming what it holds" do
    flag = flag_for(<<~TEXT)
      Website: https://tylekeo88.example/
      Địa Chỉ: 1 Khu Phố 3, Thống Nhất, Biên Hòa, Đồng Nai, Việt Nam
      Hotline: 0901 345 345
      Email: tylekeo88@gmail.com
      Hashtags, tag: #keonhacai #tylekeo #soikeobongda
    TEXT

    assert_equal "warning", flag.severity
    assert_equal %w[link email phone hashtag], flag.details["kinds"]
    assert_equal [ "tylekeo88@gmail.com" ], flag.details["other_emails"]
  end

  test "the applicant's own address is not reported as a different one" do
    flag = flag_for("Call +49 30 1234 5678, mail ROWAN@fastmail.com or see https://rowan.example")

    assert_equal %w[link email phone], flag.details["kinds"]
    assert_empty flag.details["other_emails"]
  end

  test "an ordinary reason with a link or a hashtag is not flagged" do
    assert_nil flag_for("I'm a photographer, my portfolio is at https://rowan.example and I post #photography a lot.")
  end

  test "numbers in links, dates and lists of years are not read as phone numbers" do
    assert_nil flag_for("See https://example.com/posts/123456789012 from 2025-12-10. #fediverse")
    assert_nil flag_for("Here since 2019\n2020 2021 I posted at https://x.example #art")
    assert_nil flag_for("I went to FOSDEM 2019 2020 2021 and blog at https://x.example #fosdem")
  end

  test "code and HTML entities are not read as hashtags" do
    assert_nil flag_for("I write C# and like &#39;quotes&#39;. Site https://x.example, mail a@b.example")
  end

  test "a Mastodon handle is not an email address" do
    assert_nil flag_for("I'm @alice@mastodon.social, moving over. Blog: https://alice.example #photography")
  end

  test "two phone numbers side by side still count as a phone number" do
    flag = flag_for("Hotline: 0901 345 345 - 0902 111 222. Site https://spam.example #keo")

    assert_equal %w[link phone hashtag], flag.details["kinds"]
  end

  test "the applicant's own mailbox written another way is not a different email" do
    @request.update!(email: "Ju.les+alpha@gmail.com")
    flag = flag_for("Mail jules@gmail.com, call 0901 345 345, see https://jules.example")

    assert_empty flag.details["other_emails"]
  end
end
