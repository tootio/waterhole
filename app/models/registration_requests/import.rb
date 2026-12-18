module RegistrationRequests
  # One account from Mastodon's pending list, saved as a registration request
  # with everything that is worked out when it is seen: country and network,
  # flags, and the lookup of its mail servers.
  #
  # The sync's own step, kept apart so that waterhole:dev:registrations creates
  # its demo requests the same way, and they can't drift from real ones.
  module Import
    module_function

    # :created, :updated, or nil when nothing changed.
    def call(instance, payload)
      attributes = Mapper.call(payload)
      record = instance.registration_requests
        .find_or_initialize_by(mastodon_account_id: attributes[:mastodon_account_id])
      created = record.new_record?

      record.assign_attributes(attributes)
      # Before the changed? check below, or an enrichment-only change would not
      # recompute the datacenter_asn flag.
      Enrichment.apply(record)
      # A row that reappears in the pending list is pending again, whatever we
      # last believed.
      record.status = "pending" if record.resolved_upstream?
      changed = record.changed?
      # Skipped when nothing changed: a no-op save still runs the commit
      # callbacks, i.e. a refresh broadcast per pending row on every run.
      record.save! if changed

      # Deliberately find_or_initialize + save! rather than upsert_all: model
      # callbacks and flag recomputation depend on it, and at this volume the extra
      # writes are irrelevant. If this ever moves to upsert_all, flags and
      # broadcasts must be re-driven explicitly.
      # The other side of cross-instance matches is refreshed by the model
      # itself (RegistrationRequest#refresh_cross_instance_counterparts), so it
      # also happens for decisions and departures, not only here.
      record.recompute_flags! if created || changed

      # After the save: the job needs the row. It flags the request itself once it
      # has an answer.
      if record.needs_mail_infrastructure_lookup? && !MailInfrastructure::Lookup.recently_failed?(record.email_domain)
        LookupMailInfrastructureJob.perform_later(record)
      end

      if created then :created
      elsif changed then :updated
      end
    rescue ActiveRecord::RecordNotUnique
      retry
    end
  end
end
