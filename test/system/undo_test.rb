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
    page.execute_script("const entry = document.querySelector('[data-controller=undo]'); " \
      "delete entry.dataset.undoDeadlineValue; entry.dataset.undoSecondsValue = '1.5'")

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

  test "a second key right after the first does not change the decision" do
    visit registration_request_path(@rowan)
    # Both before the next page can be there.
    page.execute_script(<<~JS)
      const press = key => document.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true }))
      press("r")
      setTimeout(() => press("a"), 0)
    JS

    assert_selector "h1", text: @claimed.username
    within("#undo_tray") { assert_text "Rejecting @#{@rowan.username}" }
    assert @rowan.reload.decision.action_reject?

    # And they work again there.
    press "u"
    assert_selector "h1", text: @rowan.username
    assert_nil @rowan.reload.decision
  end

  test "u in a dropdown picks an option" do
    hold_rowan
    visit registration_requests_path
    page.execute_script("document.querySelector('select[name=claim]').focus()")
    press "u"

    assert_equal "SELECT", page.evaluate_script("document.activeElement.tagName")
    sleep 0.5 # an undo would have left the page by then
    assert_current_path(/\A\/(requests)?(\?.*)?\z/)
    assert @rowan.reload.decision.state_held?
  end

  test "going back does not offer to undo what was sent since" do
    hold_rowan
    visit registration_requests_path
    assert_selector "#undo_tray", text: "Rejecting @#{@rowan.username}"
    # As if the time ran out while on the other page.
    page.execute_script("document.querySelector('[data-controller=undo]').dataset.undoDeadlineValue = Date.now() + 1500")
    page.execute_script("Turbo.visit('#{herds_path}')")
    assert_current_path herds_path
    @rowan.decision.update!(state: "succeeded")
    sleep 1.6

    page.go_back

    assert_current_path registration_requests_path
    assert_no_selector "#undo_tray [data-controller=undo]"
  end

  test "a half-written note is still there after going back" do
    visit registration_request_path(@rowan)
    find("textarea[name='note[body]']", match: :first).fill_in with: "half a note"
    page.execute_script("Turbo.visit('#{herds_path}')")
    assert_current_path herds_path

    page.go_back

    assert_selector "h1", text: @rowan.username
    assert_field "note[body]", with: "half a note", match: :first
  end

  private

  def hold_rowan
    Decision.create!(registration_request: @rowan, moderator: moderators(:avery), action: "reject", state: "held",
      due_at: Decision::UNDO_FOR.from_now)
  end

  def press(*keys) = page.driver.browser.action.send_keys(*keys).perform
end
