# frozen_string_literal: true

require "rails_helper"

RSpec.describe DispatchJob do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:target) { create(:target) }
  let(:delivery) { create(:delivery, target: target) }

  # Runs the jobs that are due now and leaves the scheduled ones.
  def run_due
    perform_enqueued_jobs(at: Time.current)
  end

  before { freeze_time }

  describe "a manual retry while an automatic retry waits" do
    before do
      stub_request(:post, target.url).to_return(status: 503)
      described_class.perform_later(delivery.id, target.id)
      run_due
      travel 10.seconds
      delivery.reload.retry!
    end

    it "sends once when the automatic retry comes due during the manual attempt" do
      sent = 0
      older = enqueued_jobs.find { |job| job["executions"] == 1 }
      stub_request(:post, target.url).to_return do
        sent += 1
        ActiveJob::Base.execute(older.except(:job, :args, :queue, :at, :priority)) if sent == 1
        { status: 200 }
      end

      run_due

      expect(sent).to eq(1)
      expect(delivery.reload).to have_attributes(status: "success", attempts: 2)
    end

    it "continues with one retry chain when the manual attempt fails" do
      run_due
      travel 21.seconds
      run_due
      expect(delivery.reload.attempts).to eq(2)

      travel 10.seconds
      run_due
      expect(delivery.reload.attempts).to eq(3)
      expect(enqueued_jobs.size).to eq(1)
    end

    it "does not send after re-activation when the manual attempt found the target inactive" do
      target.update!(active: false)
      run_due
      target.update!(active: true)
      travel 1.hour
      run_due

      expect(WebMock).to have_requested(:post, target.url).once
      expect(delivery.reload).to have_attributes(status: "failed", error_message: "Target was inactive")
    end

    it "still lets the recurring job send after the manual retry's chain ends" do
      5.times do
        begin
          run_due
        rescue DispatchJob::ServerError
          nil
        end
        travel 16.minutes
      end
      expect(delivery.reload).to have_attributes(attempts: 6, retry_stage: "recurring_job_phase")

      travel 3.hours
      RetryFailedDeliveriesJob.perform_now
      run_due
      expect(delivery.reload.attempts).to eq(7)
    end
  end

  describe "a manual retry the queue does not take" do
    before do
      stub_request(:post, target.url).to_return(status: 503)
      described_class.perform_later(delivery.id, target.id)
      run_due
      travel 10.seconds
      delivery.reload
    end

    it "leaves the waiting automatic retry in charge when enqueuing raises" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue)
        .once.and_raise(ActiveRecord::StatementTimeout, "lock wait timeout")

      expect { delivery.retry! }.to raise_error(ActiveRecord::StatementTimeout)
      expect(delivery.reload).to have_attributes(status: "pending", dispatch_job_id: nil)

      travel 21.seconds
      run_due
      expect(delivery.reload.attempts).to eq(2)
    end

    it "leaves the waiting automatic retry in charge when the queue refuses the job" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue)
        .once.and_raise(ActiveJob::EnqueueError, "queue down")

      expect(delivery.retry!).to be false
      expect(delivery.reload).to have_attributes(status: "pending", dispatch_job_id: nil)

      travel 21.seconds
      run_due
      expect(delivery.reload.attempts).to eq(2)
    end
  end
end
