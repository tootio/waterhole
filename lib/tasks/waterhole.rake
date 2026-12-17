namespace :waterhole do
  # Deliberately does not load the app: a production boot refuses to start
  # until these exist, so generating them must not need a booted app.
  desc "Print freshly generated secrets for .env.production"
  task :secrets do
    require "securerandom"

    puts <<~ENV
      # Generated #{Time.now.utc.iso8601}. Keep these safe and keep them stable:
      # losing the encryption keys makes stored tokens and emails unreadable.
      SECRET_KEY_BASE=#{SecureRandom.hex(64)}
      ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=#{SecureRandom.alphanumeric(32)}
      ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=#{SecureRandom.alphanumeric(32)}
      ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=#{SecureRandom.alphanumeric(32)}
      WATERHOLE_SHARING_HMAC_KEY=#{SecureRandom.hex(32)}
    ENV
  end

  # Apart from :secrets, because setting these turns a feature on, and an existing
  # deployment must not be handed new encryption keys alongside them.
  desc "Print a freshly generated key pair for push notifications"
  task :vapid do
    require "web-push"

    vapid = WebPush.generate_key

    puts <<~ENV
      # Generated #{Time.now.utc.iso8601}. Setting these lets moderators opt in to push notifications.
      WATERHOLE_VAPID_PUBLIC_KEY=#{vapid.public_key}
      WATERHOLE_VAPID_PRIVATE_KEY=#{vapid.private_key}
    ENV
  end

  namespace :chat do
    # Apart from :secrets for the same reason as :vapid.
    desc "Print a freshly generated key for the chat process"
    task :key do
      require "securerandom"

      puts <<~ENV
        # Generated #{Time.now.utc.iso8601}. Keep it stable: without it, chat bots have to be signed in again.
        WATERHOLE_CHAT_KEY=#{SecureRandom.hex(32)}
      ENV
    end
  end

  # A stored request's match keys are only recomputed when their source changes,
  # so after EmailCanonicalizer's or ReasonFingerprint's rules change -- or
  # WATERHOLE_SHARING_HMAC_KEY, which keys both -- existing rows keep old keys
  # and silently stop matching new ones. Saving through the model refreshes
  # the cross-instance flags on both sides, under the old keys and the new.
  desc "Recompute every stored match key after the matching rules or key change"
  task rehash_match_keys: :environment do
    changed = 0
    RegistrationRequest.find_each do |request|
      if request.email.present?
        request.canonical_email_hash = EmailCanonicalizer.hash_for(request.email)
        request.email_domain = EmailCanonicalizer.domain_of(request.email)
      end
      request.invite_fingerprint = ReasonFingerprint.call(request.invite_request)
      request.signup_shape = SignupShape.call(email_domain: request.email_domain,
        username: request.username, locale: request.locale)
      next unless request.changed?

      request.save!
      request.recompute_flags! if request.pending?
      changed += 1
    end
    puts "Recomputed match keys on #{changed} #{changed == 1 ? "request" : "requests"}."
  end

  # Flags are computed when a request arrives or changes, so a release that
  # changes a rule (what it matches, its severity, what it ignores) leaves the
  # waiting queue flagged by the old one. Pending requests only: a decided
  # request keeps the flags it was decided on (see Flags::Recompute).
  # Idempotent, and quiet where nothing changes.
  desc "Recompute the flags of every pending request, e.g. after an update changed the rules"
  task recompute_flags: :environment do
    count = 0
    RegistrationRequest.pending.includes(:instance).find_each do |request|
      request.recompute_flags!
      count += 1
    end
    puts "Recomputed the flags of #{count} pending #{count == 1 ? "request" : "requests"}."
  end
end
