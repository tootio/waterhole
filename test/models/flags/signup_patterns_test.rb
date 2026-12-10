require "test_helper"

# The two flags aimed at signup farms that rotate their addresses through
# residential proxies: similar_reason and signup_burst.
class Flags::SignupPatternsTest < ActiveSupport::TestCase
  TEMPLATE = "Hi, I am %s, a digital artist from Berlin and I would love to share my illustrations and meet other creative people here."
  # Long enough that a swapped name stays within MAX_DISTANCE under nearly
  # every key (all but 11 of 3000 pairs over 1000 keys), so the flag tests
  # don't hang on the test key. How close shorter variations land is tested
  # over several keys below.
  FARM_TEMPLATE = "#{TEMPLATE} I mostly draw city scenes and old buildings, sometimes portraits of friends, and I post new work every week or so."

  setup do
    @alpha = instances(:alpha)   # participates
    @beta  = instances(:beta)    # participates
    @gamma = instances(:gamma)   # does not
  end

  def signup(instance, id, reason: "Just a quiet person who likes reading and writing about old maps and rivers.",
             username: "user#{id}", email: "#{username}@example.org", ip: "198.51.100.#{id % 250}", at: Time.current)
    instance.registration_requests.create!(mastodon_account_id: "sp#{id}", username:, email:, ip:,
      invite_request: reason, signed_up_at: at, confirmed: true, locale: "en")
  end

  def flag(request, rule) = request.tap(&:recompute_flags!).reload.flags.find_by(rule:)

  # --- fingerprints --------------------------------------------------------

  test "template variations fingerprint close, different reasons far apart" do
    a = ReasonFingerprint.call(format(TEMPLATE, "Anna"))
    b = ReasonFingerprint.call(format(TEMPLATE, "Marco"))
    other = ReasonFingerprint.call("Looking for a place to talk about open source databases, especially PostgreSQL tuning.")

    assert_operator distance(a, b), :<=, ReasonFingerprint::MAX_DISTANCE
    assert_operator distance(a, other), :>, ReasonFingerprint::MAX_DISTANCE
  end

  # Templates in scripts written without spaces, with a word to change and a
  # reason that has nothing to do with them.
  FOREIGN_TEMPLATES = {
    "Chinese" => [ "你好，我是%s，一名来自柏林的数字艺术家，我很想在这里分享我的插画，认识其他有创意的人。",
      %w[安娜 马可], %w[插画 照片], "想找个地方讨论开源数据库，特别是PostgreSQL的性能调优。" ],
    "Japanese" => [ "こんにちは、%sです。ベルリン出身のデジタルアーティストで、ここでイラストを共有して、クリエイティブな人たちと出会いたいです。",
      %w[アンナ マルコ], %w[イラスト 写真], "オープンソースのデータベース、特にPostgreSQLのチューニングについて話せる場所を探しています。" ],
    "Thai" => [ "สวัสดีครับ ผมชื่อ%s เป็นศิลปินดิจิทัลจากเบอร์ลิน อยากแบ่งปันภาพวาดของผมและพบปะผู้คนที่มีความคิดสร้างสรรค์ที่นี่",
      %w[อันนา มาร์โก], %w[ภาพวาด ภาพถ่าย], "กำลังมองหาที่สำหรับพูดคุยเกี่ยวกับฐานข้อมูลโอเพนซอร์ส โดยเฉพาะการปรับแต่ง PostgreSQL" ]
  }.freeze

  # How close a variation lands depends on the key, so these are counted over
  # several: most variations match, no unrelated reason does.
  FOREIGN_TEMPLATES.each do |language, (template, names, change, unrelated)|
    test "#{language} template variations fingerprint close, different reasons far apart" do
      text = format(template, names.first)
      close, far = 0, 0
      20.times do |k|
        with_hmac_key("variation-key-#{k}") do
          a = ReasonFingerprint.call(text)
          close += [ format(template, names.last), text.sub(*change) ]
            .count { distance(a, ReasonFingerprint.call(it)) <= ReasonFingerprint::MAX_DISTANCE }
          far += 1 if distance(a, ReasonFingerprint.call(unrelated)) > ReasonFingerprint::MAX_DISTANCE
        end
      end

      assert_operator close, :>=, 28, "variations matched under #{close} of 40 keys"
      assert_equal 20, far
    end
  end

  test "short reasons get no fingerprint" do
    assert_nil ReasonFingerprint.call("I want to join please")
    assert_nil ReasonFingerprint.call("我想加入这个社区。")
    assert_nil ReasonFingerprint.call(nil)
  end

  test "the fingerprint is keyed" do
    text = format(TEMPLATE, "Anna")
    original = ReasonFingerprint.call(text)
    with_hmac_key("another-key-entirely-different") do
      refute_equal original, ReasonFingerprint.call(text)
    end
  end

  def distance(x, y) = ((x ^ y) & (2**64 - 1)).to_s(2).count("1")

  def with_hmac_key(value)
    saved = ENV["WATERHOLE_SHARING_HMAC_KEY"]
    ENV["WATERHOLE_SHARING_HMAC_KEY"] = value
    yield
  ensure
    ENV["WATERHOLE_SHARING_HMAC_KEY"] = saved
  end

  # --- similar_reason --------------------------------------------------------

  test "a templated reason matches across participating instances, by domain only" do
    here  = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"), username: "anna")
    local = signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"), username: "marco")
    signup(@beta, 3, reason: format(FARM_TEMPLATE, "Lena"), username: "lena")

    found = flag(here, "similar_reason")
    assert_equal "warning", found.severity, "several matches is the pattern of a farm"
    assert_equal 2, found.details["count"]
    assert_equal [ { "id" => local.id, "username" => "marco", "rejected" => false } ], found.details["requests"]
    assert_equal [ "beta.example" ], found.details["instances"]
  end

  test "a single match is only info" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"))

    assert_equal "info", flag(here, "similar_reason").severity
  end

  test "a single match on another instance is a warning" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    signup(@beta, 2, reason: format(FARM_TEMPLATE, "Marco"))

    found = flag(here, "similar_reason")
    assert_equal "warning", found.severity
    assert_equal [ "beta.example" ], found.details["instances"]
  end

  test "a single match already rejected here is a warning" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    rejected = signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"), username: "marco")
    rejected.update!(status: "rejected_elsewhere")

    found = flag(here, "similar_reason")
    assert_equal "warning", found.severity
    assert_equal 1, found.details["rejected"]
    assert_equal [ { "id" => rejected.id, "username" => "marco", "rejected" => true } ], found.details["requests"]
  end

  test "rejected matches lead the list, even signed up earlier" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    rejected = signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"), at: 1.hour.ago)
    rejected.update!(status: "rejected")
    pending = signup(@alpha, 3, reason: format(FARM_TEMPLATE, "Jo"), at: 1.minute.from_now)

    assert_equal [ rejected.id, pending.id ], flag(here, "similar_reason").details["requests"].pluck("id")
  end

  test "a decision's fan-out reaches pending requests before decided ones" do
    rejected = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    decided = signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"), at: 1.minute.from_now)
    decided.update!(status: "rejected")
    pending = signup(@alpha, 3, reason: format(FARM_TEMPLATE, "Jo"), at: 1.hour.ago)

    assert_equal [ pending.id, decided.id ], Flags::SimilarReason.counterparts(rejected).map(&:id)
  end

  test "rejecting a match escalates the requests that resemble it" do
    here  = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    other = signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"))
    assert_equal "info", flag(here, "similar_reason").severity

    perform_enqueued_jobs { other.update!(status: "rejected") }

    assert_equal "warning", here.reload.flags.find_by(rule: "similar_reason").severity
  end

  test "another instance's decision is never disclosed" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    signup(@beta, 2, reason: format(FARM_TEMPLATE, "Marco")).update!(status: "rejected")

    found = flag(here, "similar_reason")
    assert_equal 0, found.details["rejected"]
    assert_empty found.details["requests"]
    assert_equal [ "beta.example" ], found.details["instances"]
  end

  # participating? reads the loaded record, the scope the table: while an
  # approval is revoked mid-sync they disagree, and the own queue must not drop out.
  test "the own queue is compared even when the loaded instance is out of date" do
    here = signup(@alpha, 1, reason: format(FARM_TEMPLATE, "Anna"))
    signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"))
    Instance.where(id: @alpha.id).update_all(signals_approved: false)

    assert here.instance.participating?, "the record in memory still says participating"
    assert flag(here, "similar_reason")
  end

  test "a non-participating instance is compared with its own queue only, and not seen" do
    here = signup(@gamma, 1, reason: format(FARM_TEMPLATE, "Anna"))
    signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco"))

    assert_nil flag(here, "similar_reason")
  end

  test "a new signup flags the requests it resembles" do
    earlier = signup(@beta, 1, reason: format(FARM_TEMPLATE, "Anna"))
    assert_nil flag(earlier, "similar_reason")

    perform_enqueued_jobs { signup(@alpha, 2, reason: format(FARM_TEMPLATE, "Marco")) }

    assert flag(earlier, "similar_reason")
  end

  # --- signup_burst ------------------------------------------------------------

  test "same-shaped signups within an hour, each from a different network, are a burst" do
    now = Time.current
    requests = 5.times.map do |i|
      signup(i.even? ? @alpha : @beta, 10 + i, username: "name#{rand(10..99)}", email: "x#{i}+#{rand(10..99)}@#{i.even? ? "gmail.com" : "googlemail.com"}",
        ip: "203.0.113.#{10 + i}", at: now + i.minutes)
    end

    found = flag(requests.first, "signup_burst")
    assert_equal "warning", found.severity
    assert_equal 5, found.details["count"]
    assert_equal 5, found.details["networks"]
    assert_equal "gmail.com a9 en", found.details["shape"]
    assert_equal [ "beta.example" ], found.details["instances"]
  end

  test "a burst on this instance alone is only info" do
    now = Time.current
    requests = 5.times.map { |i| signup(@alpha, 40 + i, username: "name#{i}", email: "w#{i}@gmail.com", ip: "203.0.113.#{70 + i}", at: now + i.minutes) }

    found = flag(requests.first, "signup_burst")
    assert_equal "info", found.severity
    assert_empty found.details["instances"]
  end

  test "the same network repeated is not the proxy pattern" do
    now = Time.current
    requests = 5.times.map { |i| signup(@alpha, 20 + i, username: "name#{i}", email: "y#{i}@gmail.com", ip: "203.0.113.50", at: now + i.minutes) }

    assert_nil flag(requests.first, "signup_burst")
  end

  test "spread over more than the window is not a burst" do
    now = Time.current
    requests = 5.times.map { |i| signup(@alpha, 30 + i, username: "name#{i}", email: "z#{i}@gmail.com", ip: "203.0.113.#{60 + i}", at: now + (i * 40).minutes) }

    assert_nil flag(requests.first, "signup_burst")
  end

  test "the shape keeps separators and collapses runs" do
    assert_equal "a_a9", SignupShape.pattern("anna_berg2")
    assert_equal "ax", SignupShape.pattern("bpac455adb6e244c47")
    assert_equal "x", SignupShape.pattern("ac455adb6e244c47")
    assert_equal "xa9", SignupShape.pattern("455ADb6E244C47x123923")
    assert_equal "a_x", SignupShape.pattern("user_455adb6e244c47")
    assert_equal SignupShape.pattern("bpac455adb6e244c47"), SignupShape.pattern("bp621291304a0fbf9a")
    # invalid usernames work, too
    assert_equal "a.a9", SignupShape.pattern("John.Smith84")
    assert_equal "a(a)🕹", SignupShape.pattern("CRÄZY(ا)🕹")
    # but we refuse null-bytes
    assert_raises(ArgumentError) { SignupShape.pattern("John.\x00Smith84") }
    assert_equal "gmail.com a9 -", SignupShape.call(email_domain: "gmail.com", username: "bob7", locale: nil)
  end

  include ActiveJob::TestHelper
end
