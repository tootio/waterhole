require "test_helper"

# `owner=` in the instance admin's DNS record names the moderator who may set up
# chat bots.
class InstanceOwnerTest < ActiveSupport::TestCase
  setup { @instance = instances(:alpha) }

  def owner_in(value) = DnsAllowlist.call("alpha.example", resolver: dns_records([ txt_record(owner: value) ])).owner

  test "the record names a local username, with or without the @" do
    assert_equal "avery", owner_in("avery")
    assert_equal "avery", owner_in("@avery")
    assert_equal "Avery_2", owner_in("Avery_2")
  end

  test "anything but a local username names nobody" do
    [ "avery@elsewhere.example", "@avery@alpha.example", "", "@", "a b", "avery,blake", "-avery", "a" * 65 ].each do |value|
      assert_nil owner_in(value), value.inspect
    end
  end

  test "what isn't a username is kept to point it out" do
    unreadable = ->(record) { DnsAllowlist.call("alpha.example", resolver: dns_records([ record ])).unreadable_owner }

    assert_equal "avery@alpha.example", unreadable.(txt_record(owner: "avery@alpha.example"))
    assert_equal "avery@alpha.example", unreadable.("v=waterhole1; host=#{Waterhole::Deployment.host}; accepted=old; owner=avery@alpha.example")
    [ txt_record(owner: "avery"), txt_record(owner: ""), txt_record ].each { assert_nil unreadable.(it) }
  end

  test "a record for another deployment names no owner here" do
    result = DnsAllowlist.call("alpha.example",
      resolver: dns_records([ txt_record, txt_record(host: "other.example", owner: "avery") ]))

    assert result.verified?
    assert_nil result.owner
  end

  test "the expected record can name an owner" do
    assert_includes DnsAllowlist.expected_record("alpha.example", signals: true, owner: "avery"), "; signals=on; owner=avery\""
    refute_includes DnsAllowlist.expected_record("alpha.example"), "owner"
  end

  test "verification records the owner, a new one, and none" do
    verify_against(@instance, dns_record(owner: "avery"))
    assert moderators(:avery).reload.instance_owner?
    refute moderators(:blake).reload.instance_owner?

    verify_against(@instance, dns_record(owner: "BLAKE"))
    refute moderators(:avery).reload.instance_owner?
    assert moderators(:blake).reload.instance_owner?

    verify_against(@instance, dns_record)
    assert_nil @instance.owner_username
    refute moderators(:blake).reload.instance_owner?
  end

  test "a record with outdated terms still names the owner" do
    with_legal_documents { verify_against(@instance, dns_record(accepted: "old", owner: "avery")) }

    assert @instance.terms_outdated?
    assert_equal "avery", @instance.owner_username
  end

  test "a missing record ends the owner's authority at once" do
    @instance.update!(owner_username: "avery")
    verify_against(@instance, dns_records([]))

    assert_nil @instance.owner_username
    assert @instance.verified?, "access still waits for three strikes"
  end

  test "an outage or conflicting records leave the owner as it was" do
    @instance.update!(owner_username: "avery")

    verify_against(@instance, dns_unreachable)
    assert_equal "avery", @instance.owner_username

    verify_against(@instance, dns_records([ txt_record(owner: "blake"), txt_record ]))
    assert_equal "avery", @instance.owner_username
  end

  test "an owner of one instance is nobody on another" do
    instances(:beta).update!(owner_username: "avery")

    refute moderators(:avery).instance_owner?
  end

  test "a new install on the domain does not inherit the owner" do
    @instance.update!(owner_username: "avery")
    @instance.start_over!(actor_public_key: "new")

    assert_nil @instance.reload.owner_username
  end
end
