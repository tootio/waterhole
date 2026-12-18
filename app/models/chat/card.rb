module Chat
  # What a bot says about a request, as plain data; the adapter makes it look right.
  #
  # Of what other instances' queues say, only how serious it is, whatever the
  # owner chose: "other herds: 1 warning". Instances agree in the terms not to
  # export those signals, and Waterhole withdraws them when an instance stops
  # taking part, which a chat log can't. Which signal, and which herd, is only
  # shown in Waterhole.
  class Card < Data.define(:title, :rows, :url, :notes)
    MAX_REASON = 1000

    def self.for(request, bot)
      new(
        title: "New registration: #{handle(request)}",
        rows: rows(request, bot),
        url: url(request),
        notes: [
          ("The mail servers of their address have not been checked yet, which may add flags." if request.needs_mail_infrastructure_lookup?)
        ].compact
      )
    end

    def self.handle(request) = "@#{request.username}@#{request.instance.domain}"

    def self.url(request)
      "#{Waterhole::Deployment.base_url}#{Rails.application.routes.url_helpers.registration_request_path(request)}"
    end

    def self.rows(request, bot)
      [
        [ "Flags", [ flags(request).join(", ").presence, elsewhere(request) ].compact.join("; ").presence || "none" ],
        [ "Country", country(request) ],
        ([ "Email", request.email ] if bot.shows?("email")),
        ([ "IP", [ request.ip&.to_s, request.ip_asn_org ].compact_blank.join(", ") ] if bot.shows?("ip")),
        ([ "Reason", request.invite_request.to_s.strip.truncate(MAX_REASON) ] if bot.shows?("reason"))
      ].compact.select { |_, value| value.present? }
    end

    # The worst first.
    def self.flags(request)
      flags = request.flags.where.not(rule: Flags.cross_instance_rules.map(&:rule_name)) + own_matches(request)
      flags.sort_by { -Flag.severities.fetch(it.severity) }.map(&:label)
    end

    # The cross-instance flags in which another herd plays a part, by severity,
    # the worst first. Such a flag may also count matches in the own queue,
    # which show above as well.
    def self.elsewhere(request)
      return unless request.instance.participating?

      rules = Flags.cross_instance_rules.map(&:rule_name)
      counts = request.flags.select { rules.include?(it.rule) && it.details["instances"].present? }.map(&:severity).tally
      return if counts.empty?

      "other herds: " + Flag.severities.keys.reverse.filter_map { |severity|
        "#{counts[severity]} #{severity == "warning" ? severity.pluralize(counts[severity]) : severity}" if counts[severity]
      }.join(", ")
    end

    # Some of those rules look at the own queue as well, and what they find there
    # is the herd's own business. So they are asked again, as if it shared no
    # signals. The flags they left won't do, since those mix both: not showing one
    # because another herd plays a part in it would tell the room just that.
    def self.own_matches(request)
      request = RegistrationRequest.find_by(id: request.id) or return [] # purged this moment
      request.instance = Instance.find(request.instance_id).tap { it.signals_opted_in = false }
      Flags.cross_instance_rules.filter_map { it.call(request) }.map { Flag.new(rule: it.rule, severity: it.severity) }
    end

    def self.country(request)
      code = request.ip_country.presence or return
      return "#{Ip::Countries.name_for(code) || code} (iCloud Private Relay)" if request.ip_relay_private_relay?

      Ip::Countries.name_for(code) || code
    end

    # When a decision made in the room didn't get through after all.
    def self.failure(request)
      "⚠️ #{handle(request)} could not be #{request.decision.resolved_status}: #{request.decision.error_message}"
    end

    # What replaces the card once it needs no one any more.
    def self.verdict(request)
      decision = request.decision if request.decision&.state_succeeded?
      case request.status
      when "approved", "rejected"
        mark = request.status == "approved" ? "✅" : "❌"
        "#{mark} #{handle(request)} was #{request.status}#{" by #{decision.moderator.name}" if decision}."
      when "approved_elsewhere" then "✅ #{handle(request)} was approved directly in Mastodon."
      when "rejected_elsewhere" then "❌ #{handle(request)} was rejected directly in Mastodon."
      else "⌛ #{handle(request)} never confirmed their email address, so Mastodon removed the account."
      end
    end
  end
end
