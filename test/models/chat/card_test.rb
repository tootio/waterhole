require "test_helper"

class Chat::CardTest < ActiveSupport::TestCase
  include ChatStubs

  setup do
    @request = registration_requests(:pending_alpha)
    @request.update_columns(ip: "198.51.100.5", ip_country: "DE", ip_asn_org: "Example Net", email_mx_checked_at: Time.current)
    @request.flags.delete_all
  end

  def card(**) = Chat::Card.for(@request, create_chat_bot(**))

  test "by default only what identifies the registration" do
    card = self.card
    assert_equal [ [ "Flags", "none" ], [ "Country", "Germany" ] ], card.rows
    assert_no_match(/fastmail|198\.51|smaller server/, card.to_s)
    assert card.url.end_with?("/requests/#{@request.id}")
  end

  test "the owner can add to it" do
    rows = card(card_fields: ChatBot::CARD_FIELDS).rows.to_h

    assert_equal "rowan@fastmail.com", rows["Email"]
    assert_equal "198.51.100.5, Example Net", rows["IP"]
    assert_match "smaller server", rows["Reason"]
  end

  test "of other herds' signals, only how serious they are" do
    @request.instance.update!(signals_opted_in: true, signals_approved: true)
    rules = Flags.cross_instance_rules.map(&:rule_name)
    @request.flags.create!(rule: rules[0], severity: "warning", details: { "instances" => [ "beta.example" ] })
    @request.flags.create!(rule: rules[1], severity: "warning", details: { "instances" => [ "beta.example", "gamma.example" ] })
    @request.flags.create!(rule: rules[2], severity: "critical", details: { "instances" => [ "beta.example" ] })
    @request.flags.create!(rule: "tor_relay", severity: "warning", details: {})

    card = self.card
    assert_equal "Tor relay; other herds: 1 critical, 2 warnings", card.rows.to_h["Flags"]
    assert_no_match(/beta|gamma/, card.to_h.to_s)
    assert_empty card.notes
  end

  test "nothing of other herds when there is nothing from them, or the instance stopped sharing" do
    rule = Flags.cross_instance_rules.first.rule_name
    @request.flags.create!(rule:, severity: "warning", details: { "instances" => [] })
    assert_equal "none", card.rows.to_h["Flags"]

    @request.flags.delete_all
    @request.flags.create!(rule:, severity: "warning", details: { "instances" => [ "beta.example" ] })
    @request.instance.update!(signals_opted_in: false)
    assert_equal "none", Chat::Card.for(@request.reload, @request.instance.chat_bots.sole).rows.to_h["Flags"]
  end

  # What a herd rejected itself is no secret to its own room. That another has the
  # same only adds how serious that is.
  test "matches in the own queue are shown, the same whether or not others match too" do
    @request.instance.update!(signals_opted_in: true, signals_approved: true)
    instances(:beta).update!(signals_opted_in: true, signals_approved: true)
    reason = "I would love to join your friendly community because I enjoy photography, hiking and long talks about open source"
    @request.update!(invite_request: reason)
    registration_requests(:claimed_alpha).update!(invite_request: reason)
    @request.recompute_flags!
    before = card.rows.to_h["Flags"]
    assert_equal "Similar join reason", before

    instances(:beta).registration_requests.first.update!(invite_request: reason)
    @request.recompute_flags!
    assert_equal [ "beta.example" ], @request.flags.find_by!(rule: "similar_reason").details["instances"]
    assert_equal "#{before}; other herds: 1 warning", Chat::Card.for(@request.reload, @request.instance.chat_bots.sole).rows.to_h["Flags"]
  end

  test "says when flags may still come" do
    assert_empty card.notes.grep(/mail servers/)
    @request.update_columns(email_mx_checked_at: nil)

    assert_match "have not been checked yet", Chat::Card.for(@request, @request.instance.chat_bots.sole).notes.first
  end

  test "commands have to stand alone" do
    parse = ->(text, target: "$card") { Chat::Interaction.from_text(text, id: "$1", sender: "@a:b", target:)&.action }

    assert_equal "approve", parse.(" Approve\n")
    assert_equal "approve", parse.("accept")
    assert_equal "reject", parse.("reject")
    assert_nil parse.("don't approve")
    assert_nil parse.("approve?")
    assert_nil parse.("approve", target: nil)
  end
end
