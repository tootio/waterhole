module Flags
  # The join reason reads like a business listing rather than a reason: it
  # carries several kinds of contact details at once -- links, email addresses,
  # phone numbers, hashtags. That is what SEO and gambling spam pastes in, to
  # get a profile that links back to them.
  #
  # One kind alone is ordinary ("my blog is https://…", "#photography"), so it
  # takes MIN_KINDS different kinds. Counting kinds rather than items keeps it
  # independent of the language the rest of the text is written in.
  class ContactListing < Rule
    MIN_KINDS = 3

    URL     = %r{\b(?:https?://|www\.)\S+}i
    # Not the user@host of a Mastodon handle, "@user@host": a local part that
    # follows an "@" is a handle's.
    EMAIL   = /(?<![@\p{L}\p{N}._%+-])[\p{L}\p{N}._%+-]+@[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+/
    # Digits with the separators people put in phone numbers, within one line.
    # Two numbers side by side ("0901 345 345 - 0902 111 222") make one match,
    # which is why there is no upper limit on the digits.
    PHONE   = /(?<![\p{L}\p{N}])\+?\(?\d[\d[:blank:]().\/-]{6,}\d(?![\p{L}\p{N}])/
    MIN_DIGITS = 9
    # "2019 2020 2021" is a list of years, not a number to call.
    YEARS   = /\A(?:(?:19|20)\d\d\D*)+\z/
    # Not "C#", "&#39;" or a URL fragment: those follow a letter, & or /.
    HASHTAG = /(?<![\p{L}\p{N}_&\/#])#[\p{L}\p{N}_]*\p{L}[\p{L}\p{N}_]*/

    def call
      text = request.invite_request.to_s
      return nil if text.blank?

      # Each kind is taken out before looking for the next, so the digits of a
      # URL or an address are not read as a phone number.
      urls,   text = extract(text, URL)
      emails, text = extract(text, EMAIL)
      phones, text = extract(text, PHONE)
      phones = phones.select { it.count("0-9") >= MIN_DIGITS && !it.match?(YEARS) }
      hashtags, = extract(text, HASHTAG)

      kinds = { "link" => urls, "email" => emails, "phone" => phones, "hashtag" => hashtags }
        .select { |_, found| found.any? }.keys
      return nil if kinds.size < MIN_KINDS

      own = canonical(request.email)
      detect(:warning, kinds:, other_emails: emails.map(&:downcase).uniq.reject { canonical(it) == own })
    end

    private

    def extract(text, pattern) = [ text.scan(pattern), text.gsub(pattern, " ") ]

    # The applicant's own mailbox however it is written: Ju.les+x@gmail.com is
    # jules@gmail.com.
    def canonical(email) = EmailCanonicalizer.canonicalize(email.to_s) || email.to_s.downcase
  end
end
