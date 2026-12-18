namespace :waterhole do
  namespace :dev do
    # None of these should ever run against a real deployment, and every one of
    # them says so before it does anything.
    development_only = lambda do
      abort "Refusing outside development." unless Rails.env.local?
    end

    # What DnsAllowlist makes of a domain right now, shown the same way wherever
    # one of these tasks changes it.
    report = lambda do |domain|
      records = DevDns.records_for(domain)
      puts "Override: #{DevDns.describe(records)}"

      result = DnsAllowlist.call(domain)
      puts "Outcome:  #{result.outcome}"
      puts "Detail:   #{result.detail}"
      puts "Expected: #{DnsAllowlist.expected_value}"
    end

    desc "Print a sign-in link for a seeded moderator, development only: rake 'waterhole:dev:impersonate[avery]'"
    task :impersonate, [ :username ] => :environment do |_, args|
      development_only.call

      moderator = Moderator.find_by(username: args[:username]) || Moderator.first
      abort "No moderators. Run bin/rails db:seed first." if moderator.nil?

      token = Rails.application.message_verifier(:dev_sign_in)
        .generate({ moderator_id: moderator.id }, expires_in: 1.hour)
      puts "Open: #{Waterhole::Deployment.base_url}/dev/sign_in?token=#{token}"
      puts "Signs in as #{moderator.handle} for one hour. Development only."
    end

    # The record is the instance admin's half of the handshake, and in
    # development nobody has it: WATERHOLE_FAKE_DNS can only say "verified".
    # This says anything, so the refusal pages, the terms grace window and
    # revocation are all reachable from a laptop.
    desc "Show or override the DNS record observed for a domain: rake 'waterhole:dev:dns[some.example,terms_outdated]'"
    task :dns, %i[domain spec] => :environment do |_, args|
      development_only.call

      if args[:domain].blank?
        overrides = DevDns.all
        puts overrides.empty? ? "No overrides; every domain resolves normally." : "Overrides:"
        overrides.sort.each { |domain, records| puts format("  %-32s %s", domain, DevDns.describe(records)) }

        puts
        puts "Scenarios:"
        DevDns::SCENARIOS.each { |name, description| puts format("  %-15s %s", name, description) }
        puts
        puts "Or the records themselves, #{DevDns::SEPARATOR.inspect}-separated:"
        puts %(  rake 'waterhole:dev:dns[some.example,#{DnsAllowlist.expected_value}]')
        puts
        puts "Stored in #{DevDns.path.to_s.delete_prefix("#{Rails.root}/")}; deleting it clears them all."
        next
      end

      domain = args[:domain].downcase

      if args[:spec].present?
        records = DevDns.records_for_spec(args[:spec], domain:) or
          abort "Unknown scenario #{args[:spec].inspect}. Run waterhole:dev:dns for the list."
        DevDns.set(domain, records)

        if args[:spec] == "terms_outdated" && LegalDocuments.digest.blank?
          puts "NOTE: this deployment publishes no legal documents, so the terms gate is"
          puts "      inactive and this record still verifies. Run waterhole:legal:install first."
        end
      end

      report.call(domain)
      puts
      puts "The hourly job will apply this on its own; waterhole:dev:verify applies it now."
    end

    desc "Drop a DNS override, or all of them: rake 'waterhole:dev:dns_clear[some.example]'"
    task :dns_clear, [ :domain ] => :environment do |_, args|
      development_only.call

      if args[:domain].blank?
        count = DevDns.clear_all
        puts "Cleared #{count} #{count == 1 ? "override" : "overrides"}."
        next
      end

      domain = args[:domain].downcase
      puts DevDns.clear(domain) ? "Cleared the override for #{domain}." : "No override for #{domain}."
      report.call(domain)
    end

    # The sync is what makes a request look real: country and network, flags,
    # mail servers. Rows created by hand skip all of it, so these go through
    # the sync's own import with payloads shaped like Mastodon's.
    #
    # The addresses are real networks' (the lookups know them) and the people
    # made up. Mastodon doesn't know these accounts, so approving or rejecting
    # one fails at the Mastodon step.
    demo_people = [
      { username: "juniper_bakes", email: "juniper@fastmail.com", ip: "87.128.0.1", locale: "de",
        display_name: "Juniper", note: "Baker in Leipzig. Sourdough, rye, too much flour.",
        invite_request: "Hi! I run a small bakery in Leipzig and would like to share bread photos with the local community." },
      { username: "seo_deals", email: "deals4u@mailinator.com", ip: "159.89.10.20", locale: "en",
        invite_request: "best seo backlinks cheap airdrop click my link" },
      { username: "quiet_owl", email: "quiet.owl@gmail.com", ip: "73.0.0.1", locale: "en" },
      { username: "night_relay", email: "night_relay@proton.me", ip: "185.220.101.1", locale: "en",
        invite_request: "I care about privacy and would like an account here." },
      { username: "maple_reads", email: "maple.reads@outlook.com", ip: "92.40.0.1", locale: "en",
        display_name: "Maple", note: "Reading my way through the classics, one chapter a night.",
        invite_request: "Saw your server in a book club thread. I'd love to join the discussions." }
    ]

    desc "Create demo registration requests as the sync would, development only: rake 'waterhole:dev:registrations[alpha.example,3]'"
    task :registrations, %i[domain count] => :environment do |_, args|
      development_only.call

      instance =
        if args[:domain].present?
          Instance.find_by(domain: args[:domain].downcase) or abort "No instance #{args[:domain]}."
        else
          # Most likely the one being tried out.
          ChatBot.order(:id).last&.instance || Instance.order(:id).first or abort "No instances. Run bin/rails db:seed first."
        end
      count = Integer(args[:count].presence || 2, exception: false) or abort "Not a number: #{args[:count]}"

      demo_people.shuffle.cycle.first(count).each do |person|
        # A suffix, so running this again makes new people, not the same ones
        # matched as seen before.
        suffix = SecureRandom.random_number(10_000).to_s.rjust(4, "0")
        local, domain = person[:email].split("@")
        payload = {
          "id" => SecureRandom.random_number(10**17).to_s,
          "username" => "#{person[:username]}#{suffix}",
          "email" => "#{local}#{suffix}@#{domain}",
          "ip" => person[:ip],
          "locale" => person[:locale],
          "confirmed" => true, "approved" => false, "disabled" => false,
          "created_at" => rand(5..90).minutes.ago.iso8601,
          "invite_request" => person[:invite_request],
          "account" => { "display_name" => person[:display_name].to_s, "note" => person[:note].to_s }
        }
        RegistrationRequests::Import.call(instance, payload)

        request = instance.registration_requests.find_by!(mastodon_account_id: payload["id"])
        details = [ request.ip_country, request.ip_asn_org, request.flags.map(&:rule).join(", ").presence ].compact
        puts format("  %-20s %s", request.username, details.join(" · "))
      end

      puts
      puts "Created on #{instance.domain}. Mail servers are looked up by a job, and may add flags when it has run."
      if instance.chat_bots.any?
        puts "Its chat bot posts them a minute after they arrive, while bin/dev runs."
      end
    end

    # Revocation takes Instances::ApplyVerification::FAILURES_BEFORE_REVOCATION
    # consecutive failures, and the job that counts them runs hourly -- so
    # watching an instance lose access otherwise means waiting three hours.
    desc "Re-verify instances against DNS now, instead of waiting for the hourly job: rake 'waterhole:dev:verify[some.example]'"
    task :verify, [ :domain ] => :environment do |_, args|
      development_only.call

      instances =
        if args[:domain].blank?
          Instance.order(:domain).to_a
        else
          instance = Instance.find_by(domain: args[:domain].downcase)
          abort "No instance #{args[:domain]}. It appears here after its first sign-in." if instance.nil?
          [ instance ]
        end

      instances.each do |instance|
        VerifyInstanceJob.perform_now(instance)
        instance.reload
        strikes = instance.consecutive_verification_failures
        note =
          if strikes.zero?        then instance.verification_detail
          elsif instance.revoked? then "#{strikes} strikes"
          else "#{strikes}/#{VerifyInstanceJob::FAILURES_BEFORE_REVOCATION} strikes"
          end

        puts format("  %-32s %-15s %s", instance.domain, instance.status, note)
      end
    end
  end
end
