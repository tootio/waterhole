module Flags
  # The join reason is nearly identical to other requests' -- the template a
  # signup farm fills in, whatever address each signup comes from. Compared by
  # fingerprint (ReasonFingerprint), never by text.
  #
  # One match is `info`: two people can write the same thing. Several is the
  # pattern of a farm, and so is one on another instance: a person applying
  # twice uses the same words, but a template travelling between queues is
  # a batch spread out to stay small in each. So is one match this instance's
  # moderators already rejected: whoever wrote it, the words have been judged.
  #
  # Rejections count only from the own queue. Other instances learn that a
  # match exists and where, never what was decided about it.
  #
  # A match changing status reaches this flag through
  # RegistrationRequest#refresh_cross_instance_counterparts: a rejection moves
  # it out of the active set.
  class SimilarReason < Rule
    include Flags::CrossInstanceFlag
    include Flags::SignupPatternRule

    CAP = 25
    # Matches named in the flag, linked to their requests.
    SHOWN = 6
    REJECTED = %w[rejected rejected_elsewhere].freeze

    def call
      matches = self.class.matches(request)
      return nil if matches.empty?

      own, elsewhere = matches.partition { it.instance_id == request.instance_id }
      rejected, other = own.partition { REJECTED.include?(it.status) }
      warning = matches.size >= 2 || elsewhere.any? || rejected.any?

      # Requests only from this instance's own queue, rejected ones first since
      # they are what the moderator most wants to compare; elsewhere, the domain.
      detect(warning ? :warning : :info,
        count: matches.size, capped: matches.size >= CAP, rejected: rejected.size,
        requests: (rejected + other).first(SHOWN).map { |match|
          { id: match.id, username: match.username, rejected: REJECTED.include?(match.status) }
        },
        instances: elsewhere.map { it.instance.domain }.uniq)
    end

    # The flag's own matches. When there are more than CAP, the own queue's
    # rejections are the ones not to lose: they decide the severity and lead the
    # list. Other instances' decisions rank nothing, or the domains kept would
    # tell what those instances decided.
    def self.matches(request)
      scope(request)
        .order(Arel.sql(RegistrationRequest.sanitize_sql_array([
          "instance_id = ? AND status IN (?) DESC, signed_up_at DESC, id", request.instance_id, REJECTED
        ])))
        .includes(:instance).limit(CAP).to_a
    end

    # The requests whose flags a change to this one affects. Pending ones first:
    # theirs are the flags moderators still read, and a capped fan-out must
    # not spend itself on decided ones.
    def self.counterparts(request)
      scope(request).order(Arel.sql("status = 'pending' DESC, signed_up_at DESC, id"))
        .includes(:instance).limit(CAP).to_a
    end

    def self.scope(request)
      return RegistrationRequest.none if request.invite_fingerprint.nil?

      comparable_requests(request.instance)
        .where.not(id: request.id)
        .where.not(invite_fingerprint: nil)
        .where("bit_count((invite_fingerprint # ?)::bit(64)) <= ?",
          request.invite_fingerprint, ReasonFingerprint::MAX_DISTANCE)
    end
  end
end
