# frozen_string_literal: true

require "rails_helper"

RSpec.describe Delivery do
  describe "associations" do
    it { is_expected.to belong_to(:webhook) }
    it { is_expected.to belong_to(:target).optional }
  end

  describe "enums" do
    it { is_expected.to define_enum_for(:status).with_values(pending: 0, success: 1, failed: 2, filtered: 3) }
    it do
      expect(subject).to define_enum_for(:retry_stage)
        .with_values(activejob_phase: 0, recurring_job_phase: 1)
    end
  end

  describe "scopes" do
    describe ".recent_24h" do
      let!(:recent_delivery) { create(:delivery, created_at: 1.hour.ago) }
      let!(:old_delivery) { create(:delivery, created_at: 2.days.ago) }

      it "returns only deliveries from the last 24 hours" do
        expect(described_class.recent_24h).to include(recent_delivery)
        expect(described_class.recent_24h).not_to include(old_delivery)
      end
    end

    describe ".ready_for_retry" do
      let!(:ready_delivery) do
        create(:delivery,
          status: :failed,
          retry_stage: :recurring_job_phase,
          next_retry_at: 1.hour.ago,
          attempts: 6)
      end

      let!(:not_ready_yet) do
        create(:delivery,
          status: :failed,
          retry_stage: :recurring_job_phase,
          next_retry_at: 1.hour.from_now,
          attempts: 6)
      end

      let!(:activejob_phase_delivery) do
        create(:delivery,
          status: :failed,
          retry_stage: :activejob_phase,
          next_retry_at: 1.hour.ago,
          attempts: 3)
      end

      let!(:exhausted_delivery) do
        create(:delivery,
          status: :failed,
          retry_stage: :recurring_job_phase,
          next_retry_at: 1.hour.ago,
          attempts: 10)
      end

      it "returns only failed deliveries in recurring_job_phase ready for retry" do
        results = described_class.ready_for_retry
        expect(results).to include(ready_delivery)
        expect(results).not_to include(not_ready_yet)
        expect(results).not_to include(activejob_phase_delivery)
        expect(results).not_to include(exhausted_delivery)
      end

      it "leaves out deliveries whose target was deleted" do
        ready_delivery.update_column(:target_id, nil)

        expect(described_class.ready_for_retry).not_to include(ready_delivery)
      end
    end
  end

  describe "#increment_attempts!" do
    let(:delivery) { create(:delivery, attempts: 0) }

    it "increments the attempts counter" do
      expect { delivery.increment_attempts! }.to change { delivery.reload.attempts }.from(0).to(1)
    end

    it "sets last_retry_at to current time" do
      before_time = Time.current
      delivery.increment_attempts!
      expect(delivery.reload.last_retry_at).to be >= before_time
      expect(delivery.reload.last_retry_at).to be_within(1.second).of(Time.current)
    end

    context "in the ActiveJob phase" do
      it "keeps no next retry time: the dispatch job stores the real wait after the attempt" do
        delivery.update!(next_retry_at: 1.hour.from_now)

        delivery.increment_attempts!

        expect(delivery.reload.next_retry_at).to be_nil
      end
    end

    context "in the recurring job phase" do
      let(:delivery) { create(:delivery, attempts: 5, retry_stage: :recurring_job_phase) }

      it "calculates and sets next_retry_at based on retry schedule" do
        before_time = Time.current
        delivery.increment_attempts!
        expected_time = before_time + described_class::RETRY_SCHEDULE[6]
        expect(delivery.reload.next_retry_at).to be_within(2.seconds).of(expected_time)
      end
    end
  end

  describe ".retryable" do
    it "returns failed deliveries that have attempts left" do
      retryable = create(:delivery, :retryable)
      create(:delivery, status: :failed, attempts: Delivery::MAX_TOTAL_ATTEMPTS)
      create(:delivery, :success)
      create(:delivery, :filtered)
      create(:delivery, status: :pending)

      expect(described_class.retryable).to contain_exactly(retryable)
    end

    it "leaves out deliveries whose target was deleted" do
      create(:delivery, :retryable).target.destroy!

      expect(described_class.retryable).to be_empty
    end

    it "leaves out deliveries whose target is inactive" do
      create(:delivery, :retryable, target: create(:target, :inactive))

      expect(described_class.retryable).to be_empty
    end
  end

  describe "#retry!" do
    include ActiveJob::TestHelper

    it "marks a retryable delivery pending and queues a dispatch" do
      delivery = create(:delivery, :retryable)

      expect { expect(delivery.retry!).to be true }.to have_enqueued_job(DispatchJob).with(delivery.id, delivery.target_id)
      expect(delivery).to be_pending
      expect(delivery).not_to be_changed
      expect(delivery.dispatch_job_id).to eq(enqueued_jobs.first["job_id"])
      expect(delivery.reload).to be_pending
    end

    it "keeps the attempt count (the dispatch job increments it)" do
      delivery = create(:delivery, :retryable, attempts: 3)

      delivery.retry!

      expect(delivery.reload.attempts).to eq(3)
    end

    it "refuses deliveries that are not retryable" do
      exhausted = create(:delivery, status: :failed, attempts: Delivery::MAX_TOTAL_ATTEMPTS)
      succeeded = create(:delivery, :success)

      expect { [ exhausted, succeeded ].each { |delivery| expect(delivery.retry!).to be false } }
        .not_to have_enqueued_job(DispatchJob)
      expect(exhausted.reload).to be_failed
    end

    it "refuses deliveries whose target is inactive" do
      delivery = create(:delivery, :retryable, target: create(:target, :inactive))

      expect { expect(delivery.retry!).to be false }.not_to have_enqueued_job(DispatchJob)
      expect(delivery.reload).to be_failed
    end

    it "refuses a delivery whose target was deactivated after its copy loaded it" do
      delivery = create(:delivery, :retryable)
      stale_copy = described_class.find(delivery.id)
      expect(stale_copy.target).to be_active
      delivery.target.update!(active: false)

      expect { expect(stale_copy.retry!).to be false }.not_to have_enqueued_job(DispatchJob)
      expect(delivery.reload).to be_failed
    end

    it "queues a delivery only once when retried concurrently from stale copies" do
      delivery = create(:delivery, :retryable)
      first_copy = described_class.find(delivery.id)
      second_copy = described_class.find(delivery.id)

      expect {
        expect(first_copy.retry!).to be true
        expect(second_copy.retry!).to be false
      }.to have_enqueued_job(DispatchJob).exactly(:once)
    end
  end

  describe "#retryable?" do
    context "when failed but its target was deleted" do
      let(:delivery) { build(:delivery, :retryable, target: nil) }

      it "returns false" do
        expect(delivery.retryable?).to be false
      end
    end

    context "when failed but its target is inactive" do
      let(:delivery) { build(:delivery, :retryable, target: build(:target, :inactive)) }

      it "returns false" do
        expect(delivery.retryable?).to be false
      end
    end

    context "when failed with fewer than 10 attempts" do
      let(:delivery) { build(:delivery, :retryable) }

      it "returns true" do
        expect(delivery.retryable?).to be true
      end
    end

    context "when failed with 10 or more attempts" do
      let(:delivery) { build(:delivery, status: :failed, attempts: 10) }

      it "returns false" do
        expect(delivery.retryable?).to be false
      end
    end

    context "when successful" do
      let(:delivery) { build(:delivery, :success) }

      it "returns false" do
        expect(delivery.retryable?).to be false
      end
    end

    context "when pending" do
      let(:delivery) { build(:delivery, status: :pending, attempts: 0) }

      it "returns false" do
        expect(delivery.retryable?).to be false
      end
    end
  end

  describe ".activejob_retry_wait" do
    it "returns the wait before each ActiveJob retry" do
      expect(described_class.activejob_retry_wait(1)).to eq(30.seconds)
      expect(described_class.activejob_retry_wait(2)).to eq(2.minutes)
      expect(described_class.activejob_retry_wait(3)).to eq(5.minutes)
      expect(described_class.activejob_retry_wait(4)).to eq(15.minutes)
    end
  end

  describe "#calculate_next_retry!" do
    let(:delivery) { build(:delivery, attempts: 2) }

    it "sets next_retry_at based on retry schedule" do
      before_time = Time.current
      delivery.calculate_next_retry!
      expected_time = before_time + described_class::RETRY_SCHEDULE[2]
      expect(delivery.next_retry_at).to be_within(2.seconds).of(expected_time)
    end

    context "when attempts reach the maximum" do
      let(:delivery) { build(:delivery, attempts: 10, next_retry_at: 1.hour.from_now) }

      it "clears next_retry_at" do
        delivery.calculate_next_retry!
        expect(delivery.next_retry_at).to be_nil
      end
    end

    context "when attempts exceed schedule length" do
      let(:delivery) { build(:delivery, attempts: 9) }

      it "uses last schedule value" do
        before_time = Time.current
        delivery.calculate_next_retry!
        expected_time = before_time + described_class::RETRY_SCHEDULE.last
        expect(delivery.next_retry_at).to be_within(2.seconds).of(expected_time)
      end
    end
  end

  describe "#ready_for_recurring_phase?" do
    context "when attempts >= 5 and in activejob_phase" do
      let(:delivery) { build(:delivery, attempts: 5, retry_stage: :activejob_phase) }

      it "returns true" do
        expect(delivery.ready_for_recurring_phase?).to be true
      end
    end

    context "when attempts < 5" do
      let(:delivery) { build(:delivery, attempts: 3, retry_stage: :activejob_phase) }

      it "returns false" do
        expect(delivery.ready_for_recurring_phase?).to be false
      end
    end

    context "when already in recurring_job_phase" do
      let(:delivery) { build(:delivery, attempts: 6, retry_stage: :recurring_job_phase) }

      it "returns false" do
        expect(delivery.ready_for_recurring_phase?).to be false
      end
    end
  end

  describe "#transition_to_recurring_phase!" do
    let(:delivery) { create(:delivery, attempts: 5, retry_stage: :activejob_phase, status: :failed) }

    it "changes retry_stage to recurring_job_phase" do
      expect { delivery.transition_to_recurring_phase! }
        .to change { delivery.reload.retry_stage }
        .from("activejob_phase").to("recurring_job_phase")
    end

    it "calculates next_retry_at" do
      before_time = Time.current
      delivery.transition_to_recurring_phase!
      expected_time = before_time + described_class::RETRY_SCHEDULE[5]
      expect(delivery.reload.next_retry_at).to be_within(2.seconds).of(expected_time)
    end

    context "when not ready for transition" do
      let(:delivery) { create(:delivery, attempts: 3, retry_stage: :activejob_phase) }

      it "returns false and does not change retry_stage" do
        expect(delivery.transition_to_recurring_phase!).to be false
        expect(delivery.reload.retry_stage).to eq("activejob_phase")
      end
    end
  end

  describe "#reset_for_retry!" do
    let(:delivery) do
      create(:delivery, status: :failed, retry_stage: :recurring_job_phase, next_retry_at: 1.hour.ago, attempts: 6)
    end

    it "resets status to pending and frees the delivery from an earlier manual retry's job" do
      delivery.update!(dispatch_job_id: "old-job-id")

      expect(delivery.reset_for_retry!).to be true
      expect(delivery.reload).to have_attributes(status: "pending", dispatch_job_id: nil)
    end

    it "returns false and keeps the schedule when a manual retry failed and set the next wait" do
      Delivery.find(delivery.id).update!(attempts: 7, next_retry_at: 4.hours.from_now, dispatch_job_id: "manual-job-id")

      expect(delivery.reset_for_retry!).to be false
      expect(delivery.reload).to have_attributes(status: "failed", dispatch_job_id: "manual-job-id")
    end

    it "returns false and leaves the row alone when a manual retry already ended the delivery" do
      delivery.update!(status: :success)

      expect(delivery.reset_for_retry!).to be false
      expect(delivery.reload.status).to eq("success")
    end
  end

  describe "constants" do
    it "defines RETRY_SCHEDULE with 10 delays" do
      expect(described_class::RETRY_SCHEDULE.length).to eq(10)
    end

    it "defines MAX_TOTAL_ATTEMPTS as 10" do
      expect(described_class::MAX_TOTAL_ATTEMPTS).to eq(10)
    end

    it "defines ACTIVEJOB_MAX_ATTEMPTS as 5" do
      expect(described_class::ACTIVEJOB_MAX_ATTEMPTS).to eq(5)
    end

    it "has retry schedule progressing from 30 seconds to 24 hours" do
      expect(described_class::RETRY_SCHEDULE.first).to eq(30.seconds)
      expect(described_class::RETRY_SCHEDULE.last).to eq(24.hours)
    end
  end
end
