# The "publish this DNS record" page, and its Check again button.
#
# Unauthenticated: an instance admin needs to see the record BEFORE anyone from
# their server can sign in, which is the whole chicken-and-egg this avoids.
class VerificationsController < ApplicationController
  allow_unauthenticated_access

  # Anyone can make this page look up DNS for any domain, and "Check again"
  # also re-verifies inline. Generous enough for an admin waiting on propagation.
  throttle to: 30, within: 1.minute, name: "verification_lookup", only: :show
  throttle to: 10, within: 1.minute, name: "verification_check", only: :create

  before_action :set_domain

  def show
    if @domain.blank?
      # Nothing to check yet, so the result frame shows this deployment's own
      # details instead: version, admission policy, and its blocklist.
      @domain_policies = DomainPolicy.blocked.order(:domain)
      return
    end

    @admission = Admission.call(@domain)
    @signals = params[:signals].in?(%w[on off]) ? params[:signals] == "on" : @admission.suggest_signals?(@domain)
    @owner = Instances::OwnerChoice.new(@domain, @admission, submitted: params[:owner])
  end

  # DNS propagation means this gets pressed more than once.
  #
  # Redirects rather than rendering: Turbo rejects a 200 HTML body for a form
  # submission ("Form responses must redirect to another location"), and
  # post/redirect/get also leaves the admin on a URL they can bookmark and
  # refresh while they wait for propagation.
  def create
    if @domain.present? && Admission.call(@domain).admitted? &&
        (instance = Instance.find_by(domain: @domain))
      VerifyInstanceJob.perform_now(instance)
    end

    # What was chosen, which DNS may not say yet.
    redirect_to verification_path(instance_domain: @domain, signals: params[:signals].presence_in(%w[on off]),
      owner: params[:owner]&.to_s, anchor: "bring-your-herd")
  end

  private

  # NOT :domain -- that is a reserved url_for option (it sets the URL's own
  # domain), so verification_path(domain: x) silently drops it and yields
  # "/verification". :instance_domain cannot collide.
  def set_domain
    @domain = Instance.normalize_domain(params[:instance_domain])
  end
end
