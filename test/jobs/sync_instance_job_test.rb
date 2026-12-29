require "test_helper"

class SyncInstanceJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @instance = instances(:alpha)
    @instance.update!(sync_moderator: moderators(:avery))
  end

  def pending_ids = @instance.registration_requests.pending.pluck(:mastodon_account_id)

  test "mirrors new requests" do
    stub_pending_accounts(@instance,
      accounts: still_pending_payloads + [ admin_account_payload(id: 5000, username: "newcomer") ])

    assert_difference -> { @instance.registration_requests.count }, 1 do
      SyncInstanceJob.perform_now(@instance)
    end

    record = @instance.registration_requests.find_by(mastodon_account_id: "5000")
    assert_equal "newcomer", record.username
    assert_equal "198.51.100.5", record.ip.to_s
    assert record.flags_count >= 0
  end

  test "is idempotent: running twice creates one record" do
    stub_pending_accounts(@instance, accounts: still_pending_payloads + [ admin_account_payload(id: 5000) ])

    SyncInstanceJob.perform_now(@instance)
    assert_no_difference -> { @instance.registration_requests.count } do
      SyncInstanceJob.perform_now(@instance)
    end
  end

  test "a request that vanished and reads back approved is marked approved elsewhere" do
    existing = registration_requests(:pending_alpha)
    # Only this one leaves the queue; the rest are still upstream, so the
    # mass-resolve guard stays out of it.
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id,
      body: { "id" => existing.mastodon_account_id, "approved" => true })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "approved_elsewhere", existing.reload.status
    assert existing.resolved_at.present?
  end

  test "a request that vanished and 404s is marked rejected elsewhere" do
    existing = registration_requests(:pending_alpha)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "rejected_elsewhere", existing.reload.status
  end

  # Mastodon deletes accounts that never confirm their email after 7 days, and
  # that 404 looks exactly like a rejection.
  test "an unconfirmed request that vanished after a week is marked expired, not rejected" do
    existing = registration_requests(:pending_alpha)
    existing.update_columns(confirmed: false, signed_up_at: 8.days.ago, confirmation_requested_at: 8.days.ago)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "expired", existing.reload.status
  end

  test "an unconfirmed request that vanished within the week can only have been rejected" do
    existing = registration_requests(:pending_alpha)
    existing.update_columns(confirmed: false, signed_up_at: 2.days.ago, confirmation_requested_at: 2.days.ago)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "rejected_elsewhere", existing.reload.status
  end

  # Mastodon's cleanup deletes unconfirmed accounts whether or not they were
  # approved, and approved rows never show up in the pending list.
  test "an approved account that never confirmed and was deleted is marked expired" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    existing.reload
    assert_equal "expired", existing.status
    assert_in_delta 8.days.ago, existing.resolved_at, 1.minute, "retention counts from the decision"
    assert_equal 1, @instance.sync_runs.order(:id).last.records_resolved
  end

  # Unconfirmed with no confirmation_requested_at, which would read as a rejection.
  test "a postponed account approved and then deleted is expired, not rejected" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    assert_nil existing.confirmation_requested_at
    assert_equal "rejected_elsewhere", existing.deleted_upstream_status
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "expired", existing.reload.status
  end

  test "an approved account that has since confirmed is not asked about again" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    read_back = stub_admin_account(@instance, id: existing.mastodon_account_id,
      body: admin_account_payload(id: existing.mastodon_account_id, "approved" => true, "confirmed" => true))

    2.times { SyncInstanceJob.perform_now(@instance) }

    existing.reload
    assert_equal "approved", existing.status
    assert existing.confirmed?
    assert_requested read_back, times: 1
  end

  test "an approved account that has since confirmed counts as updated" do
    existing = approved_unconfirmed(resolved_at: 1.day.ago)
    SyncInstanceJob.perform_now(@instance)
    existing.update_columns(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id,
      body: admin_account_payload(id: existing.mastodon_account_id, "approved" => true, "confirmed" => true))

    SyncInstanceJob.perform_now(@instance)

    assert_equal 1, @instance.sync_runs.order(:started_at).last.records_updated
  end

  test "an approved account still unconfirmed upstream stays approved" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id,
      body: admin_account_payload(id: existing.mastodon_account_id, "approved" => true, "confirmed" => false))

    SyncInstanceJob.perform_now(@instance)

    existing.reload
    assert_equal "approved", existing.status
    refute existing.confirmed?
  end

  test "an approval younger than the lifetime is not read back" do
    existing = approved_unconfirmed(resolved_at: 6.days.ago)

    SyncInstanceJob.perform_now(@instance)

    assert_not_requested :get, "#{@instance.base_url}/api/v1/admin/accounts/#{existing.mastodon_account_id}"
    assert_equal "approved", existing.reload.status
  end

  # Mastodon's clock started at signup, so the account can be gone long before
  # a week has passed since a late approval.
  test "an approval late in the confirmation window is read back once that window ends" do
    existing = approved_unconfirmed(resolved_at: 1.day.ago)
    existing.update_columns(confirmation_requested_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "expired", existing.reload.status
  end

  test "an approved account that expires stops flagging its counterparts on other instances" do
    existing = registration_requests(:jules_alpha)
    counterpart = registration_requests(:jules_beta)
    existing.update_columns(status: "approved", confirmed: false, resolved_at: 8.days.ago, ip: "198.51.100.77")
    counterpart.update_columns(ip: "198.51.100.77")
    counterpart.reload.recompute_flags!
    rule = Flags::IpActiveElsewhere.rule_name
    assert counterpart.flags.exists?(rule:)
    stub_pending_accounts(@instance, accounts: still_pending_payloads)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    perform_enqueued_jobs(only: RecomputeFlagsJob) { SyncInstanceJob.perform_now(@instance) }

    refute counterpart.flags.exists?(rule:)
  end

  test "an approved account Mastodon will not show is left alone" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 403,
      body: { "error" => "This action is not allowed" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "approved", existing.reload.status
    assert_equal "succeeded", @instance.sync_runs.order(:started_at).last.status
  end

  test "Mastodon failing on an approved account does not fail a sync that already worked" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 500, body: { "error" => "boom" })

    assert_no_enqueued_jobs(only: SyncInstanceJob) { SyncInstanceJob.perform_now(@instance) }

    assert_equal "approved", existing.reload.status
    assert_equal "succeeded", @instance.sync_runs.order(:started_at).last.status
    assert_nil @instance.reload.last_sync_error
    assert @instance.last_synced_at
  end

  test "a rejected token on an approved account still rotates the sync moderator" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 401,
      body: { "error" => "The access token is invalid" })

    assert_raises(Mastodon::Unauthorized) { SyncInstanceJob.perform_now(@instance) }

    assert moderators(:avery).reload.token_invalidated_at
  end

  test "a page that merely mentions confirmed does not count as confirmed" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_request(:get, "#{@instance.base_url}/api/v1/admin/accounts/#{existing.mastodon_account_id}")
      .to_return(status: 200, body: "<html>Your booking is confirmed</html>", headers: { "Content-Type" => "text/html" })

    SyncInstanceJob.perform_now(@instance)

    refute existing.reload.confirmed?
  end

  test "a failed walk does not read approved accounts back" do
    existing = approved_unconfirmed(resolved_at: 8.days.ago)
    stub_request(:get, "#{@instance.base_url}/api/v2/admin/accounts")
      .with(query: hash_including({ "status" => "pending" }))
      .to_return(status: 500, body: { "error" => "boom" }.to_json,
        headers: { "Content-Type" => "application/json" })

    SyncInstanceJob.perform_now(@instance)

    assert_not_requested :get, "#{@instance.base_url}/api/v1/admin/accounts/#{existing.mastodon_account_id}"
  end

  test "departures and unconfirmed approvals share one verification cap" do
    departed = registration_requests(:pending_alpha)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: departed))
    SyncInstanceJob::VERIFICATION_CAP.times do |i|
      @instance.registration_requests.create!(mastodon_account_id: (6000 + i).to_s, username: "approved#{i}",
        signed_up_at: 9.days.ago, status: "approved", confirmed: false, resolved_at: 8.days.ago)
    end
    read_backs = stub_request(:get, %r{\A#{Regexp.escape(@instance.base_url)}/api/v1/admin/accounts/\d+\z})
      .to_return(status: 200, body: { "approved" => false, "confirmed" => false }.to_json,
        headers: { "Content-Type" => "application/json" })

    SyncInstanceJob.perform_now(@instance)

    assert_requested read_backs, times: SyncInstanceJob::VERIFICATION_CAP
    assert_requested :get, "#{@instance.base_url}/api/v1/admin/accounts/#{departed.mastodon_account_id}"
  end

  # With "postpone confirmation emails", accounts start frozen and unconfirmed,
  # and stay that way until a moderator acts.
  test "a signup whose confirmation mail is postponed lands in the queue" do
    stub_pending_accounts(@instance, accounts: still_pending_payloads +
      [ admin_account_payload(id: 5000, username: "postponed", "confirmed" => false, "disabled" => true) ])

    SyncInstanceJob.perform_now(@instance)

    request = @instance.registration_requests.find_by!(mastodon_account_id: "5000")
    assert request.awaiting_review?
    assert request.awaiting_since
  end

  test "a postponed signup re-enabled in Mastodon leaves the queue until it confirms" do
    stub_pending_accounts(@instance, accounts: still_pending_payloads +
      [ admin_account_payload(id: 5000, username: "postponed", "confirmed" => false, "disabled" => false) ])
    existing = @instance.registration_requests.create!(mastodon_account_id: "5000", username: "postponed",
      signed_up_at: 1.day.ago, confirmed: false, disabled: true)
    assert existing.awaiting_since

    SyncInstanceJob.perform_now(@instance)

    refute existing.reload.awaiting_review?
    assert_in_delta Time.current, existing.confirmation_requested_at, 1.minute, "the mail goes out now, not at signup"
  end

  # Mastodon's cleanup skips accounts that were never sent the mail, so an old
  # one vanishing can only be a rejection.
  test "a postponed request that vanished after a week was rejected, not expired" do
    existing = registration_requests(:pending_alpha)
    existing.update_columns(confirmed: false, disabled: true, signed_up_at: 8.days.ago)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id, status: 404,
      body: { "error" => "Record not found" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "rejected_elsewhere", existing.reload.status
  end

  test "a request missing from one page but still pending upstream is left alone" do
    existing = registration_requests(:pending_alpha)
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: existing))
    stub_admin_account(@instance, id: existing.mastodon_account_id,
      body: { "id" => existing.mastodon_account_id, "approved" => false })

    SyncInstanceJob.perform_now(@instance)

    assert_equal "pending", existing.reload.status,
      "a pagination artefact must not be mistaken for a decision"
  end

  # The dangerous failure mode: a half-finished walk looks exactly like "every
  # applicant was actioned upstream".
  test "a walk that fails part-way resolves nothing at all" do
    before = pending_ids.sort

    stub_request(:get, "#{@instance.base_url}/api/v2/admin/accounts")
      .with(query: hash_including({ "status" => "pending" }))
      .to_return(status: 500, body: { "error" => "boom" }.to_json,
        headers: { "Content-Type" => "application/json" })

    SyncInstanceJob.perform_now(@instance)

    assert_equal before, pending_ids.sort, "a partial walk must never resolve anything"
    assert_equal "failed", @instance.sync_runs.order(:started_at).last.status
    assert @instance.reload.last_sync_error.present?,
      "a failed walk must not look like a clean sync"
  end

  test "moderators read what is wrong, and the sync history keeps the detail" do
    stub_request(:get, "#{@instance.base_url}/api/v2/admin/accounts")
      .with(query: hash_including({ "status" => "pending" }))
      .to_raise(Faraday::ConnectionFailed.new("getaddrinfo: nodename nor servname provided"))

    SyncInstanceJob.perform_now(@instance)

    assert_equal "Waterhole can't reach #{@instance.domain}. It keeps trying.", @instance.reload.last_sync_error
    assert_match(/Stopped after 0 pages: .*getaddrinfo/, @instance.sync_runs.order(:started_at).last.error_message)
  end

  # A moderator clearing the whole queue in Mastodon's admin UI is a normal
  # thing to do, not a data problem.
  test "resolves a queue that was emptied upstream all at once" do
    stub_pending_accounts(@instance, accounts: [])
    departed = @instance.registration_requests.pending.to_a
    departed.each do |request|
      stub_admin_account(@instance, id: request.mastodon_account_id,
        body: { "id" => request.mastodon_account_id, "approved" => true })
    end

    SyncInstanceJob.perform_now(@instance)

    assert_empty pending_ids
    assert_equal "succeeded", @instance.sync_runs.order(:started_at).last.status
  end

  # What a short walk produces: every missing row reads back as still pending.
  test "a walk that comes back empty but reads back pending resolves nothing" do
    stub_pending_accounts(@instance, accounts: [])
    before = pending_ids.sort
    @instance.registration_requests.pending.each do |request|
      stub_admin_account(@instance, id: request.mastodon_account_id,
        body: { "id" => request.mastodon_account_id, "approved" => false })
    end

    SyncInstanceJob.perform_now(@instance)

    assert_equal before, pending_ids.sort
  end

  test "a request resolved on Mastodon's word is pending again when it reappears" do
    %w[expired rejected_elsewhere approved_elsewhere].each do |status|
      existing = registration_requests(:pending_alpha)
      existing.update_columns(status:, resolved_at: 1.hour.ago)
      stub_pending_accounts(@instance, accounts: pending_account_payloads(@instance) + [
        admin_account_payload(id: existing.mastodon_account_id, username: existing.username)
      ])

      SyncInstanceJob.perform_now(@instance)

      assert_equal "pending", existing.reload.status, "#{status} should have been reopened"
    end
  end

  test "a dead sync token is invalidated and sync rotates to another moderator" do
    stub_request(:get, "#{@instance.base_url}/api/v2/admin/accounts")
      .with(query: hash_including({ "status" => "pending" }))
      .to_return(status: 401, body: { "error" => "unauthorized" }.to_json,
        headers: { "Content-Type" => "application/json" })

    assert_raises(Mastodon::Unauthorized) { SyncInstanceJob.perform_now(@instance) }

    assert moderators(:avery).reload.token_invalidated_at.present?
    assert_equal moderators(:blake), @instance.reload.sync_moderator,
      "sync should carry on with someone else's token rather than stop dead"
  end

  test "a sync token whose owner lost the role is dropped and sync rotates" do
    stub_request(:get, "#{@instance.base_url}/api/v2/admin/accounts")
      .with(query: hash_including({ "status" => "pending" }))
      .to_return(status: 403, body: { "error" => "This action is not allowed" }.to_json,
        headers: { "Content-Type" => "application/json" })

    assert_raises(Mastodon::Forbidden) { SyncInstanceJob.perform_now(@instance) }

    assert moderators(:avery).reload.token_invalidated_at.present?
    assert_equal moderators(:blake), @instance.reload.sync_moderator
  end

  # Regression: only Mastodon errors used to close the run, so a bug left it
  # "running" forever with nothing on the instance page.
  test "an unexpected error fails the run and is recorded" do
    stub_pending_accounts(@instance, accounts: [ admin_account_payload(id: 9901) ])

    mapper = RegistrationRequests::Mapper.singleton_class
    mapper.alias_method :original_call, :call
    mapper.define_method(:call) { |_| raise TypeError, "boom" }
    begin
      assert_raises(TypeError) { SyncInstanceJob.perform_now(@instance) }
    ensure
      mapper.alias_method :call, :original_call
      mapper.remove_method :original_call
    end

    run = @instance.sync_runs.order(:started_at).last
    assert_equal "failed", run.status
    assert run.finished_at
    assert_match(/TypeError: boom/, run.error_message)
    assert_match(/went wrong in Waterhole/, @instance.reload.last_sync_error)
  end

  test "does nothing for an instance that is not admitted" do
    @instance.update!(status: "revoked")

    assert_no_difference -> { SyncRun.count } do
      SyncInstanceJob.perform_now(@instance)
    end
  end

  test "records a sync run with counts" do
    stub_pending_accounts(@instance,
      accounts: [ admin_account_payload(id: 5000) ] + still_pending_payloads)

    SyncInstanceJob.perform_now(@instance)

    run = @instance.sync_runs.order(:started_at).last
    assert_equal "succeeded", run.status
    assert_equal @instance.registration_requests.pending.count, run.records_seen
    assert run.finished_at.present?
  end

  test "stamps last_seen_in_queue_at on every request it sees, with the run's start time" do
    stub_pending_accounts(@instance,
      accounts: [ admin_account_payload(id: 5000) ] + still_pending_payloads)

    SyncInstanceJob.perform_now(@instance)

    run = @instance.sync_runs.order(:started_at).last
    seen = @instance.registration_requests.pending
    assert seen.any?
    assert seen.all? { it.last_seen_in_queue_at == run.started_at },
      "new and existing rows alike carry the run's start time"
  end

  test "does not stamp a request that was not in the queue" do
    gone = registration_requests(:pending_alpha)
    gone.update_columns(last_seen_in_queue_at: 1.day.ago)
    stamp = gone.reload.last_seen_in_queue_at
    stub_pending_accounts(@instance, accounts: still_pending_payloads(except: gone))
    stub_admin_account(@instance, id: gone.mastodon_account_id,
      body: { "id" => gone.mastodon_account_id, "approved" => false })

    SyncInstanceJob.perform_now(@instance)

    assert_equal stamp, gone.reload.last_seen_in_queue_at
  end

  # The point of stamping in bulk: a run that finds nothing new must not write,
  # recompute flags or tell open browsers to refresh, once per pending row.
  test "a second run over unchanged data rewrites nothing and broadcasts nothing" do
    payloads = still_pending_payloads
    stub_pending_accounts(@instance, accounts: payloads)
    SyncInstanceJob.perform_now(@instance) # settle enrichment and derived fields
    perform_enqueued_jobs(only: LookupMailInfrastructureJob)
    clear_enqueued_jobs

    before = @instance.registration_requests.pending.pluck(:id, :updated_at).to_h
    first_stamp = @instance.registration_requests.pending.pick(:last_seen_in_queue_at)

    travel 5.minutes do
      assert_no_enqueued_jobs do
        SyncInstanceJob.perform_now(@instance)
      end
    end

    after = @instance.registration_requests.pending.pluck(:id, :updated_at).to_h
    assert_equal before, after, "unchanged rows must not be saved"
    assert_operator @instance.registration_requests.pending.pick(:last_seen_in_queue_at), :>, first_stamp,
      "but they still count as seen"
    run = @instance.sync_runs.order(:started_at).last
    assert_equal 0, run.records_updated
  end

  test "the mail servers are looked up outside the sync, and asked for until there is an answer" do
    stub_pending_accounts(@instance, accounts: still_pending_payloads)
    lookups = -> { enqueued_jobs.count { it["job_class"] == "LookupMailInfrastructureJob" } }

    SyncInstanceJob.perform_now(@instance)
    expected = @instance.registration_requests.pending.where.not(email_domain: nil).count
    assert_operator expected, :>, 0
    assert_equal expected, lookups.call

    # Nothing answered, a resolver outage say: the next pass asks again.
    clear_enqueued_jobs
    SyncInstanceJob.perform_now(@instance)
    assert_equal expected, lookups.call

    perform_enqueued_jobs(only: LookupMailInfrastructureJob)
    clear_enqueued_jobs
    SyncInstanceJob.perform_now(@instance)
    assert_equal 0, lookups.call
  end

  test "a domain that just failed to answer is left alone for a while" do
    previous = Rails.cache
    stub_pending_accounts(@instance, accounts: still_pending_payloads)
    SyncInstanceJob.perform_now(@instance)
    clear_enqueued_jobs

    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    failing = Class.new { def mx_records(_name) = raise(Resolv::ResolvTimeout, "no answer") }.new
    @instance.registration_requests.pending.where.not(email_domain: nil).distinct.pluck(:email_domain).each do |domain|
      MailInfrastructure::Lookup.stub_resolver(failing) do
        assert_raises(Resolv::ResolvTimeout) { MailInfrastructure::Lookup.call(domain) }
      end
    end

    SyncInstanceJob.perform_now(@instance)
    assert_equal 0, enqueued_jobs.count { it["job_class"] == "LookupMailInfrastructureJob" }
  ensure
    Rails.cache = previous
  end

  test "a request whose upstream data changed is still saved and broadcast" do
    existing = registration_requests(:pending_alpha)
    payloads = still_pending_payloads
    stub_pending_accounts(@instance, accounts: payloads)
    SyncInstanceJob.perform_now(@instance)
    perform_enqueued_jobs(only: LookupMailInfrastructureJob)
    clear_enqueued_jobs

    changed = payloads.map do |payload|
      next payload unless payload["id"] == existing.mastodon_account_id

      payload.merge("invite_request" => "Something entirely different this time.")
    end
    stub_pending_accounts(@instance, accounts: changed)

    SyncInstanceJob.perform_now(@instance)

    streams = enqueued_jobs.select { it["job_class"] == "Turbo::Streams::BroadcastStreamJob" }
      .map { it["arguments"].first }.uniq
    assert_includes streams, existing.to_gid_param
    assert_equal [ existing.to_gid_param, "#{@instance.to_gid_param}:registration_requests" ].sort, streams.sort,
      "only the changed request and the instance's queue are told to refresh"
    assert_equal "Something entirely different this time.", existing.reload.invite_request
  end

  test "syncs of one instance share a concurrency key, syncs of different instances do not" do
    alpha, beta = instances(:alpha), instances(:beta)

    assert_equal SyncInstanceJob.new(alpha).concurrency_key, SyncInstanceJob.new(alpha).concurrency_key
    assert_not_equal SyncInstanceJob.new(alpha).concurrency_key, SyncInstanceJob.new(beta).concurrency_key
  end

  # Solid Queue enforces the limit, and the test adapter ignores it, so enqueue
  # through the real adapter. Called directly rather than by swapping the job
  # class's adapter, which would leave that class pinned to it for every later
  # test in the process.
  test "a second sync of an instance that is already queued is discarded, other instances are not" do
    alpha, beta = instances(:alpha), instances(:beta)
    adapter = ActiveJob::QueueAdapters::SolidQueueAdapter.new

    assert_difference -> { SolidQueue::ReadyExecution.count }, 2 do
      [ alpha, alpha, beta ].each { adapter.enqueue(SyncInstanceJob.new(it)) }
    end
    assert_equal 0, SolidQueue::BlockedExecution.count, "discarded, not held back to run later"
    assert_equal 2, SolidQueue::Job.where(class_name: "SyncInstanceJob").count
  end

  # A refresh broadcast should never queue behind a sync. Solid Queue takes the
  # lowest priority number first, and the Turbo jobs carry no priority (0).
  test "syncs queue behind broadcasts" do
    adapter = ActiveJob::QueueAdapters::SolidQueueAdapter.new
    adapter.enqueue(SyncInstanceJob.new(instances(:alpha)))
    adapter.enqueue(Turbo::Streams::BroadcastStreamJob.new("stream", content: "<turbo-stream></turbo-stream>"))

    ready = SolidQueue::ReadyExecution.ordered.map { it.job.class_name }

    assert_equal [ "Turbo::Streams::BroadcastStreamJob", "SyncInstanceJob" ], ready
  end

  private

  def still_pending_payloads(except: nil) = pending_account_payloads(@instance, except:)

  # Stubs the pending list without it, so the row is only reached by being read back.
  def approved_unconfirmed(resolved_at:)
    registration_requests(:pending_alpha).tap do |request|
      request.update_columns(status: "approved", confirmed: false, resolved_at:)
      stub_pending_accounts(@instance, accounts: still_pending_payloads)
    end
  end
end
