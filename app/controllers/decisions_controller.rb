# A moderator's approve/reject. From a page it is held for a moment, so that it
# can be undone (RegistrationRequests::Hold). "Try now" on one that is stuck
# sends it while they wait (RegistrationRequests::Decide).
#
# Also answers JSON, sending right away, for the queue page's bulk actions: one request per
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
    return redirect_to(registration_request_path(@registration_request, filter_params), alert: claimed_meanwhile) if claimed_meanwhile

    advance = params[:advance].present?
    # Looked up before deciding changes @registration_request's status, so it's
    # still found in a status-filtered list like the default "pending" queue.
    next_request = RegistrationRequests::Neighbors.new(undecided_registration_requests, @registration_request).after if advance

    service = request.format.json? || params[:now].present? ? RegistrationRequests::Decide : RegistrationRequests::Hold
    @result = service.call(@registration_request, moderator: current_moderator, action: params[:decision_action])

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

  def destroy
    decision = @registration_request.decision
    path = registration_request_path(@registration_request, filters_of_referring_page)

    if decision.nil?
      redirect_to path, notice: "There is nothing to undo."
    elsif decision.moderator_id != current_moderator.id
      redirect_to path, alert: "Only #{decision.moderator.name} can undo this."
    elsif decision.undo!
      decision.broadcast_change
      decision.broadcast_undo_tray # for their other tabs
      redirect_to path, notice: "Undone. Nothing was sent to #{@registration_request.instance.domain}."
    else
      redirect_to path, alert: "Too late to undo: this was already sent to #{@registration_request.instance.domain}."
    end
  end

  private

  # The page warns about a colleague's claim and sends despite_claim along. If it
  # doesn't, the claim is newer than what the moderator was looking at. Bulk
  # actions ask for themselves. Where it is decided already, Hold says so.
  def claimed_meanwhile
    return if request.format.json? || params[:despite_claim].present? || params[:now].present?
    return if @registration_request.resolved? || @registration_request.decision&.on_its_way?
    return unless @registration_request.being_reviewed_by_other_than?(current_moderator)

    "#{@registration_request.claimed_by.name} claimed this in the meantime. Decide again if you want to anyway."
  end

  # Without those a decision is on its way for, or "and next" would lead to a
  # request that a colleague has just dealt with.
  def undecided_registration_requests
    on_its_way = Decision.on_its_way.where.not(registration_request_id: @registration_request.id)
    filtered_registration_requests.where.not(id: on_its_way.select(:registration_request_id))
  end

  # Undo comes from whatever page the moderator went on to, which knows the list
  # they are working through.
  def filters_of_referring_page
    query = Rack::Utils.parse_nested_query(URI(request.referer.to_s).query)
    ActionController::Parameters.new(query).permit(*RegistrationRequestsHelper::FILTER_PARAMS).to_h
  rescue URI::InvalidURIError, Rack::QueryParser::QueryParserError
    {}
  end

  def set_registration_request
    @registration_request = registration_requests_scope.find(params[:registration_request_id])
  end

  # What is held shows in the undo tray instead.
  def flash_options
    return {} if @result.held?

    { (@result.succeeded? || @result.queued? ? :notice : :alert) => @result.message }
  end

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
