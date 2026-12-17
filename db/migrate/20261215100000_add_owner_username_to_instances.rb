class AddOwnerUsernameToInstances < ActiveRecord::Migration[8.1]
  def change
    # Read from the DNS record on every check; see Instances::ApplyVerification.
    add_column :instances, :owner_username, :string
  end
end
