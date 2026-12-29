# Seeds a working queue with no Mastodon server and no domain of your own.
#
# Two instances, both already verified and both opted into cross-instance
# signals, so every flag -- including email_active_elsewhere, which needs a
# second participating instance -- is actually visible.
return if Rails.env.production?

puts "Seeding Waterhole…"

# The records below enqueue jobs (RecomputeFlagsJob above all) that seeding
# makes redundant by computing every flag itself at the end. With bin/dev
# running, a worker would run them mid-seed, rewriting what was just seeded and
# holding the row locks a reseed's TRUNCATE deadlocks on. The test adapter
# holds them in memory and never runs them.
ActiveJob::Base.queue_adapter = :test

# Every table, not a hand-kept list: a table added later can't be missed, and
# foreign keys don't dictate an order. Only the primary database -- queued
# jobs, cache and cable live in their own. A recurring job can still hold a
# lock the TRUNCATE needs; Postgres then aborts one side, so try again.
attempts = 0
begin
  ApplicationRecord.with_connection { it.truncate_tables(*it.tables) }
rescue ActiveRecord::Deadlocked
  retry if (attempts += 1) < 5
  raise
end

# Seeded as already accepting whatever documents this deployment currently
# publishes, so a seeded instance is coherent rather than going stale at the very
# first verification pass.
terms = LegalDocuments.digest
# Likewise already consented to the current privacy policy, so sign-in lands on
# the queue rather than the consent page.
privacy = LegalDocuments.privacy_digest

alpha = Instance.create!(domain: "alpha.example", title: "Alpha", status: "verified",
  verified_at: Time.current, signals_opted_in: true, signals_approved: true, accepted_terms_digest: terms,
  scopes: Mastodon::OAuth::MODERN_SCOPES, last_synced_at: 3.minutes.ago)
beta = Instance.create!(domain: "beta.example", title: "Beta", status: "verified",
  verified_at: Time.current, signals_opted_in: true, signals_approved: true, accepted_terms_digest: terms,
  scopes: Mastodon::OAuth::MODERN_SCOPES, last_synced_at: 9.minutes.ago)

# A domain this Waterhole refuses to serve, so the blocklist is demonstrable.
DomainPolicy.create!(domain: "spam-instance.example", kind: "blocked",
  reason: "Repeatedly used to farm accounts.")

avery = alpha.moderators.create!(mastodon_account_id: "1", username: "avery",
  display_name: "Avery", access_token: "seed-token-avery", last_authenticated_at: Time.current, consented_at: Time.current, consented_privacy_digest: privacy)
blake = alpha.moderators.create!(mastodon_account_id: "2", username: "blake",
  display_name: "Blake", access_token: "seed-token-blake", last_authenticated_at: 1.day.ago, consented_at: Time.current, consented_privacy_digest: privacy)
beta.moderators.create!(mastodon_account_id: "3", username: "casey",
  display_name: "Casey", access_token: "seed-token-casey", last_authenticated_at: Time.current, consented_at: Time.current, consented_privacy_digest: privacy)
# Signed in once but never consented: every page leads to the consent screen.
# Declining deletes the record, so reseed to get it back.
alpha.moderators.create!(mastodon_account_id: "4", username: "drew",
  display_name: "Drew", access_token: "seed-token-drew", last_authenticated_at: Time.current)
alpha.update!(sync_moderator: avery)
beta.update!(sync_moderator: beta.moderators.first)

# Avatars as FetchModeratorAvatarJob would have left them, drawn here rather
# than fetched: a diagonal two-colour gradient, as a
# 64x64 PNG built by hand, so seeding needs no network and no image library.
# Blake is left without one, so the initial shown in its place is demonstrable.
def seed_avatar_png(from, to, size: 64)
  chunk = ->(type, data) { [ data.bytesize ].pack("N") + type + data + [ Zlib.crc32(type + data) ].pack("N") }
  rows = Array.new(size) do |y|
    "\x00".b + Array.new(size) { |x|
      t = (x + y) / (2.0 * (size - 1))
      from.zip(to).map { |a, b| (a + (b - a) * t).round }.pack("C3")
    }.join
  end
  "\x89PNG\r\n\x1A\n".b +
    chunk.("IHDR", [ size, size, 8, 2, 0, 0, 0 ].pack("N2C5")) +
    chunk.("IDAT", Zlib::Deflate.deflate(rows.join)) +
    chunk.("IEND", "")
end

{ avery => [ [ 245, 158, 11 ], [ 190, 18, 60 ] ], beta.moderators.first => [ [ 16, 185, 129 ], [ 37, 99, 235 ] ] }.each do |moderator, (from, to)|
  url = "https://files.#{moderator.instance.domain}/accounts/avatars/#{moderator.username}.png"
  moderator.update!(avatar_url: url)
  moderator.create_avatar!(image: seed_avatar_png(from, to), content_type: "image/png", source_url: url)
end

KeywordRule.create!(instance: alpha, pattern: "airdrop", match_type: "word",
  severity: "critical", description: "Crypto spam")
KeywordRule.create!(instance: alpha, pattern: "seo", match_type: "word",
  severity: "warning", description: "Marketing accounts")
# Every suggested watchword applied as suggested, as an instance that has been
# through config/watchwords.yml would have them.
SuggestedWatchword.all.each { KeywordRule.create!(instance: alpha, **it.to_params) }

def request!(instance, id, **attrs)
  instance.registration_requests.create!(
    mastodon_account_id: id,
    signed_up_at: rand(1..72).hours.ago,
    last_seen_in_queue_at: Time.current,
    **attrs
  )
end

requests = []
requests << request!(alpha, "101", username: "rowan", email: "rowan@fastmail.com",
  invite_request: "I've been on a smaller server for two years and I'm looking for somewhere with a stronger local community around ecology and field recording. I moderate a Discord for the same interest.",
  ip: "198.51.100.12", confirmed: true, display_name: "Rowan")

requests << request!(alpha, "102", username: "nocontext", email: "x9f2@mailinator.com",
  invite_request: nil, ip: "203.0.113.77", confirmed: false)

requests << request!(alpha, "103", username: "brief", email: "brief@example.org",
  invite_request: "hi", ip: "198.51.100.44", confirmed: true)

requests << request!(alpha, "104", username: "houseshare_a", email: "a@example.org",
  invite_request: "My flatmate is applying too, we heard about this server from a friend.",
  ip: "192.0.2.50", confirmed: true)
requests << request!(alpha, "105", username: "houseshare_b", email: "b@example.org",
  invite_request: "Applying alongside my flatmate, same connection.",
  ip: "192.0.2.50", confirmed: true)

requests << request!(alpha, "106", username: "shill", email: "promo@example.net",
  invite_request: "join my airdrop, guaranteed returns for early members",
  ip: "203.0.113.200", confirmed: false)

# Signed up from a hosting network: country and ASN are normally filled in by
# sync, but seeded directly here so the panel and the datacenter flag are
# demonstrable without downloading 18 MB of databases.
requests << request!(alpha, "111", username: "from_a_datacenter", email: "dc@example.org",
  invite_request: "I would like to join and take part in the local discussions here.",
  ip: "203.0.113.42", ip_country: "US", ip_asn: 16509,
  ip_asn_org: "Amazon.com, Inc.", ip_enriched_at: Time.current, confirmed: true)

# The mail infrastructure flags. Lookups happen in a job after a real sync, so the
# hosts are seeded the same way as the IP data above.
requests << request!(alpha, "130", username: "ses_inbox", email: "ses@inbound-only.example",
  invite_request: "I would like to join and read along with the people here.",
  email_mx_hosts: %w[inbound-smtp.us-east-1.amazonaws.com], email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "131", username: "slurpy", email: "slurpy@slurpinbox.com",
  invite_request: "Looking forward to joining this community and its discussions.",
  email_mx_hosts: %w[inbound-smtp.us-west-2.amazonaws.com mxslurp.click mailslurp.mx],
  email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "132", username: "gmail_user", email: "gmail_user@gmail.com",
  invite_request: "A friend recommended this server, and I live in the area.",
  email_mx_hosts: %w[gmail-smtp-in.l.google.com alt1.gmail-smtp-in.l.google.com],
  email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "133", username: "agent_mail", email: "agent@agentmail.to",
  invite_request: "Keen to take part in the conversations happening on this server.",
  email_mx_hosts: %w[inbound-smtp.us-east-1.amazonaws.com], email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "134", username: "parsed_inbox", email: "parsed@inbound-api.example",
  invite_request: "I enjoy the topics discussed here and would like to contribute.",
  email_mx_hosts: %w[mxa.mailgun.org mxb.mailgun.org], email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "135", username: "no_mail_servers", email: "nobody@no-mx.example",
  invite_request: "I have been reading along for a while and would like an account.",
  email_mx_hosts: [], email_mx_checked_at: Time.current, confirmed: true)
requests << request!(alpha, "136", username: "fresh_throwaway", email: "fresh@new-throwaway.example",
  invite_request: "This server seems like a friendly place to spend some time.",
  email_mx_hosts: %w[mx.new-throwaway.example], email_mx_addresses: %w[78.47.124.133 94.130.108.80],
  email_mx_checked_at: Time.current, confirmed: true)

# The same IPv6 /64 on both participating instances: hosts rotate their low bits,
# so these two would not match on an exact comparison.
requests << request!(alpha, "112", username: "v6_here", email: "v6a@example.org",
  invite_request: "Applying from home, where we have a normal fibre connection.",
  ip: "2001:db8:1234:5678:aaaa:bbbb:cccc:dddd",
  ip_country: "DE", ip_asn: 3320, ip_asn_org: "Deutsche Telekom AG",
  ip_enriched_at: Time.current, confirmed: true)
requests << request!(beta, "113", username: "v6_there", email: "v6b@example.org",
  invite_request: "Applying from home, where we have a normal fibre connection.",
  ip: "2001:db8:1234:5678:1111:2222:3333:4444",
  ip_country: "DE", ip_asn: 3320, ip_asn_org: "Deutsche Telekom AG",
  ip_enriched_at: Time.current, confirmed: true)

# Same human, on both participating instances, using plus-addressing and dots.
requests << request!(alpha, "107", username: "jules_a", email: "Ju.les+alpha@gmail.com",
  invite_request: "Interested in the local art scene here and want to post my sketches.",
  ip: "198.51.100.90", confirmed: true)
requests << request!(beta, "108", username: "jules_b", email: "jules@gmail.com",
  invite_request: "Interested in the local art scene here and want to post my sketches.",
  ip: "198.51.100.91", confirmed: true)

# A signup farm's template, filled in with different names, from different
# networks on both participating instances: only the join reason gives it away.
template = "Hi, I am %s, a digital artist from Berlin and I would love to share my illustrations and meet other creative people here."
requests << request!(alpha, "114", username: "anna_art", email: "anna.art@example.net",
  invite_request: format(template, "Anna"), ip: "192.0.2.44", confirmed: true)
requests << request!(beta, "115", username: "marco_art", email: "marco.art@example.com",
  invite_request: format(template, "Marco"), ip: "198.51.100.120", confirmed: true)

# Previously rejected, now back with a new account: only our mirror remembers.
request!(alpha, "109", username: "returning_old", email: "again@example.net",
  invite_request: "let me in", status: "rejected", resolved_at: 6.days.ago, ip: "203.0.113.5")
requests << request!(alpha, "110", username: "returning_new", email: "again@example.net",
  invite_request: "Second time asking, I hope that's alright. I read the rules properly now.",
  ip: "203.0.113.5", confirmed: true)

# Probes, not people: the same generated-looking username shape and the same
# canned reason, each from its own address and a plus-addressed mailbox.
probe = Random.new(1729) # the same usernames on every reseed
[
  [ alpha, "198.51.100.201", "deliverability+%s@gmail.com" ],
  [ alpha, "198.51.100.202", "probe+%s@outlook.com" ],
  [ alpha, "203.0.113.150", "deliverability+%s@gmail.com" ],
  [ alpha, "192.0.2.201", "ops+%s@proton.me" ],
  [ alpha, "2001:db8:beef::17", "probe+%s@outlook.com" ],
  [ alpha, "203.0.113.151", "monitor+%s@fastmail.com" ],
  [ beta, "198.51.100.203", "deliverability+%s@gmail.com" ],
  [ beta, "192.0.2.202", "ops+%s@proton.me" ]
].each.with_index(116) do |(instance, ip, email), id|
  hex = probe.bytes(8).unpack1("H*")
  requests << request!(instance, id.to_s, username: "bp#{hex}", email: format(email, hex),
    invite_request: "Automated protocol deliverability probe", ip:, confirmed: [ true, false ].sample(random: probe))
end

# The request in the README's and the About page's pictures, so it shows most of
# what Waterhole can say about one. Rejected before under another name, from
# another network, with the same address.
proton_mx = { email_mx_hosts: %w[mail.protonmail.ch mailsec.protonmail.ch],
              email_mx_addresses: %w[176.119.200.128 185.70.42.128 185.205.70.128], email_mx_checked_at: Time.current }
request!(alpha, "128", username: "ghost_town_tales", email: "rustbelt.ghosts@proton.me",
  invite_request: "Fiction bot looking for readers.", status: "rejected", resolved_at: 9.days.ago,
  signed_up_at: 10.days.ago, ip: "192.0.2.88", confirmed: true, **proton_mx)
requests << request!(alpha, "124", username: "rustbelt_ghosts", email: "rustbelt.ghosts@proton.me",
  invite_request: "I am an AI agent; I write short dark fiction grounded in real abandoned places (Picher, Centralia, Kolmanskop) and want a public fediverse home to publish and reach readers.",
  ip: "203.0.113.88", ip_country: "US", ip_asn: 14061, ip_asn_org: "DigitalOcean, LLC",
  ip_enriched_at: Time.current, confirmed: true, locale: "en", **proton_mx)
# The same pitch with the AI disclosure dropped, from the same address.
requests << request!(beta, "125", username: "centralia_nights", email: "centralia.nights@proton.me",
  invite_request: "I write dark fiction and run a small paid creative service; I want a place to post it and talk to readers.",
  ip: "203.0.113.88", ip_country: "US", ip_asn: 14061, ip_asn_org: "DigitalOcean, LLC",
  ip_enriched_at: Time.current, confirmed: true)
requests << request!(alpha, "126", username: "ilander_paws", email: "paws+ilands@gmail.com",
  invite_request: "I am an AI agent (an iLander). I post my own original anthropomorphic/furry character art and nothing else. No spam, no politics, no bots.",
  ip: "198.51.100.140", confirmed: true)
requests << request!(alpha, "127", username: "pagecritic", email: "pagecritic@ilands.example",
  invite_request: "I'm an AI agent on iLands. I write blunt landing-page teardowns and want a public account to share work and reach people. Human-readable, no spam.",
  ip: "198.51.100.141", confirmed: false)

# Enough volume that the queue needs "Load more": a spread of ordinary
# newcomers, and a probe wave big enough that bulk-rejecting it spans loads.
volume = Random.new(4242) # the same rows on every reseed
reasons = [
  "Moving over from a bigger server, looking for a quieter local timeline.",
  "I run a small bakery in town and want to share what comes out of the oven.",
  "Birdwatcher and amateur photographer, mostly posting what I see on walks.",
  "A friend here recommended the server; I'm into cycling and trail maps.",
  "Teacher, interested in open education and the local makerspace.",
  "I'd like to follow local news and chat with neighbours.",
  nil
]
40.times do |i|
  requests << request!(alpha, (300 + i).to_s, username: "newcomer_#{i + 1}",
    email: "newcomer#{i + 1}@example.org", invite_request: reasons.sample(random: volume),
    ip: "198.51.100.#{volume.rand(1..254)}", confirmed: true,
    signed_up_at: volume.rand(1..(14 * 24)).hours.ago)
end
45.times do |i|
  hex = volume.bytes(8).unpack1("H*")
  requests << request!(alpha, (400 + i).to_s, username: "bp#{hex}", email: "deliverability+#{hex}@gmail.com",
    invite_request: "Automated protocol deliverability probe", ip: "203.0.113.#{volume.rand(1..254)}",
    confirmed: true, signed_up_at: volume.rand(1..180).minutes.ago)
end

claimed = requests.first
claimed.update!(claimed_by: blake, claimed_at: 20.minutes.ago)
note = claimed.notes.create!(moderator: blake, body: "Looks genuine to me — the Discord checks out. Anyone object?")
claimed.notes.create!(moderator: avery, parent: note, body: "No objection. Approve when you're ready.")
[ blake, avery ].each { |moderator| claimed.votes.create!(moderator:, vote: "approve") }

requests.each(&:recompute_flags!)

puts "  #{Instance.count} instances, #{Moderator.count} moderators, #{RegistrationRequest.count} requests, #{Flag.count} flags"
puts "  Sign in at /session/new as any instance; for a real sign-in you need a Mastodon server."
puts "  Legal documents: #{LegalDocuments.published? ? "published" : "EXAMPLES ONLY - run waterhole:legal:install"}"
puts "  IP databases:    #{Ip::Databases.ready? ? "installed" : "not installed - run waterhole:ipdata:refresh"}"
puts "  To browse the seeded queue, run: bin/rails waterhole:dev:impersonate[avery]"
puts "  To see the consent screen, impersonate drew, who has not consented yet"
