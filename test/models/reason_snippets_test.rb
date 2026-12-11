require "test_helper"

class ReasonSnippetsTest < ActiveSupport::TestCase
  BIO = <<~TEXT.squish
    Neurodivergent AntiTheist GenX AnimalLover with severe CPTSD . I have good and
    bad days. Doing my best but liable to shitpost. My neurodivergence is not a
    disability or disorder. I do not lack something that I "should" have. I should
    not be categorised or pitied and I am not a box to be ticked. I simply have a
    neurotype that is different from many people (but is shared by many other
    people). I have pride in myself and my neurotype and I will not apologise for it.
  TEXT

  test "the most distinctive phrases come first, one per sentence, with their quotes removed" do
    snippets = ReasonSnippets.call(BIO[0, Flags::TruncatedReason::LIMIT])

    assert_equal "Neurodivergent AntiTheist GenX AnimalLover with severe CPTSD", snippets.first
    assert_equal 2, snippets.size
    assert snippets.none? { it.include?('"') }
  end

  test "a phrase is words as they stand in the reason, at most MAX_WORDS of them" do
    ReasonSnippets.call(BIO).each do |snippet|
      assert_includes BIO.delete('"'), snippet
      assert_operator snippet.split.size, :<=, ReasonSnippets::MAX_WORDS
    end
  end

  test "a word cut off by the form is not searched for" do
    cut = BIO[0, Flags::TruncatedReason::LIMIT]
    assert cut.end_with?(" an")

    assert ReasonSnippets.call(cut, limit: 10).none? { it.end_with?(" an") }
  end

  test "a word cut off by a script counting bytes is not searched for, line breaks and all" do
    limit = Flags::TruncatedReason::LIMIT
    list = ("Fiske\r\nFåglar\r\nVäder\r\n" * 30).byteslice(0, limit - 58).sub(/[^\n]*\z/, "")
    cut = "#{list}Jag fotograferar strömstararna vid Skellefteälvens forsar varje vår".byteslice(0, limit)
    assert_operator cut.gsub("\r\n", "\n").bytesize, :<, limit - Flags::TruncatedReason::BYTE_SLACK

    assert_equal [ "Jag fotograferar strömstararna vid Skellefteälvens" ], ReasonSnippets.call(cut)
  end

  test "stock join wording and short reasons are not worth a search" do
    assert_empty ReasonSnippets.call("Hi! I would like to join this community because I love Mastodon and want to find nice people here.")
    assert_empty ReasonSnippets.call("Photographer, Leipzig.")
    assert_empty ReasonSnippets.call(nil)
  end

  test "links, addresses and handles split a phrase rather than land in it" do
    snippets = ReasonSnippets.call("I'm @rowan@photo.example, see https://rowan.example — I mostly shoot abandoned railway stations and brutalist housing estates.")

    assert_equal [ "I mostly shoot abandoned railway stations and brutalist housing estates" ], snippets
  end

  test "a cut-off reason without spaces keeps everything but its last word" do
    text = ("我是一名来自上海的软件工程师，喜欢开源软件和摄影，" * 20)[0, Flags::TruncatedReason::LIMIT]

    assert_equal [ "我是一名来自上海的软件工程师，喜欢开源软件和摄影" ], ReasonSnippets.call(text)
  end

  test "quotes and links in text without spaces stay out of the phrase" do
    snippet, = ReasonSnippets.call("我朋友说\"这里很好\"所以我来了 https://x.example 再见")

    assert_equal "我朋友说这里很好所以我来了", snippet
  end

  test "a link in brackets splits a phrase, a word with a # inside does not" do
    snippets = ReasonSnippets.call("I post (https://rowan.example) abandoned railway stations and brutalist housing estates in C# daily.")

    assert_equal [ "abandoned railway stations and brutalist housing estates in C# daily" ], snippets
  end

  test "curly apostrophes count as stock wording too" do
    assert_empty ReasonSnippets.call("I’d love to join, I’m looking for a calm place, it’s nice here.")
  end

  test "a sentence repeated is offered once, leaving room for the next" do
    sentence = "I mostly shoot abandoned railway stations and brutalist housing estates."
    snippets = ReasonSnippets.call("#{sentence} #{sentence} Neurodivergent AntiTheist GenX AnimalLover with severe CPTSD.")

    assert_equal 2, snippets.uniq.size
  end

  test "text without spaces is searched by a run of characters" do
    snippet, = ReasonSnippets.call("我是一名来自上海的软件工程师，喜欢开源软件和摄影，希望在这里认识更多朋友。")

    assert_equal "我是一名来自上海的软件工程师，喜欢开源软件和摄影", snippet
  end
end
