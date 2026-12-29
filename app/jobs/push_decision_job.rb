# Sends a decision that nobody is waiting for: one whose time to undo is over
# (SendHeldDecisionJob), and one that Mastodon was not there for
# (RegistrationRequests::Decide, which otherwise sends it inline).
class PushDecisionJob < ApplicationJob
  queue_as :default

  # Anything else, and nothing retries it, so whoever decided has to hear of it.
  # First, because the last one that matches an error handles it.
  discard_on StandardError do |job, error|
    PushDecisionJob.give_up_on_unexpected(job, error)
  end

  # The blocks matter: without them an exhausted retry just re-raises and the
  # decision sits in "pending" forever while the UI keeps promising it is being
  # retried. A moderator has no way to tell a slow push from a dead one.
  retry_on Mastodon::ConnectionError, Mastodon::ServerError,
    wait: :polynomially_longer, attempts: 6 do |job, error|
    PushDecisionJob.give_up(job, error)
  end
  retry_on Mastodon::RateLimited, attempts: 3,
    wait: ->(_job, error) { error.retry_after } do |job, error|
    PushDecisionJob.give_up(job, error)
  end

  def self.give_up(job, error)
    decision = job.arguments.first
    return unless decision.respond_to?(:state_pending?) && decision.state_pending?

    record_failure(decision, "Gave up after #{job.executions} attempts: #{error.message}")
  end

  def self.give_up_on_unexpected(job, error)
    decision = job.arguments.first
    # Purged meanwhile, so there is nothing left to decide.
    return unless decision.respond_to?(:state_pending?)

    Rails.error.report(error, handled: true)
    return unless decision.state_pending?

    record_failure(decision, "Something went wrong in Waterhole while sending this. Check in Mastodon whether it went through.")
  end

  # Whoever decided has moved on, so the page alone won't tell them.
  def self.record_failure(decision, message)
    decision.update!(state: "failed", error_message: message)
    decision.broadcast_change
    decision.report_problem("Could not #{decision.action} @#{decision.registration_request.username}: #{message}")
  end

  def perform(decision)
    return unless decision.state_pending?

    request = decision.registration_request
    client = Mastodon::Client.new(base_url: request.instance.base_url,
      access_token: decision.moderator.access_token)

    client.public_send(decision.approve? ? :approve_account : :reject_account,
      request.mastodon_account_id)

    decision.update!(state: "succeeded", performed_at: Time.current, attempts: decision.attempts + 1)
    request.update!(status: decision.resolved_status, resolved_at: Time.current)
  rescue Mastodon::Forbidden
    apply_outcome(decision, request, Mastodon::DecisionOutcome.resolve(client, request.mastodon_account_id,
      gone_status: request.deleted_upstream_status))
  rescue Mastodon::NotFound
    # The account vanished before the decision reached it.
    apply_outcome(decision, request, Mastodon::DecisionOutcome.gone(request.deleted_upstream_status))
  rescue Mastodon::Unprocessable => e
    Rails.error.report(e, handled: true)
    self.class.record_failure(decision, e.message)
  rescue Mastodon::Unauthorized => e
    decision.moderator.invalidate_token!
    self.class.record_failure(decision, "Your Mastodon token was rejected. Please sign in again.")
  end

  private

  def apply_outcome(decision, request, outcome)
    if outcome.conflict?
      decision.update!(state: "conflict", error_message: outcome.message)
      request.update!(status: outcome.status, resolved_at: Time.current)
      decision.report_problem("@#{request.username}: #{outcome.message}")
    else
      self.class.record_failure(decision, outcome.message)
    end
  end
end
