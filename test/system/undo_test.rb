require "application_system_test_case"

# The undo tray (undo_controller.js), across pages.
class UndoSystemTest < ApplicationSystemTestCase
  setup do
    @rowan = registration_requests(:pending_alpha)
    @claimed = registration_requests(:claimed_alpha) # next in the list, held by Blake
    @claimed.update_columns(claimed_at: 5.minutes.ago)
    sign_in_as moderators(:avery)
  end

  test "u undoes the latest decision from the next request's page" do
    visit registration_request_path(@rowan)
    press "r"
    assert_selector "h1", text: @claimed.username
    within("#undo_tray") { assert_text(/Rejecting @#{@rowan.username} in \d+ s/) }

    press "u"

    assert_selector "h1", text: @rowan.username
    assert_text "Undone."
    assert_no_selector "#undo_tray form"
    assert_nil @rowan.reload.decision
  end

  test "going back shows that the request is decided" do
    visit registration_request_path(@rowan)
    press "r"
    assert_selector "h1", text: @claimed.username

    page.go_back

    assert_text "You decided to reject this."
    assert_selector "#undo_tray form"
  end

  test "undo disappears once the time is over" do
    visit registration_request_path(@rowan)
    click_on "Approve", match: :first
    assert_selector "#undo_tray button", text: "Undo"
    # As after 8 of the 10 seconds.
    page.execute_script("document.querySelector('[data-controller=undo]').dataset.undoSecondsValue = '1.5'")

    assert_text "Approving @#{@rowan.username} now…", wait: 4
    assert_no_selector "#undo_tray button"
  end

  test "a colleague's claim asks first, and a does not decide behind the question" do
    visit registration_request_path(@claimed)
    press "a"
    within("#confirm-message") { assert_text "Blake claimed this" }
    press "r"
    assert_nil @claimed.reload.decision

    click_on "Confirm"
    within("#undo_tray") { assert_text "Approving @#{@claimed.username}" }
  end

  private

  def press(*keys) = page.driver.browser.action.send_keys(*keys).perform
end
