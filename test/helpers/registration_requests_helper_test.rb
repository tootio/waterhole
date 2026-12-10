require "test_helper"

class RegistrationRequestsHelperTest < ActionView::TestCase
  # The views have every helper; the link styling comes from this one.
  include ButtonHelper

  # The phrase is rendered server-side so it is right without JavaScript; the
  # machine-readable datetime is what lets the browser keep it right.
  test "a past time reads as ago, and carries the instant it means" do
    time = 3.hours.ago
    html = relative_time(time)

    assert_includes html, "3 hours ago"
    assert_includes html, %(datetime="#{time.iso8601}")
    assert_includes html, %(data-controller="relative-time")
  end

  test "a deadline reads as a deadline rather than as elapsed time" do
    assert_includes relative_time(6.days.from_now), "in 6 days"
  end

  test "no time is a dash, not an empty element" do
    assert_equal "<span>—</span>", relative_time(nil)
  end

  test "a template mailto link is percent-encoded, with CRLF line breaks" do
    define_singleton_method(:current_moderator) { moderators(:avery) }
    template = EmailTemplate.new(name: "Ask", subject: "Q&A? {{username}}", body: "Line one\nLine + two")

    assert_equal "mailto:rowan@fastmail.com?subject=Q%26A%3F%20rowan&body=Line%20one%0D%0ALine%20%2B%20two",
      template_mailto(template, registration_requests(:pending_alpha))
  end

  test "a template without a subject leaves the subject out" do
    define_singleton_method(:current_moderator) { moderators(:avery) }
    template = EmailTemplate.new(name: "Ask", subject: "", body: "Hi")

    assert_equal "mailto:rowan@fastmail.com?body=Hi", template_mailto(template, registration_requests(:pending_alpha))
  end

  test "network research links cover the address, its AS and its country" do
    request = RegistrationRequest.new(ip: "203.0.113.5", ip_asn: 64500, ip_country: "DE")
    links = network_research_links(request)

    assert_equal [ "203.0.113.5", "AS64500", "Germany" ], links.keys
    assert_includes links["203.0.113.5"], [ "AbuseIPDB", "https://www.abuseipdb.com/check/203.0.113.5" ]
    assert_includes links["AS64500"], [ "bgp.tools", "https://bgp.tools/as/64500" ]
  end

  test "email domain research links start with the disposable-domain databases" do
    links = email_domain_research_links(RegistrationRequest.new(email_domain: "inqdryer.com"))

    assert_equal [ "check-mail.org", "https://check-mail.org/domain/inqdryer.com/" ], links.first
    assert_includes links, [ "Registration date (who.is)", "https://who.is/whois/inqdryer.com" ]
    assert links.all? { |_, url| url.start_with?("https://") && url.include?("inqdryer.com") }
  end

  test "a join reason is searched for as a quoted phrase on each engine, Google first" do
    request = RegistrationRequest.new(invite_request: "I mostly shoot abandoned railway stations & brutalist housing estates.")
    links = reason_search_links(request)
    phrase = "I mostly shoot abandoned railway stations & brutalist housing estates"

    assert_equal [ phrase ], links.keys
    query = "%22I%20mostly%20shoot%20abandoned%20railway%20stations%20%26%20brutalist%20housing%20estates%22"
    assert_equal [ "Google", "https://www.google.com/search?q=#{query}&udm=14" ], links[phrase].first
    assert_equal %w[Google Bing DuckDuckGo Brave\ Search Startpage Yandex], links[phrase].map(&:first)
  end

  test "reason searches leave out AI answers where the engine allows it" do
    links = reason_search_links(RegistrationRequest.new(invite_request: "I mostly shoot abandoned railway stations and brutalist housing estates.")).values.first.to_h

    assert_includes links["Google"], "&udm=14"
    assert links["Bing"].end_with?("%22%20-ai")
    assert links["DuckDuckGo"].start_with?("https://noai.duckduckgo.com/?q=%22")
    assert_includes links["Brave Search"], "&summary=0"
  end

  test "a reason with nothing distinctive gets no search links" do
    assert_empty reason_search_links(RegistrationRequest.new(invite_request: "I want to join"))
  end

  test "a similar reason's matches link to their requests, rejected ones marked" do
    html = to_sentence(similar_reason_matches("requests" => [
      { "id" => 7, "username" => "zobanyh", "rejected" => true },
      { "id" => 8, "username" => "<b>x</b>", "rejected" => false }
    ]))

    assert_includes html, %(href="#{registration_request_path(7)}")
    assert_includes html, ">@zobanyh</a> – rejected"
    assert_includes html, "@&lt;b&gt;x&lt;/b&gt;</a>"
  end

  test "a similar reason flag from before the links names usernames only" do
    assert_equal [ "@zobanyh" ], similar_reason_matches("usernames" => [ "zobanyh" ])
  end

  test "a malformed email domain never lands in a research link" do
    assert_empty email_domain_research_links(RegistrationRequest.new(email_domain: "evil.com/../../x?y"))
    assert_empty email_domain_research_links(RegistrationRequest.new(email_domain: nil))
  end

  test "a malformed address never lands in a research link" do
    request = RegistrationRequest.new(ip: "203.0.113.5/../../evil", ip_country: "de<")

    assert_empty network_research_links(request)
  end

  test "country codes resolve to names, and unknown ones to nil" do
    assert_equal "Netherlands", Ip::Countries.name_for("nl")
    assert_nil Ip::Countries.name_for("ZZ")
  end

  test "known country codes get a flag emoji, others none" do
    assert_equal "🇷🇺", Ip::Countries.flag_for("RU")
    assert_equal "🇳🇱", Ip::Countries.flag_for("nl")
    assert_nil Ip::Countries.flag_for("ZZ")
    assert_equal "🇪🇺", Ip::Countries.flag_for("EU")
    assert_nil Ip::Countries.flag_for("AP")
    assert_nil Ip::Countries.flag_for("XK")
    assert_nil Ip::Countries.flag_for("")
  end

  test "a list of hosts wraps between entries, never inside one" do
    html = unbroken_list([ "aspmx.l.google.com", "alt1.aspmx.l.google.com" ])

    assert_dom_equal %(<span class="inline-block max-w-full break-all">aspmx.l.google.com,</span> ) +
      %(<span class="inline-block max-w-full break-all">alt1.aspmx.l.google.com</span>), html
    assert_equal "", unbroken_list(nil)
  end
end
