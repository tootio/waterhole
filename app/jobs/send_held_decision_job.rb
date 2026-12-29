# Sends a decision to Mastodon once the time to undo it is over: see
# RegistrationRequests::Hold.
class SendHeldDecisionJob < ApplicationJob
  queue_as :default

  # Undone, or the request was purged.
  discard_on ActiveJob::DeserializationError

  def perform(decision)
    # False if it was undone or sent meanwhile, or if the moderator changed their
    # mind, which starts the wait over: that has a job of its own.
    # Either way the tray of whoever decided may still list it.
    return decision.broadcast_undo_tray unless decision.release!

    # Retries itself, as its own job, while Mastodon can't be reached.
    PushDecisionJob.perform_now(decision)

    decision.broadcast_undo_tray
    if decision.reload.state_pending?
      decision.report_problem("#{decision.registration_request.instance.domain} is not responding. " \
        "Waterhole keeps trying to #{decision.action} @#{decision.registration_request.username}.")
      decision.broadcast_change
    end
  end
end
