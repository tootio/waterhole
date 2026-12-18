require "json"

module DomainLists
  # Throwaway email providers, from two public lists (SOURCES). Both change most
  # days, so RefreshDisposableEmailDomainsJob fetches them daily into the domain
  # lists directory, and a domain on either is listed.
  #
  # The first is curated by hand: small, careful, and weeks behind the services
  # that register new domains all the time. The second is generated daily from what
  # the services themselves hand out, so it has yesterday's EmailOnDeck domain, at
  # the price of the odd wrong entry: fine for a flag that only asks a moderator to
  # look.
  #
  # Until its download has succeeded -- a fresh install, a machine without outbound
  # access -- the copy of the first list vendored in lib/data stands in, so throwaway
  # addresses are flagged from the first sync. The second has no vendored copy: it
  # is ten times the size and stale within days.
  module DisposableEmailDomains
    VENDORED_PATH = Rails.root.join("lib/data/disposable_email_domains.txt")

    # A week of failed daily refreshes; surfaced by waterhole:domain_lists:status.
    STALE_AFTER = 7.days

    DOMAIN = /\A[a-z0-9-]+(\.[a-z0-9-]+)+\z/

    # One upstream list, and its download in the domain lists directory.
    #
    # minimum_domains  each list has held more than this for years. Far fewer means
    #                  the download was truncated or is not the list, and installing
    #                  it would quietly stop flagging most throwaway addresses
    # vendored         the copy that stands in until a download has succeeded
    Source = Data.define(:name, :url, :minimum_domains, :vendored) do
      def initialize(name:, url:, minimum_domains:, vendored: nil) = super

      def path = DisposableEmailDomains.directory.join("#{name}.txt")

      def metadata_path = DisposableEmailDomains.directory.join("#{name}.json")

      def installed? = path.exist?

      # The download once there is one; until then the vendored copy, or nothing.
      def file = installed? ? path : vendored

      # The upstream format: one domain per line, nothing else. Anything that is
      # not a domain means the download is not the list. An entry in Unicode is
      # still a domain, stored in punycode like the rest.
      def parse(body)
        lines = body.to_s.dup.force_encoding(Encoding::UTF_8).lines(chomp: true).map(&:strip).reject(&:empty?)
        domains = lines.map { EmailCanonicalizer.normalise_domain(it) }.uniq
        invalid = domains.grep_v(DOMAIN)
        raise "#{invalid.size} malformed line(s), e.g. #{invalid.first.inspect}" if invalid.any?
        raise "only #{domains.size} domains; keeping the previous list" if domains.size < minimum_domains

        domains.sort
      end

      # Written whole and renamed into place, so a reader never sees half a file.
      def write_metadata(values)
        temporary = DisposableEmailDomains.directory.join("#{name}.json.write-#{SecureRandom.hex(4)}")
        temporary.write(values.to_json)
        File.rename(temporary, metadata_path)
      ensure
        FileUtils.rm_f(temporary.to_s) if temporary
      end

      def metadata
        return {} unless metadata_path.exist?

        JSON.parse(metadata_path.read)
      rescue JSON::ParserError
        {}
      end

      def fetched_at
        value = metadata["fetched_at"]
        value && Time.zone.parse(value)
      end

      def stale?
        at = fetched_at
        at.nil? || at < STALE_AFTER.ago
      end
    end

    # disposable-email-domains/disposable-email-domains (CC0), then
    # disposable/disposable-email-domains (MIT).
    CURATED = Source.new(name: "disposable-email-domains", minimum_domains: 1_000, vendored: VENDORED_PATH,
      url: "https://raw.githubusercontent.com/disposable-email-domains/disposable-email-domains/main/disposable_email_blocklist.conf")
    GENERATED = Source.new(name: "disposable", minimum_domains: 20_000,
      url: "https://raw.githubusercontent.com/disposable/disposable-email-domains/master/domains.txt")
    SOURCES = [ CURATED, GENERATED ].freeze

    @mutex = Mutex.new

    module_function

    def directory = @directory || Waterhole::Deployment.domain_lists_directory

    # Setter for the test suite only: whether this machine happens to have a list
    # downloaded must not change what the tests assert.
    def directory=(path)
      @directory = path && Pathname(path)
      reset!
    end

    # Test seam, shaped like Ip::Databases.stub_directory.
    def stub_directory(path)
      previous = @directory
      self.directory = path
      yield
    ensure
      self.directory = previous
    end

    # Each source's download, or what stands in for it.
    def files = SOURCES.filter_map(&:file)

    # Exactly this domain on a list; listed_domain also finds subdomains.
    def listed?(domain) = domains.include?(domain)

    # The listed domain an address's domain falls under, or nil: the domain
    # itself, then each parent down to the registrable domain. Throwaway services
    # hand out subdomains (anything.mailinator.com) and the list names only the
    # service; but past the registrable domain every parent is a public suffix
    # (co.uk, or a shared host such as dynv6.net), owned by nobody in particular.
    #
    # Domains are compared in punycode, as the list and EmailCanonicalizer
    # write them; but the suffix list is written in Unicode, and asked in
    # punycode it would mistake a suffix like 公司.cn for a registrable domain.
    def listed_domain(domain)
      domain = EmailCanonicalizer.normalise_domain(domain.to_s.strip)
      return nil if domain.empty?

      listed = domains
      return domain if listed.include?(domain)

      labels = domain.split(".")
      return nil if labels.size <= 2 # no parent that is not a suffix

      registrable = PublicSuffix.domain(unicode_labels(labels).join("."))
      return nil if registrable.nil?

      parents = labels.size - registrable.count(".") - 1
      (1..parents).map { labels.drop(it).join(".") }.find { listed.include?(it) }
    rescue PublicSuffix::Error
      nil
    end

    # Each label in Unicode where it decodes, as written where it does not. A
    # malformed xn-- label (anyone can put one in front of a wildcard throwaway
    # domain) must neither hide the listed parent nor escape as an error: SimpleIDN
    # raises plain RangeError, not only its ConversionError, on some of them.
    def unicode_labels(labels)
      labels.map do |label|
        SimpleIDN.to_unicode(label)
      rescue StandardError
        label
      end
    end

    # Reloaded when a file changes, so a refresh reaches a running worker
    # without a restart. Keyed on more than the mtime, which two installs within
    # one timestamp tick can share. Should a download vanish between the check
    # and the read (a cleared storage volume), the vendored copy stands in.
    def domains
      domains_from(files)
    rescue Errno::ENOENT
      domains_from([ VENDORED_PATH ])
    end

    def domains_from(files)
      key = files.map { |file| file.stat.then { [ file, it.mtime, it.ino, it.size ] } }
      @mutex.synchronize do
        if @loaded_from != key
          @domains = files.flat_map { read(it) }.to_set
          @loaded_from = key
        end
        @domains
      end
    end

    def reset! = @mutex.synchronize { @domains = @loaded_from = nil }

    # The files are already normalised: Source#parse writes the downloads, and
    # the vendored copy is one.
    def read(file)
      file.readlines(chomp: true).reject { it.empty? || it.start_with?("#") }
    end
  end
end
