require "test_helper"
require "rake"

class DevRegistrationsTaskTest < ActiveSupport::TestCase
  setup { Rails.application.load_tasks if Rake::Task.tasks.empty? }

  def run_task(*args)
    task = Rake::Task["waterhole:dev:registrations"]
    task.reenable
    capture_io { task.invoke(*args) }.join
  rescue SystemExit => e
    e.message
  end

  test "creates requests the way the sync does" do
    instance = instances(:alpha)

    assert_difference -> { instance.registration_requests.count }, 5 do
      run_task("alpha.example", "5")
    end

    created = instance.registration_requests.order(:id).last(5)
    assert created.all?(&:awaiting_review?)
    # Enriched and flagged, which a row made by hand would not be.
    assert created.all?(&:ip_enriched_at)
    assert created.any? { it.flags.any? }
  end

  test "makes new people each time" do
    run_task("alpha.example", "5")
    run_task("alpha.example", "5")

    usernames = instances(:alpha).registration_requests.order(:id).last(10).map(&:username)
    assert_equal 10, usernames.uniq.size
  end

  test "refuses an unknown instance" do
    assert_match(/No instance nowhere.example/, run_task("nowhere.example"))
  end
end
