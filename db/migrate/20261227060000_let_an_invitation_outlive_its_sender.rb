class LetAnInvitationOutliveItsSender < ActiveRecord::Migration[8.1]
  def change
    change_column_null :invitations, :invited_by_id, true
  end
end
