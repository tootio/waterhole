module RegistrationRequests
  # Approves or rejects a request as one moderator: records the decision and
  # pushes it to Mastodon INLINE rather than queueing it. Whoever decided is
  # waiting for the answer, it is a single POST, and a conflict needs to be seen
  # immediately rather than discovered later.
  #
  # Only a transport failure falls back to a background retry (PushDecisionJob).
  class Decide
    PUSH_TIMEOUT = 10

    # outcome: "held" (see Hold), "succeeded", "queued", "conflict", "failed", "unauthorized" or
    # "already_resolved", with a message for whoever decided.
    #
    # rate_limit is only known once Mastodon answered; retry_after only when it
    # answered 429, which is how the bulk loop tells "slow down" from "down".
    # reached: false when it was refused before anything was sent to Mastodon.
    Result = Data.define(:outcome, :message, :reached, :retry_after, :rate_limit) do
      def initialize(outcome:, message:, reached: true, retry_after: nil, rate_limit: nil) = super

      def succeeded? = outcome == "succeeded"
      def queued? = outcome == "queued"
      def held? = outcome == "held"
    end

    def self.call(request, moderator:, action:) = new(request, moderator, action.to_s).call

    def initialize(request, moderator, action)
      @request = request
      @moderator = moderator
      @action = action
    end

    def call
      return refuse("failed", "Unknown action.") unless Decision::ACTIONS.include?(@action)
      return refuse("already_resolved", "This request is already #{@request.status.humanize.downcase}.") if @request.resolved?

      # Not once it is overdue: whoever decided may be gone, and anyone can "Try now".
      held = @request.decision if @request.decision&.state_held? && !@request.decision.overdue?
      if held && held.moderator_id != @moderator.id
        return refuse("already_resolved", "#{held.moderator.name} already decided to #{held.action} this.")
      end

      @decision = build_decision
      return refuse("failed", @decision.errors.full_messages.to_sentence) unless @decision.persisted?

      push
    end

    private

    def refuse(outcome, message) = Result.new(outcome:, message:, reached: false)

    def result(outcome, message, retry_after: nil)
      Result.new(outcome:, message:, retry_after:,
        rate_limit: { remaining: client.rate_limit_remaining, reset_at: client.rate_limit_reset_at&.iso8601 })
    end

    # One decision row per request -- the unique index is the double-submit guard.
    #
    # An existing row is REUSED rather than rejected, so a push that failed or is
    # stuck can be tried again. Creating a second one would trip the uniqueness
    # validation and leave the moderator unable to act on their own queue item at
    # all. (A decision that already succeeded is unreachable here: the request is
    # resolved by then, and #call returns earlier.)
    def build_decision
      decision = @request.decision || Decision.new(registration_request: @request)
      decision.assign_attributes(moderator: @moderator, action: @action, state: "pending", error_message: nil)
      decision.save
      decision
    end

    def push
      settle
    # Out here, so that they cover asking about a 403 as well.
    rescue Mastodon::Unauthorized => e
      @moderator.invalidate_token!
      @decision.update!(state: "failed", error_message: e.message)
      result("unauthorized", "Your Mastodon token was rejected. Please sign in again.")
    rescue Mastodon::ConnectionError, Mastodon::ServerError, Mastodon::RateLimited => e
      # Transport, not judgement: keep the decision and retry in the background.
      @decision.update!(state: "pending", error_message: e.message, attempts: @decision.attempts + 1)
      PushDecisionJob.perform_later(@decision)
      result("queued", "#{@request.username} queued -- Mastodon is not responding, retrying in the background.",
        retry_after: (e.retry_after if e.is_a?(Mastodon::RateLimited)))
    end

    def settle
      client.public_send(@decision.approve? ? :approve_account : :reject_account, @request.mastodon_account_id)

      @decision.update!(state: "succeeded", performed_at: Time.current, attempts: @decision.attempts + 1)
      @request.update!(status: @decision.resolved_status, resolved_at: Time.current)
      result("succeeded", "#{@decision.resolved_status.capitalize} @#{@request.username}.")
    rescue Mastodon::Forbidden
      # 403 is ambiguous: "no longer pending" and "your role can't do this" are
      # indistinguishable by status code, so read the account back to find out which.
      apply_outcome(Mastodon::DecisionOutcome.resolve(client, @request.mastodon_account_id,
        gone_status: @request.deleted_upstream_status))
    rescue Mastodon::NotFound
      # The account vanished before the decision reached it.
      apply_outcome(Mastodon::DecisionOutcome.gone(@request.deleted_upstream_status))
    rescue Mastodon::Unprocessable => e
      # Not an answer Mastodon documents for approve/reject. Keep the moderator on
      # the page, and tell whoever runs this Waterhole.
      Rails.error.report(e, handled: true)
      @decision.update!(state: "failed", error_message: e.message)
      result("failed", "Mastodon rejected this action: #{e.message}")
    end

    def apply_outcome(outcome)
      if outcome.conflict?
        @decision.update!(state: "conflict", error_message: outcome.message)
        @request.update!(status: outcome.status, resolved_at: Time.current)
        @request.broadcast_refresh_later
        result("conflict", outcome.message)
      else
        @decision.update!(state: "failed", error_message: outcome.message)
        result("failed", outcome.message)
      end
    end

    def client
      @client ||= Mastodon::Client.new(base_url: @request.instance.base_url,
        access_token: @moderator.access_token, read_timeout: PUSH_TIMEOUT)
    end
  end
end
