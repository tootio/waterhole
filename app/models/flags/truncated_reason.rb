module Flags
  # The join reason fills Mastodon's length limit exactly and stops mid-sentence:
  # a longer text pasted in and cut off by the form. Someone writing their own
  # reason rarely runs into the limit and leaves the last sentence unfinished;
  # someone pasting a bio scraped from elsewhere does, and that text is worth a
  # web search.
  #
  # Only `info`: a wordy applicant can hit the limit while typing too. It says
  # "this was probably pasted from somewhere", not "this is spam".
  class TruncatedReason < Rule
    # Mastodon's UserInviteRequest::TEXT_SIZE_LIMIT.
    LIMIT = 420
    # A cut that lands after a space can lose that space on the way.
    SLACK = 1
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
      return nil unless self.class.cut_off?(text)

      detect(:info, length: text.gsub("\r\n", "\n").length, limit: LIMIT,
        ending: text.rstrip.split(/\s+/).last(ENDING_WORDS).join(" ").last(ENDING_CHARS))
    end

    # Whether the text looks cut off by the form: at the limit, and not ending
    # where a sentence may.
    def self.cut_off?(text)
      text = text.to_s.gsub("\r\n", "\n")
      return false unless at_limit?(text)

      stripped = text.rstrip
      return false if stripped.match?(SENTENCE_END) || stripped.match?(SMILEY)

      !stripped[/\X\z/].to_s.match?(EMOJI)
    end

    # The form counts what the browser does, UTF-16 code units; Mastodon's
    # validation counts characters. Either may be the one that cut the text.
    def self.at_limit?(text)
      [ text.length, text.encode("UTF-16LE").bytesize / 2 ].any? { it.between?(LIMIT - SLACK, LIMIT) }
    end
    private_class_method :at_limit?
  end
end
