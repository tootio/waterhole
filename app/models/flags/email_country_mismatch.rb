module Flags
  # The email address is under a country's domain (.om, .de, .br) and the signup
  # came from a different country. A student address from Oman used from a
  # Vietnamese mobile network is what a bought or hijacked institutional account
  # looks like.
  #
  # Only `info`: people travel, move abroad and use VPNs, and plenty of them
  # keep their home address. It is worth something next to other flags, little
  # on its own.
  class EmailCountryMismatch < Rule
    # Country domains sold as generic ones, which say nothing about where their
    # owner lives, and those that are no single country.
    GENERIC = %w[
      ac ad ag ai am as bz cc cd cf cm co cx dj eu fm ga gd gg gl gq gy im io
      je la ly me ml ms mu nf nu pw sc sh so st su sx tk tm to tv vc vg ws
    ].to_set.freeze
    # The domain differs from the ISO code.
    ALIASES = { "uk" => "GB" }.freeze
    # Pseudo-countries in the geolocation data.
    NO_COUNTRY = %w[ AP EU ].freeze

    def call
      ip_country = request.ip_country.to_s.upcase
      return nil if ip_country.blank? || NO_COUNTRY.include?(ip_country)
      # Behind Tor or iCloud Private Relay the address is not where the person is.
      return nil if request.ip_relay.present?

      email_country = country_of(request.email_domain)
      return nil if email_country.nil? || email_country == ip_country

      detect(:info, email_country:, ip_country:, tld: request.email_domain.to_s.split(".").last)
    end

    private

    def country_of(domain)
      tld = domain.to_s.downcase.split(".").last.to_s
      return nil if tld.length != 2 || GENERIC.include?(tld)

      code = ALIASES.fetch(tld, tld.upcase)
      code if Ip::Countries.name_for(code)
    end
  end
end
