# A moderator's approve/reject, made while they wait: see RegistrationRequests::Decide.
#
# Also answers JSON, for the queue page's bulk actions: one request per
# registration, run from the browser (bulk_select_controller.js), which is how a
# wave of fifty rejections avoids one server request that outlives its timeout.
# The JSON carries Mastodon's rate-limit budget so that loop can pace itself.
class DecisionsController < ApplicationController
  include RegistrationRequestFilters

  OUTCOME_STATUS = {
    "succeeded" => :ok,
    "queued" => :accepted,
    "conflict" => :conflict,
    "already_resolved" => :conflict,
    "failed" => :unprocessable_content,
    "unauthorized" => :unauthorized
  }.freeze

  before_action :set_registration_request

  def create
    advance = params[:advance].present?
    # Looked up before deciding changes @registration_request's status, so it's
    # still found in a status-filtered list like the default "pending" queue.
    next_request = RegistrationRequests::Neighbors.new(filtered_registration_requests, @registration_request).after if advance

    @result = RegistrationRequests::Decide.call(@registration_request, moderator: current_moderator, action: params[:decision_action])

    respond_to do |format|
      format.html do
        if advance && @result.reached
          redirect_to (next_request ? registration_request_path(next_request, filter_params) : registration_requests_path(filter_params)),
            **flash_options
        else
          redirect_back_or_to registration_request_path(@registration_request), **flash_options
        end
      end
      format.json { render json: result_json, status: OUTCOME_STATUS.fetch(@result.outcome) }
    end
  end

  private

  def set_registration_request
    @registration_request = registration_requests_scope.find(params[:registration_request_id])
  end

  def flash_options = { (@result.succeeded? || @result.queued? ? :notice : :alert) => @result.message }

  def result_json
    {
      id: @registration_request.id,
      username: @registration_request.username,
      outcome: @result.outcome,
      message: @result.message,
      retry_after: @result.retry_after&.to_f&.ceil,
      rate_limit: @result.rate_limit
    }.compact
  end
end
