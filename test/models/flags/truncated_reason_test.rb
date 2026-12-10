require "test_helper"

class Flags::TruncatedReasonTest < ActiveSupport::TestCase
  setup { @request = registration_requests(:pending_alpha) }

  LIMIT = Flags::TruncatedReason::LIMIT

  def flag_for(reason)
    @request.update!(invite_request: reason)
    @request.recompute_flags!
    @request.reload.flags.find_by(rule: "truncated_reason")
  end

  # Words to exactly `length` characters, the last one cut wherever it falls.
  def filler(length) = ("I post about birds and old trains and the weather here " * 20)[0, length]

  test "a bio pasted in and cut off at the limit is noted, as info, with its last words" do
    bio = <<~TEXT.squish
      Neurodivergent AntiTheist GenX AnimalLover with severe CPTSD . I have good and
      bad days. Doing my best but liable to shitpost. My neurodivergence is not a
      disability or disorder. I do not lack something that I "should" have. I should
      not be categorised or pitied and I am not a box to be ticked. I simply have a
      neurotype that is different from many people (but is shared by many other
      people). I have pride in myself and my neurotype and I will not apologise for it.
    TEXT
    flag = flag_for(bio[0, LIMIT])

    assert_equal "info", flag.severity
    assert_equal({ "length" => LIMIT, "limit" => LIMIT, "ending" => "pride in myself an" }, flag.details)
  end

  test "a reason that lost the space it was cut after still counts" do
    assert flag_for(filler(LIMIT - 1))
  end

  test "a reason at the limit that ends a sentence, or on an emoji, is not flagged" do
    assert_nil flag_for(filler(LIMIT - 1) + ".")
    assert_nil flag_for(filler(LIMIT - 3) + "?”")
    assert_nil flag_for(filler(LIMIT - 2) + "。")
    assert_nil flag_for(filler(LIMIT - 2) + "\u{1F426}")
  end

  test "emoji with a skin tone, flags, keycaps, smileys and other scripts' sentence ends are endings too" do
    assert_nil flag_for(filler(LIMIT - 2) + "\u{1F44D}\u{1F3FD}")
    assert_nil flag_for(filler(LIMIT - 2) + "\u{1F1E9}\u{1F1EA}")
    assert_nil flag_for(filler(LIMIT - 3) + "1\uFE0F\u20E3")
    assert_nil flag_for(filler(LIMIT - 3) + " :)")
    assert_nil flag_for(filler(LIMIT - 3) + " <3")
    assert_nil flag_for(filler(LIMIT - 1) + "\u104B")
    assert_nil flag_for(filler(LIMIT - 1) + "\u17D4")
  end

  test "in a script without spaces, only the last few characters are kept as the ending" do
    text = ("我是一名来自上海的软件工程师，喜欢开源软件和摄影" * 20)[0, LIMIT]
    flag = flag_for(text)

    assert_equal text.last(Flags::TruncatedReason::ENDING_CHARS), flag.details["ending"]
  end

  test "a reason below the limit is not flagged, however it ends" do
    assert_nil flag_for(filler(LIMIT - 2))
    assert_nil flag_for(filler(200))
    assert_nil flag_for("")
  end

  test "the limit is counted as the browser counts it, too" do
    # 410 characters, but 420 UTF-16 code units: the form stopped it here.
    assert flag_for(filler(LIMIT - 23) + "\u{1F426}" * 10 + "and")
    # Line breaks the form counted as one character.
    assert flag_for(filler(LIMIT - 10).sub(" ", "\r\n") + "abcdefghij")
  end
end
