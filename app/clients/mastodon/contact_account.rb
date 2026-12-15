module Mastodon
  # The account an instance names as its contact, shown to everyone on its About
  # page and in /api/v2/instance.
  #
  # Anyone can have Waterhole look this up for any domain, before that domain
  # has published anything, so the server is trusted even less than usual: a
  # short wait, a size cap enforced while downloading, no redirects, no
  # retries, and the answer is remembered, failures included.
  module ContactAccount
    PATH = "/api/v2/instance".freeze
    CACHE_FOR = 10.minutes
    TIMEOUT = 3 # seconds, per connect and per read
    DEADLINE = 6 # seconds in all, for a server that keeps trickling
    MAX_BYTES = 1.megabyte

    Rejected = Class.new(StandardError)

    module_function

    # nil when there is none, or no usable answer.
    def username(domain)
      return unless domain.to_s.match?(Instance::DOMAIN_FORMAT)

      Rails.cache.fetch([ "mastodon_contact_account", domain ], expires_in: CACHE_FOR) { fetch(domain) }
    end

    def fetch(domain)
      account = JSON.parse(download("https://#{domain}#{PATH}")).dig("contact", "account", "username")
      DnsAllowlist.owner_username(account)
    rescue Faraday::Error, Timeout::Error, SsrfGuard::BlockedHost, Rejected, JSON::ParserError, EncodingError, TypeError, NoMethodError => e
      # TypeError and NoMethodError: valid JSON of some other shape.
      Rails.logger.info("[waterhole] no contact account from #{domain}: #{e.class}")
      nil
    end

    def download(url)
      body = +"".b
      # Around all of it: TIMEOUT starts anew with every byte, of the headers too.
      response = Timeout.timeout(DEADLINE) do
        connection.get(url) do |request|
          request.options.on_data = proc do |chunk, received|
            raise Rejected, "too large" if received > MAX_BYTES

            body << chunk
          end
        end
      end
      raise Rejected, "HTTP #{response.status}" unless response.status == 200

      body.force_encoding(Encoding::UTF_8)
      raise Rejected, "not UTF-8" unless body.valid_encoding?

      body
    end

    def connection
      Faraday.new do |f|
        f.headers["User-Agent"] = "Waterhole (+#{Waterhole::Deployment.base_url})"
        f.headers["Accept"] = "application/json"
        f.options.open_timeout = TIMEOUT
        f.options.timeout = TIMEOUT
        SecureAdapter.use(f)
      end
    end
  end
end
