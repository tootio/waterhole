namespace :waterhole do
  namespace :domain_lists do
    desc "Download the disposable email domain lists now, and show their status"
    task refresh_disposable_email_domains: :environment do
      RefreshDisposableEmailDomainsJob.perform_now
      Rake::Task["waterhole:domain_lists:status"].invoke
    end

    desc "Show which disposable email domain lists are in use and how fresh they are"
    task status: :environment do
      lists = DomainLists::DisposableEmailDomains

      lists::SOURCES.each do |source|
        fetched_at = source.fetched_at
        state =
          if !source.installed? then "NOT DOWNLOADED (#{source.vendored ? "using the vendored copy" : "not in use"})"
          elsif source.stale?   then "STALE (fetched #{fetched_at&.to_fs(:db) || "never"})"
          else "ok (fetched #{fetched_at.to_fs(:db)})"
          end

        puts "  #{source.name}: #{state}"
        error = source.metadata["error"]
        puts "    last error: #{error}" if error.present?
      end
      puts "  #{lists.domains.size} domains in all"
    end
  end
end
