# Picks the phrases of a join reason most worth searching the web for, to find
# where a pasted reason was copied from: a scraped profile bio, a forum post,
# another site's signup.
#
# An exact-phrase search needs words that are in the source as they stand, in
# a run long enough to be unique and short enough for search engines to treat
# as one phrase. So a phrase is a run of consecutive words from one sentence,
# scored by how distinctive its words are: the stock wording of join reasons
# ("I would like to join this community") and the most common English words
# count for little, long words and coined ones ("AntiTheist", "GenX") for more.
#
# Links, addresses and handles break a run: search engines read them as
# operators or tokens, not as phrase words, and they can be looked up directly.
# A last word cut off by the form ("an" for "and") is left out, since it is not
# in the source.
module ReasonSnippets
  MIN_WORDS = 5
  MAX_WORDS = 12
  # Scripts written without spaces: a run of characters instead of words.
  MAX_CHARS = 24
  MIN_CHARS = 8
  # Below this a phrase is stock wording, found on countless unrelated pages.
  MIN_SCORE = 4.0

  # Sentence ends in any script (Flags::TruncatedReason::SENTENCE_END), and
  # in scripts written without spaces, the marks that end one by themselves.
  SENTENCE = /(?<=[\p{Sentence_Terminal}…។])\s+|\n+|(?<=[。！？။។።])/
  # A link, address, handle or hashtag, once brackets and trailing
  # punctuation around it are taken off.
  BREAKER = %r{\A(?:(?:https?://|www\.)\S+|\S+@\S+\.\S+|@\S+|#\S+)\z}i
  WRAPPING = /\A[(\[{<"'“‘«]+|[)\]}>"'”’».,;:!?]+\z/
  PUNCTUATION = /\A[^\p{L}\p{N}]+|[^\p{L}\p{N}]+\z/
  # Quotes inside the phrase would end the quoted search early; engines ignore
  # punctuation in a phrase anyway.
  QUOTES = "\"“”„«»"

  # Words that tell one reason from another not at all.
  COMMON = %w[
    a about after all also am an and any are as at be because been but by can
    could do for from get go had has have he her here him his how i i'd i'm i've
    if in into is it it's its just like me more my no not now of on one or other
    our out really so some such than that the their them then there these they
    this to too up us very want was we were what when where which who will with
    would you your yourself
    account accounts community communities fediverse friendly instance interested
    join joining looking mastodon nice people place please server space thank
    thanks toot twitter x bluesky hello hi hey new social media
  ].to_set.freeze

  module_function

  # Up to `limit` phrases, the most distinctive first, each from a different
  # sentence. Empty when nothing is long enough to be worth a search.
  def call(text, limit: 2)
    # Before line breaks are normalised: a script's cut counts them as sent.
    cut = Flags::TruncatedReason.cut_off?(text)
    text = text.to_s.gsub("\r\n", "\n")
    text = without_cut_word(text) if cut

    text.split(SENTENCE).filter_map { best_in(it) }.select { |_, score| score >= MIN_SCORE }
      .sort_by.with_index { |(_, score), i| [ -score, i ] }
      .map(&:first).uniq.first(limit)
  end

  # The text without the word the form cut through. In a script written
  # without spaces the last space-free chunk can be the whole text, so there
  # it is the last word by ICU's reckoning.
  def without_cut_word(text)
    text = text.rstrip
    last = text[/\S+\z/].to_s
    return text.delete_suffix(last) unless last.match?(Words::NO_SPACES)

    word = Words.tokens(last).last
    word ? text.sub(/#{Regexp.escape(word)}[^\p{L}\p{N}]*\z/, "") : text
  end

  # [phrase, score] for the best run in one sentence, or nil.
  def best_in(sentence)
    sentence = sentence.squish
    return chars_run(sentence) if sentence.match?(Words::NO_SPACES) && sentence.count(" ") < 3

    runs(sentence).flat_map { windows(it) }.max_by { |_, score| score }
  end

  # Runs of consecutive phrase words, split at links, addresses and handles.
  def runs(sentence)
    sentence.split.slice_when { |a, b| breaker?(a) || breaker?(b) }
      .reject { breaker?(it.first) }
  end

  def breaker?(word) = word.gsub(WRAPPING, "").match?(BREAKER)

  def windows(words)
    return [] if words.size < MIN_WORDS

    size = [ words.size, MAX_WORDS ].min
    words.each_cons(size).map { |window| [ phrase(window), window.sum { weight(it) } ] }
  end

  # The longest stretch between links and handles, from its start.
  def chars_run(sentence)
    text = runs(sentence).map { it.join(" ") }.max_by(&:length).to_s.delete(QUOTES).gsub(PUNCTUATION, "")
    return nil if text.length < MIN_CHARS

    [ text[0, MAX_CHARS], text[0, MAX_CHARS].length / 3.0 ]
  end

  def phrase(words) = words.join(" ").delete(QUOTES).gsub(PUNCTUATION, "")

  def weight(word)
    bare = word.gsub(PUNCTUATION, "")
    # I’m and I'm alike: phones and Macs type the curly apostrophe.
    return 0.0 if bare.empty? || COMMON.include?(bare.downcase.tr("’", "'"))

    score = 1.0
    score += 0.5 if bare.length >= 7
    # Coined and run-together words: AntiTheist, GenX, ex-Redditor.
    score += 0.5 if bare.match?(/\p{Ll}\p{Lu}|\p{L}-\p{L}|\p{L}\p{N}|\p{N}\p{L}/)
    score
  end
end
