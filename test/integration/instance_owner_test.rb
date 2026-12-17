require "test_helper"

# Naming the owner on the DNS instructions, and seeing who it is.
class InstanceOwnerPagesTest < ActionDispatch::IntegrationTest
  def instructions(*records, domain: "newcomer.example", **params)
    with_chat_bots do
      DnsAllowlist.stub_resolver(dns_records(records)) { get verification_path(instance_domain: domain, **params) }
    end
    assert_response :success
  end

  def assert_record(**expected)
    assert_select "[data-signals-choice-target=variant]:not([hidden]) button[data-clipboard-value=?]",
      DnsAllowlist.expected_value(**expected)
  end

  test "without a record yet, the owner starts out as the instance's contact account" do
    stub_contact_account("newcomer.example", "hosting")
    instructions

    assert_select "input[name=owner][value=hosting]"
    assert_select "p", /is the contact account newcomer.example shows publicly/
    assert_record(owner: "hosting")
    assert_select "h2", "6. Check it"
  end

  test "what the admin enters wins, an empty field included" do
    stub = stub_contact_account("newcomer.example", "hosting")

    instructions(owner: "@avery")
    assert_record(owner: "avery")
    instructions(owner: "")
    assert_record
    assert_select "button", { text: /Use @/, count: 0 }
    assert_not_requested stub
  end

  test "something that is not a username names nobody and says so" do
    instructions(owner: "avery@newcomer.example")

    assert_select "[role=alert]:not([hidden])", /not a username/
    assert_select "input[name=owner][value=?]", "avery@newcomer.example"
    assert_record
  end

  # Or they would hear that the record is fine and someone else could be named.
  test "a published owner that is not a username is pointed out, and nobody else suggested" do
    stub = stub_contact_account("newcomer.example", "hosting")
    instructions(txt_record(owner: "avery@newcomer.example"))

    assert_select "[role=alert]:not([hidden])", /not a username/
    assert_select "input[name=owner][value=?]", "avery@newcomer.example"
    assert_select "button", { text: /Use @/, count: 0 }
    assert_select "p", /names nobody as owner \(“avery@newcomer.example” is not a username\)/
    assert_record
    assert_not_requested stub

    instructions(txt_record(owner: "avery@newcomer.example"), owner: "avery")
    assert_select "[role=alert]:not([hidden])", { text: /not a username/, count: 0 }
    assert_record(owner: "avery")
  end

  test "the published owner stays when the record is republished" do
    stub = stub_contact_account("newcomer.example", "hosting")
    instructions(txt_record(signals: true, owner: "avery"))

    assert_record(signals: true, owner: "avery")
    assert_not_requested stub
  end

  # Accepting new terms must not appoint someone nobody chose.
  test "a published record without an owner is only offered the contact account" do
    stub_contact_account("newcomer.example", "hosting")
    instructions(txt_record)

    assert_record
    # In one form with the signals choice, and after the field of the same name.
    assert_select "form:has(input[name=signals]) button[name=owner][value=hosting]", "Use @hosting"
  end

  test "conflicting records keep the recorded owner and ask no server" do
    instances(:alpha).update!(owner_username: "avery")
    instructions(txt_record(owner: "blake"), txt_record, domain: "alpha.example")

    assert_select "input[name=owner][value=avery]"
  end

  test "a domain the operator refuses is never contacted" do
    stub = stub_contact_account("spam.example", "x")
    DomainPolicy.find_or_create_by!(domain: "spam.example") { it.kind = "blocked" }
    instructions(domain: "spam.example")

    assert_not_requested stub
  end

  test "the page renders when the instance cannot be reached" do
    stub_request(:get, "https://newcomer.example/api/v2/instance").to_timeout
    instructions

    assert_select "input[name=owner]:not([value])"
    assert_record
  end

  # See also test/system/dns_record_test.rb.
  test "Check again keeps the signals choice and the owner, and nothing odd" do
    check_again = lambda do |**params|
      with_chat_bots do
        DnsAllowlist.stub_resolver(dns_records([])) { post verification_path, params: { instance_domain: "newcomer.example", **params } }
      end
    end

    check_again.(owner: "avery", signals: "on")
    assert_redirected_to verification_path(instance_domain: "newcomer.example", signals: "on", owner: "avery", anchor: "bring-your-herd")
    check_again.(owner: { x: "1" }, signals: { x: "1" })
    assert_response :redirect
  end

  # A link can carry other choices than the record.
  test "what is published now is said next to what is suggested" do
    instructions(txt_record(owner: "avery"), owner: "mallory", signals: "on")

    assert_record(signals: true, owner: "mallory")
    assert_select "p", /The one you publish now does not share signals\s+and names @avery as owner\./
  end

  test "the refusal page when signing in suggests the same owner" do
    stub_contact_account("newcomer.example", "hosting")
    with_chat_bots do
      DnsAllowlist.stub_resolver(dns_records([])) { post session_path, params: { domain: "newcomer.example" } }
    end

    assert_response :forbidden
    assert_select "input[name=owner][value=hosting]"
    assert_record(owner: "hosting")
  end

  test "signing in from a domain the operator refuses never contacts it" do
    stub = stub_contact_account("spam.example", "x")
    DomainPolicy.find_or_create_by!(domain: "spam.example") { it.kind = "blocked" }
    with_chat_bots { post session_path, params: { domain: "spam.example" } }

    assert_response :forbidden
    assert_not_requested stub
  end

  test "without chat bots nobody is asked for, but a published owner is kept" do
    DnsAllowlist.stub_resolver(dns_record(owner: "avery")) { get verification_path(instance_domain: "newcomer.example") }

    assert_select "input[name=owner][type=text]", count: 0
    assert_select "h2", "5. Check it"
    assert_record(owner: "avery")
  end

  test "my herd shows the owner, to its own moderators only" do
    sign_in_as moderators(:avery)
    with_chat_bots do
      get herd_path(instances(:alpha))
      assert_select "#owner", /Nobody/

      instances(:alpha).update!(owner_username: "avery")
      get herd_path(instances(:alpha))
      assert_select "#owner", /@avery.*\(you\)/m

      instances(:alpha).update!(owner_username: "stranger")
      get herd_path(instances(:alpha))
      assert_select "#owner", /nobody by that name is a moderator here/

      get herd_path(instances(:beta))
      assert_select "#owner", count: 0
    end
  end
end
