class RememberWhereAPersonCameFrom < ActiveRecord::Migration[8.1]
  def change
    # The outside organization somebody came in through may be gone (User#outside_source).
    add_column :users, :outside_origin, :string
    # Whoever sent an invitation can leave; the invitation stays.
    change_column_null :invitations, :invited_by_id, true
  end
end
