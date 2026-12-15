module Instances
  # Which owner the DNS instructions start out with, and whom they suggest.
  #
  # Whoever is named gets to send applicants' data to a chat room, so someone
  # must not end up in the record unnoticed. The instance's public contact
  # account is a good first guess for an admin who has yet to publish a record,
  # but where one is already published without an owner, it is only offered:
  # republishing, to accept new terms say, never quietly appoints anyone.
  class OwnerChoice
    attr_reader :submitted

    # submitted: what the admin entered. Blank is a choice as well: no owner.
    def initialize(domain, admission, submitted: nil)
      @domain = domain
      @admission = admission
      @submitted = submitted&.to_s
    end

    # The owner the suggested record carries, or nil.
    def username
      return DnsAllowlist.owner_username(submitted) if submitted

      named || (contact unless @admission.record_published?)
    end

    # The contact account, where it is neither chosen nor turned down.
    def offer
      contact if username.nil? && submitted.nil?
    end

    def invalid? = submitted.present? && username.nil?

    # Whether the field was filled in from the contact account.
    def guessed? = submitted.nil? && named.nil? && username.present?

    private

    def named
      return @named if defined?(@named)

      @named = @admission.named_owner(@domain)
    end

    # Asks a server nobody has vouched for yet, so never one the operator has
    # refused, and not when DNS could not tell us what the record says.
    def contact
      return @contact if defined?(@contact)

      ask = Waterhole::Deployment.chat_bots_enabled? && !@admission.policy_refusal? &&
        !@admission.dns&.unreachable? && !@admission.dns&.ambiguous?
      @contact = (Mastodon::ContactAccount.username(@domain) if ask)
    end
  end
end
