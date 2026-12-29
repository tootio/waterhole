require "application_system_test_case"

# signals_choice_controller.js and owner_choice_controller.js: the suggested DNS
# record says what the page says, before and after it is loaded anew.
class DnsRecordTest < ApplicationSystemTestCase
  setup do
    # For the server's threads too. test_helper clears it.
    ENV["WATERHOLE_CHAT_BOTS"] = "true"
    stub_contact_account("newcomer.example", "hosting")
  end

  teardown { ENV.delete("WATERHOLE_CHAT_BOTS") }

  # As people get there. Turbo loads the page, which runs it through domfortify.
  def instructions(*records)
    DnsAllowlist.stub_resolver(dns_records(records)) do
      visit verification_path
      fill_in "instance_domain", with: "newcomer.example"
      click_button "Check"
      yield
    end
  end

  def choose_signals(label) = find("label", text: label, exact_text: true).click
  def name_owner(name) = fill_in("Username on newcomer.example", with: name)

  def assert_record(**expected)
    suggestion = DnsAllowlist.suggestion("newcomer.example", **expected)
    assert_selector "pre code", text: suggestion.record, exact_text: true
    [ suggestion.record, suggestion.value ].each do |copied|
      assert_selector %(button[data-clipboard-value="#{copied.gsub(/["\\]/) { "\\#{it}" }}"])
    end
  end

  # The form sits below a long introduction, which the instructions replace.
  test "checking a domain shows the instructions from the top" do
    instructions do
      assert_selector "h1", text: "Bring your herd"
      assert_selector "h2", text: "1. Read the terms, and decide"
      assert_equal 0, evaluate_script("Math.round(window.scrollY)")
    end
  end

  test "checking once more adds nothing to the history" do
    stub_contact_account("another.example", "hosting")

    instructions do
      assert_selector "h1", text: "Bring your herd"
      entries = evaluate_script("history.length")

      fill_in "instance_domain", with: "another.example"
      click_button "Check"

      assert_selector "pre code", text: "_waterhole.another.example"
      assert_equal entries, evaluate_script("history.length")
    end
  end

  test "an address that can't be checked stays in the form, in view, with the reason" do
    visit verification_path
    fill_in "instance_domain", with: "mastodon.example:3000"
    click_button "Check"

    assert_selector "[role=alert]", text: "standard HTTPS port"
    assert_field "instance_domain", with: "mastodon.example:3000"
    assert evaluate_script("(box => box.top >= 0 && box.bottom <= innerHeight)(document.querySelector('[role=alert]').getBoundingClientRect())")
  end

  test "the record follows both choices as they change" do
    instructions do
      assert_record(owner: "hosting")
      name_owner ""
      assert_record
      choose_signals "Share signals"
      assert_record(signals: true)
      name_owner "@avery"
      assert_record(signals: true, owner: "avery")
      # Not usernames.
      [ "avery@newcomer.example", ".avery" ].each do |name|
        name_owner name
        assert_record(signals: true)
      end
    end
  end

  test "what is not a username is pointed out after entering it, and no longer once it is one" do
    instructions do
      name_owner "avery@newcomer.example"
      find_field("owner").send_keys :tab
      assert_text "That is not a username"

      name_owner "avery"
      assert_no_text "That is not a username"
      assert_record(owner: "avery")
    end
  end

  test "both choices are still there after taking the suggested owner, updating and checking again" do
    instructions(txt_record(accepted: LegalDocuments.digest, signals: true)) do
      assert_record(signals: true)
      choose_signals "Don't share signals"
      click_button "Use @hosting"
      assert_no_button "Use @hosting"
      assert_record(owner: "hosting")

      name_owner "avery"
      click_button "Update record"
      assert_selector "turbo-frame[src*='owner=avery']"
      assert_record(owner: "avery")

      choose_signals "Share signals"
      name_owner "blake"
      click_button "Check again"
      assert_selector "turbo-frame[src*='owner=blake']"
      assert_record(signals: true, owner: "blake")
    end
  end
end
