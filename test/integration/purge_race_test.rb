require "test_helper"

# Two real connections, so no wrapping transaction: the purge and whatever it
# races have to see and block each other.
class PurgeRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @applicant = registration_requests(:rejected_alpha)
    @applicant.update!(resolved_at: 200.days.ago)
  end

  teardown do
    PurgedRegistration.delete_all
    PurgedRegistrationStat.delete_all
    Note.delete_all
    Flag.delete_all
  end

  # Recomputing locks the request, then changes its flags. A purge that deleted
  # the flags before it locked the request deadlocked with it.
  test "a purge waits for a recompute of the same request" do
    @applicant.flags.create!(rule: "email_active_elsewhere", severity: :warning)

    purge_while_locked { @applicant.recompute_flags! }

    refute RegistrationRequest.exists?(@applicant.id)
  end

  # Deleting a note also updates the request's notes_count, so it has to take the
  # request first too.
  test "deleting a note waits for a purge of its request" do
    note = @applicant.notes.create!(moderator: moderators(:avery), body: "Spam, obviously.")
    sign_in_as moderators(:avery)

    while_locked(-> { delete note_path(note) }) { @applicant.purge! }

    assert_response :not_found
    refute Note.exists?(note.id)
  end

  # A reply's foreign keys lock the note it answers, then the request.
  test "posting a reply waits for a purge of its request" do
    note = @applicant.notes.create!(moderator: moderators(:avery), body: "Spam, obviously.")
    sign_in_as moderators(:avery)

    while_locked(reply_to(note)) { @applicant.purge! }

    assert_response :not_found
    assert_equal 0, Note.where(registration_request_id: @applicant.id).count
  end

  test "posting a reply waits for the note it answers being deleted" do
    note = @applicant.notes.create!(moderator: moderators(:avery), body: "Spam, obviously.")
    sign_in_as moderators(:avery)

    while_locked(reply_to(note)) { note.destroy! }

    assert_equal 0, Note.where(registration_request_id: @applicant.id).count
  end

  test "a request someone else purges first is counted once, and the rest still go" do
    # Signed up recently enough for the hourly recount to need the purge on record.
    @applicant.update!(signed_up_at: 2.days.ago)
    other = registration_requests(:pending_alpha)
    other.update!(status: "rejected", resolved_at: 200.days.ago, signed_up_at: 2.days.ago)

    purge_while_locked { RegistrationRequest.find(@applicant.id).purge! }

    refute RegistrationRequest.exists?(@applicant.id)
    refute RegistrationRequest.exists?(other.id)
    assert_equal 2, PurgedRegistrationStat.sum(:signups)
  end

  private

  # The path is worked out here, since a purged request no longer has one.
  def reply_to(note)
    path = registration_request_notes_path(@applicant)
    -> { post path, params: { note: { body: "Agreed.", parent_id: note.id } } }
  end

  def purge_while_locked(&) = while_locked(-> { PurgeResolvedRequestsJob.perform_now }, &)

  # Runs the block holding the request's row lock, once `other`, on a connection
  # of its own, is waiting for this one.
  def while_locked(other)
    thread = nil
    @applicant.with_lock do
      thread = Thread.new { Rails.application.executor.wrap { other.call } }
      thread.report_on_exception = false
      wait_until_blocking(thread)
      yield
    end
    thread.value
  ensure
    thread&.kill&.join
  end

  # pg_locks rather than pg_stat_activity, which stays as first read for the
  # whole transaction.
  def wait_until_blocking(thread)
    Timeout.timeout(10) do
      until blocking?
        thread.value unless thread.alive?
        sleep 0.01
      end
    end
  end

  def blocking?
    RegistrationRequest.uncached do
      RegistrationRequest.connection.select_value(<<~SQL)
        SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY (pg_blocking_pids(pid)))
      SQL
    end
  end
end
