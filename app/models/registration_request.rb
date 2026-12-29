# A pending signup mirrored from Mastodon. This table is a projection of
# Mastodon's state; the local workflow (claims, notes, votes, flags, decisions) hangs
# off it.
class RegistrationRequest < ApplicationRecord
  STATUSES = %w[pending approved rejected approved_elsewhere rejected_elsewhere expired].freeze
  RESOLVED_STATUSES = STATUSES - %w[pending]
  # "Currently used" for the cross-instance email signal.
  ACTIVE_STATUSES = %w[pending approved].freeze

  STALE_CLAIM_AFTER = 4.hours

  # Mastodon's Scheduler::UserCleanupScheduler deletes accounts whose email is
  # still unconfirmed this long after the confirmation mail was sent, frozen or not.
  UNCONFIRMED_ACCOUNT_LIFETIME = 7.days

  encrypts :email, deterministic: true

  belongs_to :instance
  belongs_to :claimed_by, class_name: "Moderator", optional: true

  has_many :notes, dependent: :destroy
  has_many :votes, dependent: :delete_all
  has_many :flags, dependent: :destroy
  has_one  :decision, dependent: :destroy
  # Kept without the request: they know which messages about it to delete.
  has_many :chat_cards, dependent: :nullify

  enum :status, STATUSES.index_by(&:itself), validate: true
  # Set by RegistrationRequests::Enrichment: ip_relay_private_relay?, ip_relay_tor?
  enum :ip_relay, %w[private_relay tor].index_by(&:itself), prefix: true, validate: { allow_nil: true }

  validates :mastodon_account_id, presence: true,
    uniqueness: { scope: :instance_id }
  validates :username, :signed_up_at, presence: true

  # Two subscriptions, two jobs.
  #
  # Both are REFRESH broadcasts rather than targeted replaces, and that is
  # deliberate: a broadcast rendered from a background job has no session, so
  # Current.moderator is nil and a targeted partial cannot render per-viewer
  # state -- "Claim" vs "Release" vs "Claimed by @bob" is exactly that. A refresh
  # makes each browser re-request the page with its OWN cookies, so every viewer
  # gets a correct personalised render, and Turbo coalesces them.
  broadcasts_refreshes_to ->(request) { [ request.instance, :registration_requests ] }
  after_update_commit -> { broadcast_refresh_later }

  # Only when this request entered or left the queue. Every other update -- a
  # claim, a flag recompute, IP enrichment -- leaves the count untouched, and a
  # badge that rebroadcast on those would spend a job and a query to say
  # nothing.
  after_create_commit  -> { instance.broadcast_queue_badge_later if awaiting_review? }
  after_destroy_commit -> { instance.broadcast_queue_badge_later if awaiting_review? }
  after_destroy_commit -> { MailInfrastructure::Lookup.forget(email_domain) }
  after_update_commit  -> { MailInfrastructure::Lookup.forget(email_domain_before_last_save) },
    if: :saved_change_to_email_domain?
  after_update_commit  -> { instance.broadcast_queue_badge_later if awaiting_review_changed? }

  before_save :track_queue_entry
  before_save :track_confirmation_request
  before_save :forget_mail_servers, if: -> { persisted? && pending? && email_domain_changed? }

  before_validation :derive_email_fields
  # After the email fields: the signup shape includes the email domain.
  before_validation :derive_pattern_fields

  # ip_group is computed by Postgres, so the in-memory value is stale the moment
  # `ip` is saved -- and sync recomputes flags immediately after saving, which
  # would make both IP rules see a nil key on exactly the rows that just changed.
  # One cheap read, only when the address actually changed.
  after_save :refresh_ip_group, if: :saved_change_to_ip?

  # Cross-instance flags live on OTHER instances' requests, so a change here has
  # to reach them: joining or leaving the active set (a rejection, wherever it
  # happens), a new email or network, or an email getting confirmed. The old key
  # matters as much as the new one -- a pending user who signs in from elsewhere
  # must stop flagging the requests that matched their previous network.
  before_save :remember_previous_ip_group, if: :ip_changed?
  after_commit :refresh_cross_instance_counterparts, on: %i[create update],
    if: :cross_instance_match_changed?

  # Order by signed_up_at, never by mastodon_account_id: snowflakes are decimal
  # STRINGS, so lexicographic order breaks across digit lengths.
  scope :newest_first, -> { order(signed_up_at: :desc) }
  scope :oldest_first, -> { order(signed_up_at: :asc) }
  scope :riskiest_first, -> { order(max_flag_severity: :desc, flags_count: :desc, signed_up_at: :asc) }

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  # Nothing left for the applicant to do: see #reviewable?.
  scope :reviewable, -> { where(confirmed: true).or(where(disabled: true)) }
  scope :waiting_for_confirmation, -> { where(confirmed: false, disabled: false) }
  scope :email_confirmed, -> { where(confirmed: true) }
  scope :frozen_unconfirmed, -> { where(confirmed: false, disabled: true) }
  # Unconfirmed for long enough that Mastodon may have deleted it. From
  # confirmation_requested_at where sync saw the mail go out, and otherwise from
  # the decision, which is what sends a postponed account's.
  scope :past_confirmation_deadline, -> {
    deadline = UNCONFIRMED_ACCOUNT_LIFETIME.ago
    where(confirmed: false, confirmation_requested_at: ..deadline).or(where(confirmed: false, resolved_at: ..deadline))
  }
  scope :resolved, -> { where(status: RESOLVED_STATUSES) }
  scope :unclaimed, -> { where(claimed_by_id: nil) }
  scope :claimed, -> { where.not(claimed_by_id: nil) }
  scope :claimed_by_moderator, ->(m) { where(claimed_by: m) }
  # Carrying a flag of `rule` (one, several, or nil for any), optionally at
  # `min_severity` or above -- compared on the flag itself, so a severe flag of
  # another rule never counts.
  scope :with_flag, ->(rule, min_severity: nil) {
    flags = rule.nil? ? Flag.all : Flag.where(rule:)
    where(id: flags.at_least(min_severity).select(:registration_request_id))
  }
  # Flagged by any of these watchwords (KeywordRule records), as recorded when
  # the flag was computed. Flags from before rule_ids were recorded fall back
  # to the pattern text they did record.
  scope :with_watchwords, ->(rules) {
    matches = rules.map do |rule|
      Flag.where("details -> 'rule_ids' @> ?", [ rule.id ].to_json)
        .or(Flag.where("NOT jsonb_exists(details, 'rule_ids') AND jsonb_exists(details -> 'patterns', ?)", rule.pattern))
    end
    next none if matches.empty?

    where(id: Flag.where(rule: Flags::KeywordHit.rule_name).merge(matches.inject(:or)).select(:registration_request_id))
  }
  # Requests from the same network as `request`, for the rules that compare
  # networks: see #network_key.
  scope :same_network_as, ->(request) {
    request.network_key ? where(ip_group: request.network_key, ip_relay: nil) : none
  }

  # What the queue is actually waiting on, and so what the navigation badge
  # counts: sign-ups waiting for confirmation are hidden by default and mostly
  # never confirm, so counting them would advertise work that is not there.
  scope :awaiting_review, -> { pending.reviewable }

  # Looked up, or nothing to look up: see #needs_mail_infrastructure_lookup?.
  scope :mail_infrastructure_known, -> { where.not(email_mx_checked_at: nil).or(where(email_domain: [ nil, "" ])) }

  # Free text with optional property:value terms; see RegistrationRequests::Search.
  scope :search, ->(text) { RegistrationRequests::Search.new(text).apply(all) }

  def claimed? = claimed_by_id.present?

  # Deletes the request and everything hanging off it -- the applicant's data,
  # notes, votes, flags, claim and decision -- and keeps only Mastodon's account ID
  # (PurgedRegistration), so sync never imports it again. After the retention
  # period (PurgeResolvedRequestsJob), or on demand by a moderator.
  def purge!
    # Collected BEFORE deleting: afterwards nothing finds the rows on other
    # instances whose cross-instance flags cite this one, and their flags
    # would outlive the evidence, still naming a person whose data is gone.
    counterparts = Flags.cross_instance_rules.flat_map { it.counterparts(self) }.uniq(&:id)

    # The request before anything hanging off it, the order Flags::Recompute locks
    # them in: destroy! alone deletes the flags first and the request last, and
    # deadlocks with a recompute running at the same time.
    with_lock do
      PurgedRegistration.find_or_create_by!(instance_id:, mastodon_account_id:)
      PurgedRegistrationStat.record(self)
      destroy!
    end

    counterparts.each { RecomputeFlagsJob.perform_later(it) }
  rescue ActiveRecord::RecordNotFound
    # Purged by someone else since it was loaded, which a batch of the retention
    # job can outlast. They recorded it and refreshed the counterparts.
  end

  def claim_stale? = claimed? && claimed_at < STALE_CLAIM_AFTER.ago

  # As long as the claim is fresh. After that, anyone may take over.
  def being_reviewed_by_other_than?(moderator)
    claimed? && claimed_by_id != moderator.id && !claim_stale?
  end

  def resolved? = RESOLVED_STATUSES.include?(status)

  # Whether the next move is a moderator's rather than the applicant's: the email
  # is confirmed, or the account is frozen.
  #
  # With Mastodon's "postpone confirmation emails" setting, new accounts start
  # frozen and the mail only goes out once they are approved, so waiting for the
  # confirmation would wait forever. The API does not say whether a mail was
  # sent, so an account a moderator froze by hand looks the same, and that one
  # is waiting on a moderator as well.
  def reviewable? = confirmed? || disabled?

  # Frozen as far as anyone here knows: `disabled` is only kept up to date while
  # sync still lists the account, and a decision usually changes it.
  def account_frozen? = pending? && disabled?

  # The per-record form of the awaiting_review scope, and whether this save
  # moved the record across it -- which is the only thing the queue badge counts.
  def awaiting_review? = pending? && reviewable?

  def awaiting_review_changed?
    was = status_before_last_save == "pending" && (confirmed_before_last_save || disabled_before_last_save)
    was != awaiting_review?
  end

  # Resolved by someone acting directly in Mastodon rather than here.
  def resolved_elsewhere? = status.end_with?("_elsewhere")

  # Resolved on Mastodon's word rather than a decision here, so Mastodon listing
  # the account as pending again overrules it.
  def resolved_upstream? = resolved_elsewhere? || status == "expired"

  # What an account that now 404s in Mastodon most likely became. Mastodon
  # deletes the user both on rejection and when the email stays unconfirmed for
  # UNCONFIRMED_ACCOUNT_LIFETIME, and the 404 looks the same either way.
  #
  # confirmation_requested_at stands in for when the confirmation mail was sent:
  # resending it only pushes deletion later, so "unconfirmed and older than the
  # lifetime" is when expiry is possible. Inside that window it can only be a
  # rejection; outside it, expiry is the likelier story -- rejecting an
  # unconfirmed account in Mastodon's own UI is the one case this misreads.
  #
  # A postponed account has no such time: it was never sent the mail, and the
  # cleanup only considers accounts that were, so it does not expire.
  def deleted_upstream_status
    if !confirmed? && confirmation_requested_at&.<=(UNCONFIRMED_ACCOUNT_LIFETIME.ago)
      "expired"
    else
      "rejected_elsewhere"
    end
  end

  def account_age_at_signup = signed_up_at

  def invite_request_words = Words.count(invite_request)

  # The signup network, for comparing with other requests: ip_group, grouped
  # because IPv6 hosts rotate their low bits. Nil behind iCloud Private Relay
  # or Tor, whose addresses carry strangers: a match there is no evidence.
  def network_key = (ip_group.presence unless ip_relay)

  def recompute_flags! = Flags::Recompute.call(self)

  def active? = ACTIVE_STATUSES.include?(status)

  # Pending only: looking up a decided request would record today's mail servers
  # as if they had been seen at signup.
  def needs_mail_infrastructure_lookup? = pending? && email_domain.present? && email_mx_checked_at.nil?

  private

  # Since when this has been waiting on a moderator, and since when it has been
  # pending at all. Neither signed_up_at nor created_at can say: someone can confirm
  # their email days after signing up, and a resolved request can be listed as
  # pending again. Push notifications count from here (PushNotifications::Digest).
  #
  # awaiting_since only ends with being pending, not with leaving the queue while
  # still pending: a frozen account that gets unfrozen, and then confirmed or
  # frozen again, has been announced once already. Digest reads it through
  # awaiting_review, so it does not count while out of the queue.
  def track_queue_entry
    self.awaiting_since = nil unless pending?
    self.awaiting_since ||= Time.current if awaiting_review?
    self.pending_since = pending? ? (pending_since || Time.current) : nil
  end

  # Unfrozen and unconfirmed means Mastodon has sent the mail: at signup, unless
  # we just saw this account unfrozen, which is what sends a postponed one's. Kept
  # once set, so freezing an account later does not stop its clock, and neither
  # does it stop Mastodon's.
  def track_confirmation_request
    return if confirmed? || disabled? || !pending?

    self.confirmation_requested_at ||= disabled_changed? ? Time.current : signed_up_at
  end

  def remember_previous_ip_group
    @previous_ip_group = attribute_in_database(:ip_group)
  end

  def cross_instance_match_changed?
    saved_change_to_canonical_email_hash? || saved_change_to_ip? || saved_change_to_ip_relay? ||
      saved_change_to_invite_fingerprint? || saved_change_to_signup_shape? || saved_change_to_confirmed? ||
      (saved_change_to_status? && ACTIVE_STATUSES.include?(status_before_last_save) != active?)
  end

  def refresh_cross_instance_counterparts
    cross_instance_counterparts.each { RecomputeFlagsJob.perform_later(it) }
  ensure
    @previous_ip_group = nil
  end

  # Requests on other instances whose cross-instance flags depend on this one,
  # found under its current match keys and, when the last save changed them,
  # its previous ones -- via an unsaved probe carrying the old values.
  def cross_instance_counterparts
    probes = [ self ]
    old_hash  = canonical_email_hash_before_last_save if saved_change_to_canonical_email_hash?
    # The network key is the group AND the relay status (network_key): a
    # relay classification changing alone moves it too.
    old_group = @previous_ip_group if saved_change_to_ip?
    old_group ||= ip_group if saved_change_to_ip_relay?
    old_fingerprint = invite_fingerprint_before_last_save if saved_change_to_invite_fingerprint?
    old_shape = signup_shape_before_last_save if saved_change_to_signup_shape?
    if [ old_hash, old_group, old_fingerprint, old_shape ].any?(&:present?)
      probes << self.class.new(instance_id:, signed_up_at:, canonical_email_hash: old_hash, ip_group: old_group,
        ip_relay: ip_relay_before_last_save, invite_fingerprint: old_fingerprint, signup_shape: old_shape)
    end

    Flags.cross_instance_rules
      .flat_map { |rule| probes.flat_map { rule.counterparts(it) } }
      .uniq(&:id)
  end

  def refresh_ip_group
    self[:ip_group] = self.class.where(id: id).pick(:ip_group)
    clear_attribute_change(:ip_group)
  end

  # email_domain stays plaintext because the disposable-domain flag and queue
  # filtering both need to query it; canonical_email_hash is the cross-instance
  # match key. The address itself is encrypted.
  def derive_email_fields
    return unless email_changed? || new_record?

    self.email_domain         = EmailCanonicalizer.domain_of(email)
    self.canonical_email_hash = EmailCanonicalizer.hash_for(email)
  end

  # What was seen belongs to the old domain: look again. Pending only, because a
  # decided request is never looked up again and keeps what it was decided on.
  #
  # will_change! so that this is written even if this copy already reads nil: the
  # lookup job may have stored hosts for the old domain since it was loaded.
  def forget_mail_servers
    email_mx_hosts_will_change!
    email_mx_addresses_will_change!
    email_mx_checked_at_will_change!
    self.email_mx_hosts      = nil
    self.email_mx_addresses  = nil
    self.email_mx_checked_at = nil
  end

  # Match keys for signup farms that rotate their addresses (the similar_reason
  # and signup_burst flags).
  def derive_pattern_fields
    self.invite_fingerprint = ReasonFingerprint.call(invite_request) if invite_request_changed? || new_record?
    if new_record? || email_domain_changed? || username_changed? || locale_changed?
      self.signup_shape = SignupShape.call(
        email_domain: EmailCanonicalizer.resolve_canonical_domain(email_domain),
        username:, locale:)
    end
  end
end
