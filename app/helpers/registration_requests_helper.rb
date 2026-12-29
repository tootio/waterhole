module RegistrationRequestsHelper
  # The only filters a queue link may carry. Handing url_for the raw query
  # string would let ?host= or ?protocol= rewrite a link into another origin
  # or a javascript: URL, so links are always rebuilt from this allowlist
  # instead of from whatever the request happens to have on it.
  FILTER_PARAMS = [ :status, :claim, :email, :flag, :flag_match, :severity, :search, :sort, :watchword_match,
                    { status: [], flag: [], watchword: [] } ].freeze

  STATUS_STYLES = {
    "pending"            => "bg-amber-100 dark:bg-amber-900 text-amber-900 dark:text-amber-200",
    "approved"           => "bg-emerald-100 dark:bg-emerald-900 text-emerald-900 dark:text-emerald-200",
    "rejected"           => "bg-stone-200 dark:bg-stone-700 text-stone-700 dark:text-stone-300",
    "approved_elsewhere" => "bg-emerald-50 dark:bg-emerald-950 text-emerald-700 dark:text-emerald-300 ring-1 ring-emerald-200 dark:ring-emerald-900",
    "rejected_elsewhere" => "bg-stone-100 dark:bg-stone-800 text-stone-600 dark:text-stone-300 ring-1 ring-stone-300 dark:ring-stone-700",
    "expired"            => "bg-stone-100 dark:bg-stone-800 text-stone-500 dark:text-stone-400 ring-1 ring-stone-200 dark:ring-stone-700"
  }.freeze

  # Carries the queue's current filters onto a row's link, so "back to queue"
  # from the detail page can restore them. A plain helper rather than a
  # controller method, since this partial is also rendered from
  # ClaimsController's turbo_stream responses.
  def queue_row_path(registration_request)
    registration_request_path(registration_request, params.permit(*FILTER_PARAMS))
  end

  # A mailto: link that opens the template in the moderator's own mail client,
  # addressed to the applicant and filled in for them. Percent-encoded rather
  # than form-encoded: mail clients show a "+" as a plus, not a space.
  def template_mailto(template, registration_request)
    filled = template.render_for(registration_request, moderator: current_moderator)
    query = { subject: filled[:subject], body: filled[:body].gsub(/\r?\n/, "\r\n") }
      .compact_blank.map { |key, value| "#{key}=#{ERB::Util.url_encode(value)}" }.join("&")

    # The "@" stays readable; everything around it is escaped.
    to = registration_request.email.split("@", -1).map { ERB::Util.url_encode(it) }.join("@")
    "mailto:#{to}#{"?#{query}" if query.present?}"
  end

  # Public databases to look the email domain up in, for a domain the flags don't
  # settle: [[label, url], ...]. Disposable-domain databases first, then the
  # domain's age, spam reports and certificates. Only a well-formed domain ever
  # lands in a URL.
  def email_domain_research_links(registration_request)
    domain = registration_request.email_domain.to_s
    return [] unless domain.match?(DomainLists::DisposableEmailDomains::DOMAIN)

    [
      [ "check-mail.org", "https://check-mail.org/domain/#{domain}/" ],
      [ "verifymail.io", "https://verifymail.io/domain/#{domain}" ],
      [ "UserCheck", "https://www.usercheck.com/domain/#{domain}" ],
      [ "Registration date (who.is)", "https://who.is/whois/#{domain}" ],
      [ "Spam reports (CleanTalk)", "https://cleantalk.org/blacklists/#{domain}" ],
      [ "Spamhaus", "https://check.spamhaus.org/results/?query=#{domain}" ],
      [ "Certificates (crt.sh)", "https://crt.sh/?q=#{domain}" ]
    ]
  end

  # Search engines to find where a join reason was copied from, by an exact
  # phrase (ReasonSnippets): { phrase => [[label, url], ...] }. Nothing is
  # sent anywhere until a moderator clicks a link.
  #
  # Each engine's way of leaving out AI answers, where it has one: the question
  # is where the text came from, not a summary saying it reads like a fine bio.
  # %{q} is the quoted phrase, URL-encoded; substituted rather than formatted,
  # since the templates hold percent-escapes of their own.
  REASON_SEARCH_ENGINES = [
    # udm=14: the plain "Web" results, without AI Overviews or other panels.
    [ "Google", "https://www.google.com/search?q=%{q}&udm=14" ],
    # No URL parameter: Microsoft's off switch is "-ai" in the query itself.
    [ "Bing", "https://www.bing.com/search?q=%{q}%20-ai" ],
    # DuckDuckGo's own AI-free search: no Search Assist, Duck.ai or AI images.
    [ "DuckDuckGo", "https://noai.duckduckgo.com/?q=%{q}" ],
    # summary=0: no AI summary. Undocumented, so it may stop working quietly.
    [ "Brave Search", "https://search.brave.com/search?q=%{q}&summary=0" ],
    [ "Startpage", "https://www.startpage.com/sp/search?query=%{q}" ],
    [ "Yandex", "https://yandex.com/search/?text=%{q}" ]
  ].freeze

  def reason_search_links(registration_request)
    ReasonSnippets.call(registration_request.invite_request).index_with do |phrase|
      q = ERB::Util.url_encode(%("#{phrase}"))
      REASON_SEARCH_ENGINES.map { |label, template| [ label, template.sub("%{q}") { q } ] }
    end
  end

  # The own queue's matches named in a Similar reason flag, each linked to its
  # request -- keeping the queue's filters, as the queue's own links do -- and
  # marked if it was rejected. A flag computed before the links were stored
  # has usernames only, until its next recompute.
  def similar_reason_matches(details)
    matches = details["requests"].to_a.map do |match|
      link = link_to("@#{match["username"]}", registration_request_path(match["id"], params.permit(*FILTER_PARAMS)),
        class: "underline hover:no-underline rounded #{focus_ring_classes}")
      match["rejected"] ? safe_join([ link, " – rejected" ]) : link
    end
    matches.presence || details["usernames"].to_a.map { "@#{it}" }
  end

  # Host names and addresses, comma-separated, wrapping only between entries:
  # broken mid-name, "aspmx.l.google.co" reads as a host of its own. An entry
  # longer than the whole line still breaks rather than overflowing. The comma
  # goes inside its entry: after an inline-block, a line may break before it.
  def unbroken_list(values)
    values = values.to_a
    safe_join(values.each_with_index.map do |value, i|
      tag.span(i < values.size - 1 ? "#{value}," : value, class: "inline-block max-w-full break-all")
    end, " ")
  end

  # Public databases to look the signup network up in, grouped by what they are
  # keyed on: { "IP address" => [[label, url], ...], "AS…" => ..., country => ... }.
  # The address is re-parsed rather than interpolated as stored, so only a
  # well-formed address ever lands in a URL.
  def network_research_links(registration_request)
    ip = begin
      IPAddr.new(registration_request.ip.to_s).to_s if registration_request.ip.present?
    rescue IPAddr::Error
      nil
    end
    asn = registration_request.ip_asn
    country = registration_request.ip_country.to_s[/\A[A-Z]{2}\z/]

    links = {}
    if ip
      links[ip] = [
        [ "AbuseIPDB", "https://www.abuseipdb.com/check/#{ip}" ],
        [ "Spamhaus", "https://check.spamhaus.org/results/?query=#{ip}" ],
        [ "GreyNoise", "https://viz.greynoise.io/ip/#{ip}" ],
        [ "Shodan", "https://www.shodan.io/host/#{ip}" ],
        [ "IPinfo", "https://ipinfo.io/#{ip}" ],
        [ "Hurricane Electric BGP", "https://bgp.he.net/ip/#{ip}" ]
      ]
    end
    if asn.present?
      links["AS#{asn.to_i}"] = [
        [ "bgp.tools", "https://bgp.tools/as/#{asn.to_i}" ],
        [ "Hurricane Electric BGP", "https://bgp.he.net/AS#{asn.to_i}" ],
        [ "IPinfo", "https://ipinfo.io/AS#{asn.to_i}" ],
        [ "PeeringDB", "https://www.peeringdb.com/asn/#{asn.to_i}" ]
      ]
    end
    if country
      links[Ip::Countries.name_for(country) || country] = [
        [ "Networks in this country (Hurricane Electric)", "https://bgp.he.net/country/#{country}" ]
      ]
    end
    links
  end

  def next_in_list_path(registration_request)
    next_registration_request_path(registration_request, params.permit(*FILTER_PARAMS))
  end

  def previous_in_list_path(registration_request)
    previous_registration_request_path(registration_request, params.permit(*FILTER_PARAMS))
  end

  def status_badge(request)
    label = request.expired? ? "Expired" : request.status.humanize
    label += " (in Mastodon)" if request.resolved_elsewhere?
    tag.span label, class: "inline-flex rounded-full px-2 py-0.5 text-xs font-medium #{STATUS_STYLES.fetch(request.status, "bg-stone-100 dark:bg-stone-800")}"
  end

  # What each filter is when it filters nothing, for filters_controller.js. Not
  # the search, which is always in view, nor the sort, which hides nothing.
  def queue_filter_defaults
    %i[status claim email flag severity watchword].index_with { Array(RegistrationRequests::Query::DEFAULT[it]) }
  end

  # Where a decision stands that Mastodon has not accepted, as long as the request
  # is still in the queue.
  def decision_state_label(request)
    decision = request.decision
    return if decision.nil? || request.resolved?

    if decision.state_failed?
      "#{decision.action.capitalize} failed"
    elsif decision.on_its_way?
      decision.approve? ? "Being approved" : "Being rejected"
    end
  end

  # Only what is known to be true: a frozen account usually means the confirmation
  # mail is postponed, but one frozen by hand looks the same.
  def account_state_label(request)
    if request.account_frozen?
      request.confirmed? ? "Frozen" : "Frozen, email not confirmed"
    elsif !request.confirmed?
      "Email not confirmed"
    end
  end

  def severity_style(severity)
    case severity.to_s
    when "critical" then "bg-red-100 dark:bg-red-900 text-red-900 dark:text-red-200 ring-1 ring-red-200 dark:ring-red-900"
    when "warning"  then "bg-amber-100 dark:bg-amber-900 text-amber-900 dark:text-amber-200 ring-1 ring-amber-200 dark:ring-amber-900"
    else "bg-sky-100 dark:bg-sky-900 text-sky-900 dark:text-sky-200 ring-1 ring-sky-200 dark:ring-sky-900"
    end
  end

  # "3 minutes ago", or "in 6 days" for a deadline. Rendered server-side so it
  # is right without JavaScript, and re-rendered by the relative-time controller
  # so it stays right on a page left open, which a queue is.
  def relative_time(time)
    return tag.span("—") if time.blank?

    distance = time_ago_in_words(time)
    phrase   = time.future? ? "in #{distance}" : "#{distance} ago"

    tag.time phrase, datetime: time.iso8601, title: time.to_fs(:long),
      data: { controller: "relative-time", action: "turbo:render@document->relative-time#refresh" }
  end

  # Rendered from a datetime attribute so Stimulus can localise it client-side.
  def local_time(time, format: :long)
    return tag.span("—") if time.blank?

    tag.time time.to_fs(format), datetime: time.iso8601, title: time.to_fs(:long),
      data: { controller: "local-time", action: "turbo:render@document->local-time#render" }
  end
end
