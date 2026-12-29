# A decision made in the web UI waits a moment before it goes to Mastodon, so
# that it can be undone: see RegistrationRequests::Hold.
class AddHeldStateToDecisions < ActiveRecord::Migration[8.1]
  def up
    add_column :decisions, :due_at, :datetime
    remove_check_constraint :decisions, name: "decisions_state_check"
    add_check_constraint :decisions, "state::text IN ('held','pending','succeeded','failed','conflict')",
      name: "decisions_state_check"
  end

  def down
    execute "DELETE FROM decisions WHERE state = 'held'"
    remove_check_constraint :decisions, name: "decisions_state_check"
    add_check_constraint :decisions, "state::text IN ('pending','succeeded','failed','conflict')",
      name: "decisions_state_check"
    remove_column :decisions, :due_at
  end
end
