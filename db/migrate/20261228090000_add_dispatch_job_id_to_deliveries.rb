# Stores which job a manual retry handed the delivery to, so a job still waiting from before the retry can stop.
class AddDispatchJobIdToDeliveries < ActiveRecord::Migration[8.1]
  def change
    add_column :deliveries, :dispatch_job_id, :string
  end
end
