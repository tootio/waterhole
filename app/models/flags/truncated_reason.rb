module Flags
  # The join reason fills Mastodon's length limit exactly and stops mid-sentence:
  # a longer text pasted in and cut off by the form. Someone writing their own
  # reason rarely runs into the limit and leaves the last sentence unfinished;
  # someone pasting a bio scraped from elsewhere does, and that text is worth a
  # web search.
  #
  # Signup scripts that go through the API cut the text themselves, and some
  # count bytes rather than characters: a reason with accented letters then
  # stops at 420 bytes, one character short of the form's limit for every
  # letter that takes two.
  #
  # Only `info`: a wordy applicant can hit the limit while typing too. It says
  # "this was probably pasted from somewhere", not "this is spam".
  class TruncatedReason < Rule
    # Mastodon's UserInviteRequest::TEXT_SIZE_LIMIT.
    LIMIT = 420
    # A cut that lands after a space can lose that space on the way.
    SLACK = 1
    # A cut by bytes may also land inside a character, which is then dropped:
    # up to three bytes of it, in UTF-8.
    BYTE_SLACK = SLACK + 3
    # Where a sentence may end, in any script, followed by closing quotes or
    # brackets. The ellipsis and the Khmer khan end sentences without being
    # Unicode sentence terminators.
    SENTENCE_END = /[\p{Sentence_Terminal}…។][\p{Pf}\p{Pe}"']*\z/
    # Emoji, as a whole cluster: with a skin tone, a flag, a keycap.
    EMOJI = /\p{Extended_Pictographic}|\p{Regional_Indicator}|\u20E3/
    # Text smileys: :) ;-) :D <3 ^^
    SMILEY = /(?:[:;=]-?[)(DPp\]\[3]|<3|\^_?\^)\z/
    ENDING_WORDS = 4
    # In scripts written without spaces, four "words" can be the whole text.
    ENDING_CHARS = 40

    def call
      text = request.invite_request.to_s
      unit, length = self.class.cut_by(text)
      return nil unless unit

      detect(:info, length:, limit: LIMIT, unit:,
        ending: text.rstrip.split(/\s+/).last(ENDING_WORDS).join(" ").last(ENDING_CHARS))
    end

    # Whether the text looks cut off: at the limit, and not ending where a
    # sentence may.
    def self.cut_off?(text) = !cut_by(text).nil?

    # The limit the text was cut at and its length counted that way, as
    # ["characters", 420] or ["bytes", 419], if it looks cut off at all.
    def self.cut_by(text)
      text = text.to_s
      measured = limit_reached(text)
      return nil unless measured

      stripped = text.rstrip
      return nil if stripped.match?(SENTENCE_END) || stripped.match?(SMILEY) || stripped[/\X\z/].to_s.match?(EMOJI)

      measured
    end

    # The form counts what the browser does, UTF-16 code units with a line
    # break as one; Mastodon's validation counts characters. Either may be the
    # one that cut the text. A script counts the UTF-8 bytes of the text as it
    # sends it, line breaks and all; they only differ from the characters
    # where the text has more than ASCII.
    def self.limit_reached(text)
      typed = text.gsub("\r\n", "\n")
      if [ typed.length, typed.encode("UTF-16LE").bytesize / 2 ].any? { it.between?(LIMIT - SLACK, LIMIT) }
        [ "characters", typed.length ]
      elsif !text.ascii_only? && text.bytesize.between?(LIMIT - BYTE_SLACK, LIMIT)
        [ "bytes", text.bytesize ]
      end
    end
    private_class_method :limit_reached
  end
end
