module RegistrationRequests
  # Records a moderator's approve or reject, and sends it to Mastodon only after
  # Decision::UNDO_FOR, so that it can be undone until then. Kept on the server
  # rather than in the page: it goes out even if the browser is closed.
  #
  # Decide sends right away, for the chat (which has waited already) and for
  # bulk actions (which ask first, and pace themselves by Mastodon's answers).
  class Hold
    def self.call(request, moderator:, action:) = new(request, moderator, action.to_s).call

    def initialize(request, moderator, action)
      @request = request
      @moderator = moderator
      @action = action
    end

    def call
      return refuse("failed", "Unknown action.") unless Decision::ACTIONS.include?(@action)

      # Two moderators may decide at the same moment, and the first one counts.
      refusal = @request.with_lock { objection || hold }
      return refusal if refusal

      SendHeldDecisionJob.set(wait_until: @decision.due_at).perform_later(@decision)
      @decision.broadcast_change
      Decide::Result.new(outcome: "held", message: nil)
    end

    private

    def objection
      return refuse("already_resolved", "This request is already #{@request.status.humanize.downcase}.") if @request.resolved?

      other = @request.decision
      if other&.on_its_way? && other.moderator_id != @moderator.id
        refuse("already_resolved", "#{other.moderator.name} already decided to #{other.action} this.")
      end
    end

    # Reuses the row of an earlier attempt, as Decide does.
    def hold
      @decision = @request.decision || Decision.new(registration_request: @request)
      @decision.update!(moderator: @moderator, action: @action, state: "held",
        due_at: Decision::UNDO_FOR.from_now, error_message: nil)
      nil
    end

    def refuse(outcome, message) = Decide::Result.new(outcome:, message:, reached: false)
  end
end
