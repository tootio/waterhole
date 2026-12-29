require "application_system_test_case"

# On a phone the queue's filters are behind a button (filters_controller.js).
class MobileFiltersTest < ApplicationSystemTestCase
  setup do
    # Chrome doesn't make its window as narrow as a phone.
    emulate_width 375
    sign_in_as moderators(:avery)
  end

  teardown { page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride") }

  test "a phone shows the search, and the rest behind a button" do
    visit registration_requests_path
    assert_field "Search"
    assert_no_select "Claim"

    width = find_field("Search").native.size.width
    click_on "Filters"
    assert_select "Claim"
    assert_selector "button[aria-expanded=true]", text: "Filters"
    assert_equal width, find_field("Search").native.size.width, "the open filters squeeze the search"

    click_on "Filters"
    assert_no_select "Claim"
  end

  test "the button counts the filters that are set, also those from the link" do
    visit registration_requests_path(claim: "mine", sort: "oldest")
    assert_button "Filters (1)", exact: true

    click_on "Filters (1)"
    select "Critical and above", from: "Severity"
    assert_button "Filters (2)", exact: true
    assert_current_path(/severity=critical/)

    select "Anyone", from: "Claim"
    select "Any", from: "Severity"
    assert_button "Filters", exact: true
  end

  # Every claim and decision of a colleague refreshes the page.
  test "a refresh leaves the filters open" do
    visit registration_requests_path
    click_on "Filters"
    page.execute_script("document.addEventListener('turbo:render', e => { document.documentElement.dataset.renderMethod = e.detail.renderMethod })")
    page.execute_script("Turbo.session.refresh(location.href)")

    assert_selector "html[data-render-method=morph]", visible: :all
    assert_select "Claim"
    assert_selector "button[aria-expanded=true]", text: "Filters"
  end

  test "a wide screen shows them all, without the button" do
    emulate_width 1200
    visit registration_requests_path

    assert_select "Claim"
    assert_no_button "Filters"
  end

  private

  def emulate_width(width)
    page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride",
      width:, height: 812, deviceScaleFactor: 1, mobile: false)
  end
end
