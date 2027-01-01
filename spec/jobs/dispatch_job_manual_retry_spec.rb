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

    it "puts the delivery back for the waiting automatic retry when enqueuing raises" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue)
        .once.and_raise(ActiveRecord::StatementTimeout, "lock wait timeout")

      expect { delivery.retry! }.to raise_error(ActiveRecord::StatementTimeout)
      expect(delivery).to have_attributes(status: "failed", dispatch_job_id: nil)
      expect(delivery).not_to be_changed
      expect(delivery.reload).to have_attributes(status: "failed", dispatch_job_id: nil)

      travel 21.seconds
      run_due
      expect(delivery.reload.attempts).to eq(2)
    end

    it "puts the delivery back for the waiting automatic retry when the queue refuses the job" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue)
        .once.and_raise(ActiveJob::EnqueueError, "queue down")

      expect(delivery.retry!).to be false
      expect(delivery).to have_attributes(status: "failed", dispatch_job_id: nil)
      expect(delivery).not_to be_changed
      expect(delivery.reload).to have_attributes(status: "failed", dispatch_job_id: nil)

      travel 21.seconds
      run_due
      expect(delivery.reload.attempts).to eq(2)
    end

    it "leaves the delivery retryable when the automatic retry came due while the queue refused the job" do
      older = enqueued_jobs.find { |job| job["executions"] == 1 }
      refused = false
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).and_wrap_original do |original, *args|
        unless refused
          refused = true
          ActiveJob::Base.execute(older.except(:job, :args, :queue, :at, :priority))
          raise ActiveJob::EnqueueError, "queue down"
        end
        original.call(*args)
      end

      expect(delivery.retry!).to be false
      expect(delivery.reload).to have_attributes(status: "failed", attempts: 1, dispatch_job_id: nil)

      expect(delivery.reload.retry!).to be true
      run_due
      expect(delivery.reload.attempts).to eq(2)
    end

    it "keeps the earlier manual retry in charge when a second manual retry is refused" do
      delivery.retry!
      run_due
      expect(delivery.reload.attempts).to eq(2)
      first_job_id = enqueued_jobs.max_by { |job| job["scheduled_at"] }["job_id"]

      travel 5.seconds
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue)
        .once.and_raise(ActiveRecord::StatementTimeout, "lock wait timeout")
      expect { delivery.reload.retry! }.to raise_error(ActiveRecord::StatementTimeout)
      expect(delivery.reload.dispatch_job_id).to eq(first_job_id)

      travel 31.seconds
      run_due
      expect(delivery.reload.attempts).to eq(3)
      expect(WebMock).to have_requested(:post, target.url).times(3)
    end

    it "leaves the row alone when the job got through although the queue reported an error" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).once do
        Delivery.find(delivery.id).update!(status: :success)
        raise ActiveJob::EnqueueError, "queue down"
      end

      expect(delivery.retry!).to be false
      expect(delivery.reload.status).to eq("success")
    end

    it "leaves the row to a newer manual retry although the queue reported an error" do
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).once do
        Delivery.find(delivery.id).update!(status: :pending, dispatch_job_id: "newer-job-id")
        raise ActiveJob::EnqueueError, "queue down"
      end

      expect(delivery.retry!).to be false
      expect(delivery.reload).to have_attributes(status: "pending", dispatch_job_id: "newer-job-id")
    end
  end

  describe "a manual retry the queue does not take in the recurring phase" do
    let(:delivery) do
      create(:delivery, target: target, status: :failed, attempts: 6, retry_stage: :recurring_job_phase,
        next_retry_at: 1.hour.ago)
    end

    it "leaves the delivery to the recurring job when the queue refuses the manual job" do
      stub_request(:post, target.url).to_return(status: 503)
      refused = false
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).and_wrap_original do |original, *args|
        unless refused
          refused = true
          raise ActiveRecord::StatementTimeout, "lock wait timeout"
        end
        original.call(*args)
      end

      expect { delivery.retry! }.to raise_error(ActiveRecord::StatementTimeout)
      expect(delivery.reload).to have_attributes(status: "failed", dispatch_job_id: nil)

      expect { RetryFailedDeliveriesJob.perform_now }.to have_enqueued_job(DispatchJob).with(delivery.id, target.id)
    end
  end
end
