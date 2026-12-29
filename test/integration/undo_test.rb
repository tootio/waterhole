require "test_helper"

# A decision made in the web UI is held for Decision::UNDO_FOR before it goes to
# Mastodon, and can be undone until then.
class UndoTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @avery = moderators(:avery)
    @blake = moderators(:blake)
    @pending = registration_requests(:pending_alpha)
    @claimed = registration_requests(:claimed_alpha) # held by Blake
    @claimed.update_columns(claimed_at: 5.minutes.ago)
    @instance = instances(:alpha)
    sign_in_as @avery
  end

  test "a decision is held, not sent, and every page offers to undo it" do
    freeze_time
    assert_enqueued_with(job: SendHeldDecisionJob, at: Decision::UNDO_FOR.from_now) { decide "reject" }

    assert_not_requested :post, /admin\/accounts/
    assert_equal "pending", @pending.reload.status
    get herds_path
    assert_select "#undo_tray", text: /Rejecting\s+@#{@pending.username}/
    assert_select "#undo_tray form[action=?]", registration_request_decision_path(@pending)
  end

  test "it is sent once the time to undo it is over" do
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "reject")
    decide "reject"

    time_passes

    assert_equal "rejected", @pending.reload.status
    assert @pending.decision.state_succeeded?
    assert_equal @avery, @pending.decision.moderator
  end

  test "an undone decision never reaches Mastodon" do
    decide "reject"
    delete registration_request_decision_path(@pending)

    assert_match(/Undone/, flash[:notice])
    assert_nil @pending.reload.decision
    time_passes
    assert_not_requested :post, /admin\/accounts/
    assert_equal "pending", @pending.reload.status
  end

  test "undo returns to the request, in the list the moderator was working through" do
    decide "reject"
    delete registration_request_decision_path(@pending),
      headers: { "Referer" => registration_request_url(@claimed, sort: "oldest", host: "evil.example") }

    assert_redirected_to registration_request_path(@pending, sort: "oldest")
  end

  test "undoing too late says so and changes nothing" do
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "reject")
    decide "reject"
    time_passes

    delete registration_request_decision_path(@pending)

    assert_match(/Too late/, flash[:alert])
    assert @pending.reload.decision.state_succeeded?
  end

  test "changing one's mind starts the wait over" do
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "approve")
    decide "reject"
    travel 6.seconds
    decide "approve"

    travel 6.seconds # past the first job's time
    SendHeldDecisionJob.perform_now(@pending.reload.decision)
    assert @pending.reload.decision.state_held?

    time_passes
    assert_equal "approved", @pending.reload.status
  end

  test "sending twice reaches Mastodon once" do
    decision = held_by(@avery)
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "reject")
    travel Decision::UNDO_FOR + 1.second

    2.times { SendHeldDecisionJob.perform_now(Decision.find(decision.id)) }

    assert_requested :post, /reject/, times: 1
    assert @pending.reload.decision.state_succeeded?
  end

  test "a colleague can neither overrule nor undo what is held" do
    held_by(@blake)

    decide "approve"
    assert_match(/Blake already decided to reject/, flash[:alert])
    post registration_request_decision_path(@pending, decision_action: "approve"), as: :json
    assert_response :conflict
    delete registration_request_decision_path(@pending)
    assert_match(/Only Blake/, flash[:alert])

    assert_equal @blake, @pending.reload.decision.moderator
    assert @pending.decision.state_held?
    get registration_request_path(@pending)
    assert_select "section", text: /Blake\s+decided to\s+reject/
    assert_select "#undo_tray form", count: 0
  end

  test "and next skips what a colleague is already deciding" do
    held_by(@blake, @claimed)

    post registration_request_decision_path(@pending, decision_action: "approve", advance: 1)

    assert_redirected_to registration_request_path(registration_requests(:jules_alpha))
  end

  test "the queue says what is being decided" do
    decide "reject"
    get registration_requests_path

    assert_select "##{ActionView::RecordIdentifier.dom_id(@pending)}", text: /Being rejected/
  end

  test "a failure reaches the moderator on whatever page they are, and shows in the queue" do
    stub_decision_forbidden(@instance, id: @pending.mastodon_account_id)
    stub_admin_account(@instance, id: @pending.mastodon_account_id,
      body: { "id" => @pending.mastodon_account_id, "approved" => false })
    decide "approve"

    streams = capture_turbo_stream_broadcasts([ @avery, :decisions ]) { time_passes }

    problem = streams.find { it["target"] == "decision_problems" }
    assert_match(/Could not approve @#{@pending.username}.*Manage Users/m, problem.to_html)
    get registration_requests_path
    assert_select "##{ActionView::RecordIdentifier.dom_id(@pending)}", text: /Approve failed/
  end

  test "Mastodon being down keeps the decision and says so" do
    stub_request(:post, "#{@instance.base_url}/api/v1/admin/accounts/#{@pending.mastodon_account_id}/reject").to_timeout
    decision = held_by(@avery)
    travel Decision::UNDO_FOR + 1.second

    streams = capture_turbo_stream_broadcasts([ @avery, :decisions ]) do
      assert_enqueued_with(job: PushDecisionJob) { SendHeldDecisionJob.perform_now(decision) }
    end

    assert decision.reload.state_pending?
    assert_match(/not responding/, streams.map(&:to_html).join)
  end

  test "undoing updates the tray in other tabs" do
    decide "reject"

    streams = capture_turbo_stream_broadcasts([ @avery, :decisions ]) { delete registration_request_decision_path(@pending) }

    assert_equal %w[undo_tray], streams.map { it["target"] }
    assert_no_match @pending.username, streams.first.to_html
  end

  test "what was decided otherwise meanwhile leaves the tray" do
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "approve")
    decide "reject"
    post registration_request_decision_path(@pending, decision_action: "approve"), as: :json
    assert_response :success

    streams = capture_turbo_stream_broadcasts([ @avery, :decisions ]) { time_passes }

    assert_equal %w[undo_tray], streams.map { it["target"] }
    assert_equal "approved", @pending.reload.status
  end

  test "anyone can send a colleague's decision that is overdue" do
    stub_decision(@instance, id: @pending.mastodon_account_id, action: "reject")
    held_by(@blake).update!(due_at: 5.minutes.ago)

    get registration_request_path(@pending)
    assert_select "button", text: "Try now"
    post registration_request_decision_path(@pending, decision_action: "reject", now: 1)

    assert_equal "rejected", @pending.reload.status
  end

  test "an answer that nobody expected ends in a failure, not in silence" do
    stub_request(:post, "#{@instance.base_url}/api/v1/admin/accounts/#{@pending.mastodon_account_id}/reject")
      .to_return(status: 200, body: '{"id":', headers: { "Content-Type" => "application/json" })
    decide "reject"

    streams = capture_turbo_stream_broadcasts([ @avery, :decisions ]) do
      assert_error_reported(Faraday::ParsingError) { time_passes }
    end

    assert @pending.reload.decision.state_failed?
    assert_equal %w[decision_problems undo_tray], streams.map { it["target"] }.sort
    assert_match(/Something went wrong in Waterhole/, streams.map(&:to_html).join)
  end

  # --- a colleague's claim ---------------------------------------------------

  test "only a colleague's fresh claim asks before deciding" do
    get registration_request_path(@pending)
    assert_select "form[action*=decision][data-turbo-confirm]", count: 0

    get registration_request_path(@claimed)
    assert_select "form[action*=decision][data-turbo-confirm*='Blake claimed this']", count: 4

    @claimed.update_columns(claimed_at: 5.hours.ago)
    get registration_request_path(@claimed)
    assert_select "form[action*=decision][data-turbo-confirm]", count: 0
  end

  test "a claim the page did not know about yet stops the decision" do
    post registration_request_decision_path(@claimed, decision_action: "reject")

    assert_nil @claimed.reload.decision
    assert_match(/Blake claimed this in the meantime/, flash[:alert])

    post registration_request_decision_path(@claimed, decision_action: "reject", despite_claim: 1)
    assert @claimed.reload.decision.state_held?
  end

  test "an outdated page says that the request is decided, not that it is claimed" do
    held_by(@blake, @claimed)
    decide "approve", @claimed
    assert_match(/Blake already decided to reject/, flash[:alert])

    @claimed.update!(status: "approved")
    decide "reject", @claimed
    assert_match(/already approved/, flash[:alert])
  end

  private

  def decide(action, request = @pending) = post(registration_request_decision_path(request, decision_action: action))

  def held_by(moderator, request = @pending)
    Decision.create!(registration_request: request, moderator:, action: "reject", state: "held",
      due_at: Decision::UNDO_FOR.from_now)
  end

  def time_passes
    travel Decision::UNDO_FOR + 1.second
    perform_enqueued_jobs(only: SendHeldDecisionJob)
  end
end
