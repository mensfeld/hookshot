# frozen_string_literal: true

require "rails_helper"

RSpec.describe DispatchJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:webhook) { create(:webhook, payload: '{"test": true}') }
  let(:target) { create(:target, url: "https://api.example.com/webhook") }
  let(:delivery) { create(:delivery, webhook: webhook, target: target, status: :pending) }

  describe "job configuration" do
    it "has correct queue configuration" do
      expect(described_class.new.queue_name).to eq("default")
    end

    it "shares a concurrency key between deliveries to the same target" do
      other_delivery = create(:delivery, target: target)

      expect(described_class.new(other_delivery.id, target.id).concurrency_key)
        .to eq(described_class.new(delivery.id, target.id).concurrency_key)
    end

    it "uses another concurrency key for another target" do
      other_delivery = create(:delivery, webhook: webhook)

      expect(described_class.new(other_delivery.id, other_delivery.target_id).concurrency_key)
        .not_to eq(described_class.new(delivery.id, target.id).concurrency_key)
    end

    it "limits the deliveries per target to TARGET_CONCURRENCY" do
      # The limit is read once, when the class loads, so this needs a new process
      limit = IO.popen({ "TARGET_CONCURRENCY" => "7" },
        [ Rails.root.join("bin/rails").to_s, "runner", "print DispatchJob.concurrency_limit" ], &:read)

      expect(limit).to eq("7")
    end

    it "holds a slot longer than the longest request to a target" do
      slowest_target = build(:target, timeout: 300)

      expect(slowest_target).to be_valid
      expect(described_class.concurrency_duration).to be > slowest_target.timeout
    end
  end

  describe "a job queued without a target ID" do
    before { stub_request(:post, target.url).to_return(status: 200) }

    it "has a concurrency key and delivers" do
      expect(described_class.new(delivery.id).concurrency_key).to be_present

      described_class.perform_now(delivery.id)

      expect(delivery.reload).to be_success
    end
  end

  describe "a retry after a server error" do
    before { stub_request(:post, target.url).to_return(status: 500) }

    it "keeps the target ID, and with it the concurrency key" do
      expect { described_class.perform_now(delivery.id, target.id) }
        .to have_enqueued_job(described_class).with(delivery.id, target.id)
    end
  end

  describe "#perform" do
    context "with successful delivery" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 200, body: '{"status": "ok"}')
      end

      it "updates delivery to success" do
        described_class.perform_now(delivery.id)

        delivery.reload
        expect(delivery.status).to eq("success")
        expect(delivery.status_code).to eq(200)
        expect(delivery.dispatched_at).to be_present
      end

      it "increments attempts" do
        expect {
          described_class.perform_now(delivery.id)
        }.to change { delivery.reload.attempts }.by(1)
      end

      it "includes custom headers from target" do
        target.update!(custom_headers: { "Authorization" => "Bearer token" })

        stub_request(:post, target.url)
          .with(headers: { "Authorization" => "Bearer token" })
          .to_return(status: 200, body: "ok")

        described_class.perform_now(delivery.id)

        expect(a_request(:post, target.url)
          .with(headers: { "Authorization" => "Bearer token" })).to have_been_made
      end

      it "includes Hookshot headers" do
        stub_request(:post, target.url)
          .with(headers: {
            "X-Hookshot-Webhook-Id" => webhook.id.to_s,
            "X-Hookshot-Delivery-Id" => delivery.id.to_s
          })
          .to_return(status: 200, body: "ok")

        described_class.perform_now(delivery.id)

        expect(a_request(:post, target.url)
          .with(headers: { "X-Hookshot-Webhook-Id" => webhook.id.to_s })).to have_been_made
      end

      it "includes X-Hookshot-Attempt header with current attempt number" do
        delivery.update!(attempts: 2)

        stub_request(:post, target.url)
          .with(headers: { "X-Hookshot-Attempt" => "3" })
          .to_return(status: 200, body: "ok")

        described_class.perform_now(delivery.id)

        expect(a_request(:post, target.url)
          .with(headers: { "X-Hookshot-Attempt" => "3" })).to have_been_made
      end

      it "clears the next retry time" do
        delivery.update!(next_retry_at: 1.hour.from_now)

        described_class.perform_now(delivery.id)

        expect(delivery.reload.next_retry_at).to be_nil
      end
    end

    context "with server error (5xx)" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 500, body: "Internal Server Error")
      end

      it "updates delivery to failed" do
        # ServerError is raised for retry mechanism but caught by perform_now
        described_class.perform_now(delivery.id) rescue DispatchJob::ServerError

        delivery.reload
        expect(delivery.status).to eq("failed")
        expect(delivery.status_code).to eq(500)
      end
    end

    context "with client error (4xx)" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 400, body: "Bad Request")
      end

      it "updates delivery to failed and discards job" do
        # ClientError should be discarded, so no exception raised
        described_class.perform_now(delivery.id)

        delivery.reload
        expect(delivery.status).to eq("failed")
        expect(delivery.status_code).to eq(400)
      end
    end

    context "with already completed delivery" do
      let(:delivery) { create(:delivery, :success, webhook: webhook, target: target) }

      it "returns early without making request" do
        stub_request(:post, target.url)

        described_class.perform_now(delivery.id)

        expect(a_request(:post, target.url)).not_to have_been_made
      end
    end

    context "with filtered delivery" do
      let(:delivery) { create(:delivery, :filtered, webhook: webhook, target: target) }

      it "returns early without making request" do
        stub_request(:post, target.url)

        described_class.perform_now(delivery.id)

        expect(a_request(:post, target.url)).not_to have_been_made
      end
    end

    context "when the target was deleted after the job was queued" do
      before do
        delivery
        target.destroy!
      end

      it "marks the delivery failed without making a request or retrying" do
        stub_request(:post, target.url)

        expect { described_class.perform_now(delivery.id) }.not_to have_enqueued_job(described_class)

        expect(a_request(:post, target.url)).not_to have_been_made
        expect(delivery.reload).to have_attributes(status: "failed", error_message: "Target was deleted", next_retry_at: nil)
      end
    end

    context "when the target was deactivated after the job was queued" do
      let(:delivery) do
        create(:delivery, webhook: webhook, target: target, status: :failed, attempts: 2, next_retry_at: 1.hour.from_now)
      end

      before { target.update!(active: false) }

      it "marks the delivery failed without making a request, using an attempt or scheduling a retry" do
        stub_request(:post, target.url)

        expect { described_class.perform_now(delivery.id, target.id) }.not_to have_enqueued_job(described_class)

        expect(WebMock).not_to have_requested(:post, target.url)
        expect(delivery.reload).to have_attributes(
          status: "failed", error_message: "Target was inactive", next_retry_at: nil, attempts: 2
        )
      end
    end

    context "with non-existent delivery" do
      it "handles gracefully due to discard_on" do
        # discard_on ActiveRecord::RecordNotFound means no error is raised
        expect {
          described_class.perform_now(-1)
        }.not_to raise_error
      end
    end
  end

  describe "retry configuration" do
    it "retries up to ACTIVEJOB_MAX_ATTEMPTS times" do
      # The retry_on configuration should match Delivery::ACTIVEJOB_MAX_ATTEMPTS
      expect(Delivery::ACTIVEJOB_MAX_ATTEMPTS).to eq(5)
    end
  end

  describe "transition to recurring job phase" do
    let(:delivery) { create(:delivery, webhook: webhook, target: target, attempts: 5, retry_stage: :activejob_phase, status: :failed) }

    it "transitions when delivery is ready for recurring phase" do
      expect(delivery.ready_for_recurring_phase?).to be true

      delivery.transition_to_recurring_phase!

      delivery.reload
      expect(delivery.retry_stage).to eq("recurring_job_phase")
      expect(delivery.next_retry_at).to be_present
    end

    context "before 5th attempt" do
      let(:delivery) { create(:delivery, webhook: webhook, target: target, attempts: 2, retry_stage: :activejob_phase, status: :pending) }

      it "is not ready for transition" do
        expect(delivery.ready_for_recurring_phase?).to be false
      end
    end
  end

  describe "running enqueued jobs as a worker" do
    include ActiveJob::TestHelper

    context "when the target keeps answering with a server error" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 503, body: "Service Unavailable")
      end

      it "stores the real wait of each ActiveJob retry, matching the rescheduled job" do
        # a second delivery in the table, in another phase: the stage read must use this delivery's own row
        create(:delivery, webhook: webhook, retry_stage: :recurring_job_phase)
        described_class.perform_later(delivery.id)

        [ 30, 120, 300, 900 ].each do |wait|
          perform_enqueued_jobs(at: Time.current)

          delivery.reload
          expect(delivery.next_retry_at.to_f).to be_within(1).of((Time.current + wait).to_f)
          expect(delivery.next_retry_at.to_f).to be_within(1).of(enqueued_jobs.last[:at])

          travel(wait + 1)
        end
      end

      it "counts the wait from the failure, not from the start of the attempt" do
        stub_request(:post, target.url).to_return do
          travel 20.seconds
          { status: 503 }
        end

        described_class.perform_later(delivery.id)
        perform_enqueued_jobs(at: Time.current)

        expect(delivery.reload.next_retry_at.to_f).to be_within(1).of(enqueued_jobs.last[:at])
      end

      it "stores the ActiveJob wait after a manual retry of an earlier attempt" do
        delivery.update!(status: :failed, attempts: 3)
        delivery.retry!

        perform_enqueued_jobs(at: Time.current)

        expect(delivery.reload.next_retry_at).to be_within(1.second).of(Time.current + 30.seconds)
      end

      it "leaves the delivery to ActiveJob while its retry is still queued" do
        described_class.perform_later(delivery.id)
        perform_enqueued_jobs(at: Time.current)

        travel 30.minutes
        expect { RetryFailedDeliveriesJob.perform_now }.not_to change { enqueued_jobs.size }
      end

      it "stores no retry time when the last execution ends with fewer counted attempts" do
        # An execution that fails before the attempt is counted adds an execution without an attempt. The fifth
        # execution then ends with four attempts: ActiveJob has no retry left, so no retry time may be stored.
        finds = 0
        allow(Delivery).to receive(:find).and_wrap_original do |original, *args|
          finds += 1
          raise ActiveRecord::StatementTimeout, "lock wait timeout" if finds == 1

          original.call(*args)
        end

        described_class.perform_later(delivery.id)
        begin
          perform_enqueued_jobs while enqueued_jobs.any?
        rescue DispatchJob::ServerError
          nil
        end

        expect(Delivery.find_by(id: delivery.id).next_retry_at).to be_nil
      end

      it "keeps the recurring wait when a manual retry ends after the last ActiveJob attempt" do
        # Job A runs the last ActiveJob attempt while a manual retry (job B) is in flight: A's request finishes
        # first and moves the row to the recurring job phase, then B's own attempt ends. B must not replace the
        # recurring wait with its ActiveJob wait, or the recurring job and ActiveJob both queue a send.
        # Both jobs were queued before the upgrade that added dispatch_job_id, so neither stops for the other.
        last_attempt = described_class.new(delivery.id, target.id)
        last_attempt.executions = Delivery::ACTIVEJOB_MAX_ATTEMPTS - 1
        last_attempt.exception_executions = { "[StandardError]" => Delivery::ACTIVEJOB_MAX_ATTEMPTS - 1 }
        run_last_attempt = false
        stub_request(:post, target.url).to_return do
          if run_last_attempt
            run_last_attempt = false
            begin
              last_attempt.perform_now
            rescue DispatchJob::ServerError
              nil
            end
          end
          { status: 503 }
        end
        delivery.update!(status: :pending, attempts: Delivery::ACTIVEJOB_MAX_ATTEMPTS - 1)
        described_class.perform_later(delivery.id, target.id)

        run_last_attempt = true
        perform_enqueued_jobs(at: Time.current)

        expect(delivery.reload).to have_attributes(
          retry_stage: "recurring_job_phase",
          next_retry_at: be_within(1.second).of(Time.current + 2.hours)
        )
        travel(31.seconds)
        expect { RetryFailedDeliveriesJob.perform_now }.not_to have_enqueued_job(described_class)
      end

      it "moves the delivery to the recurring job phase after the last attempt" do
        described_class.perform_later(delivery.id)

        expect {
          perform_enqueued_jobs while enqueued_jobs.any?
        }.to raise_error(DispatchJob::ServerError)

        delivery.reload
        expect(delivery.attempts).to eq(Delivery::ACTIVEJOB_MAX_ATTEMPTS)
        expect(delivery.retry_stage).to eq("recurring_job_phase")
        expect(delivery.next_retry_at).to be_within(1.second).of(Time.current + 1.hour)
        expect(a_request(:post, target.url)).to have_been_made.times(Delivery::ACTIVEJOB_MAX_ATTEMPTS)
      end
    end

    context "when the target answers with a redirect" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 302, headers: { "Location" => "https://new.example.com/hook" })
      end

      it "stores the redirect message and retries without following the redirect" do
        described_class.perform_later(delivery.id)
        expect { perform_enqueued_jobs(at: Time.current) }
          .to have_enqueued_job(described_class).once

        expect(delivery.reload).to have_attributes(
          status: "failed",
          status_code: 302,
          error_message: "redirect (3xx) not followed: 302 https://new.example.com/hook",
          next_retry_at: be_within(1.second).of(Time.current + 30.seconds)
        )
        expect(WebMock).not_to have_requested(:post, "https://new.example.com/hook")
      end
    end

    context "when the delivery is deleted during the last ActiveJob attempt" do
      before do
        requests = 0
        stub_request(:post, target.url).to_return do
          requests += 1
          if requests == Delivery::ACTIVEJOB_MAX_ATTEMPTS
            delivery.destroy!
            webhook.destroy!
          end
          { status: 503 }
        end
      end

      it "ends quietly with no delivery row and no enqueued job" do
        described_class.perform_later(delivery.id)

        expect {
          perform_enqueued_jobs while enqueued_jobs.any?
        }.not_to raise_error

        expect(enqueued_jobs).to be_empty
        expect(Delivery.find_by(id: delivery.id)).to be_nil
      end
    end

    context "when a delivery in the recurring job phase keeps getting a server error" do
      let(:delivery) do
        create(:delivery, webhook: webhook, target: target, status: :failed, attempts: 5, retry_stage: :activejob_phase)
      end

      before do
        stub_request(:post, target.url)
          .to_return(status: 503, body: "Service Unavailable")

        delivery.transition_to_recurring_phase!
      end

      it "reads the delivery once, because a recurring job phase copy needs no second look" do
        # The job reads the retry stage from the database only for a copy loaded in the ActiveJob phase; a row
        # never moves back, so a copy loaded in the recurring job phase is already past that question.
        reads = []
        handler = proc do |_name, _started, _finished, _unique_id, payload|
          reads << payload[:sql] if payload[:sql].start_with?('SELECT "deliveries"')
        end

        ActiveSupport::Notifications.subscribed(handler, "sql.active_record") do
          described_class.perform_now(delivery.id)
        end

        expect(reads.size).to eq(1)
      end

      def run_due_retry
        travel_to(delivery.reload.next_retry_at, with_usec: true)
        RetryFailedDeliveriesJob.perform_now
        perform_enqueued_jobs while enqueued_jobs.any?
      end

      it "makes one request per due retry, 1h, 2h, 4h, 8h and 24h apart" do
        previous_attempt_at = Time.current

        [ 1.hour, 2.hours, 4.hours, 8.hours, 24.hours ].each.with_index(6) do |delay, attempt|
          RetryFailedDeliveriesJob.perform_now
          expect(enqueued_jobs).to be_empty

          run_due_retry

          delivery.reload
          expect(delivery.attempts).to eq(attempt)
          expect(delivery.status).to eq("failed")
          expect(delivery.last_retry_at - previous_attempt_at).to be_within(1.second).of(delay)
          expect(a_request(:post, target.url)).to have_been_made.times(attempt - Delivery::ACTIVEJOB_MAX_ATTEMPTS)

          previous_attempt_at = delivery.last_retry_at
        end
      end

      it "gives up after attempt 10" do
        5.times { run_due_retry }

        travel 2.days
        RetryFailedDeliveriesJob.perform_now

        delivery.reload
        expect(enqueued_jobs).to be_empty
        expect(delivery.attempts).to eq(Delivery::MAX_TOTAL_ATTEMPTS)
        expect(delivery.status).to eq("failed")
        expect(delivery.next_retry_at).to be_nil
        expect(delivery).not_to be_retryable
        expect(Delivery.ready_for_retry).not_to include(delivery)
        expect(a_request(:post, target.url)).to have_been_made.times(5)
      end

      it "stops retrying after a success" do
        run_due_retry

        stub_request(:post, target.url)
          .to_return(status: 200, body: "ok")
        run_due_retry

        travel 2.days
        RetryFailedDeliveriesJob.perform_now

        delivery.reload
        expect(enqueued_jobs).to be_empty
        expect(delivery.status).to eq("success")
        expect(delivery.attempts).to eq(7)
        expect(delivery.next_retry_at).to be_nil
        expect(a_request(:post, target.url)).to have_been_made.twice
      end
    end

    context "when the target answers with a client error" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 404, body: "Not Found")
      end

      it "makes one request and does not retry" do
        described_class.perform_later(delivery.id)
        perform_enqueued_jobs while enqueued_jobs.any?

        expect(a_request(:post, target.url)).to have_been_made.once
        expect(enqueued_jobs).to be_empty
        expect(delivery.reload.attempts).to eq(1)
        expect(delivery.next_retry_at).to be_nil
      end
    end

    context "when a delivery in the recurring job phase times out" do
      let(:delivery) do
        create(:delivery, webhook: webhook, target: target, status: :failed, attempts: 5, retry_stage: :activejob_phase)
      end

      before do
        stub_request(:post, target.url).to_timeout

        delivery.transition_to_recurring_phase!
      end

      it "keeps the delivery on the schedule" do
        2.times do
          travel_to(delivery.reload.next_retry_at, with_usec: true)
          RetryFailedDeliveriesJob.perform_now
          perform_enqueued_jobs while enqueued_jobs.any?
        end

        delivery.reload
        expect(a_request(:post, target.url)).to have_been_made.twice
        expect(delivery.attempts).to eq(7)
        expect(delivery.status_code).to be_nil
        expect(delivery.next_retry_at).to be_present
        expect(Delivery.ready_for_retry).not_to include(delivery)
      end
    end

    context "when a delivery in the recurring job phase gets a client error" do
      let(:delivery) do
        create(:delivery, webhook: webhook, target: target, status: :failed, attempts: 5, retry_stage: :activejob_phase)
      end

      before do
        stub_request(:post, target.url)
          .to_return(status: 404, body: "Not Found")

        delivery.transition_to_recurring_phase!
      end

      it "makes one request and is not retried by later due runs" do
        travel_to(delivery.reload.next_retry_at, with_usec: true)
        RetryFailedDeliveriesJob.perform_now
        perform_enqueued_jobs while enqueued_jobs.any?

        [ 2.hours, 4.hours, 8.hours, 24.hours, 2.days ].each do |delay|
          travel delay
          RetryFailedDeliveriesJob.perform_now
          expect(enqueued_jobs).to be_empty
        end

        delivery.reload
        expect(a_request(:post, target.url)).to have_been_made.once
        expect(delivery.attempts).to eq(6)
        expect(delivery.status).to eq("failed")
        expect(delivery.status_code).to eq(404)
        expect(delivery.next_retry_at).to be_nil
        expect(Delivery.ready_for_retry).not_to include(delivery)
      end
    end

    context "when the target is deactivated while an ActiveJob retry is scheduled" do
      before do
        stub_request(:post, target.url)
          .to_return(status: 503, body: "Service Unavailable")
      end

      it "marks the delivery failed when the retry runs and stops retrying" do
        described_class.perform_now(delivery.id, target.id)
        target.update!(active: false)

        perform_enqueued_jobs while enqueued_jobs.any?

        expect(enqueued_jobs).to be_empty
        expect(WebMock).to have_requested(:post, target.url).once
        expect(delivery.reload).to have_attributes(
          status: "failed", attempts: 1, error_message: "Target was inactive", next_retry_at: nil
        )
      end
    end

    context "when the target is deactivated while a recurring retry is scheduled" do
      let(:delivery) do
        create(:delivery, webhook: webhook, target: target, status: :failed, attempts: 6,
          retry_stage: :recurring_job_phase, next_retry_at: 1.hour.ago)
      end

      before do
        delivery
        stub_request(:post, target.url)
          .to_return(status: 200, body: "ok")
      end

      it "marks the delivery failed when the retry runs and does not resend it after re-activation" do
        target.update!(active: false)

        RetryFailedDeliveriesJob.perform_now
        perform_enqueued_jobs while enqueued_jobs.any?

        expect(WebMock).not_to have_requested(:post, target.url)
        expect(delivery.reload).to have_attributes(
          status: "failed", attempts: 6, error_message: "Target was inactive", next_retry_at: nil
        )

        target.update!(active: true)
        travel 2.days
        RetryFailedDeliveriesJob.perform_now

        expect(enqueued_jobs).to be_empty
        expect(WebMock).not_to have_requested(:post, target.url)
      end

      it "sends it when the target is active again before the retry is due" do
        target.update!(active: false)
        target.update!(active: true)

        RetryFailedDeliveriesJob.perform_now
        perform_enqueued_jobs while enqueued_jobs.any?

        expect(WebMock).to have_requested(:post, target.url).once
        expect(delivery.reload).to have_attributes(status: "success", attempts: 7)
      end

      it "can be retried manually once the target is active again" do
        target.update!(active: false)
        RetryFailedDeliveriesJob.perform_now
        perform_enqueued_jobs while enqueued_jobs.any?

        target.update!(active: true)

        expect { delivery.retry! }.to have_enqueued_job(DispatchJob).with(delivery.id, target.id)
        perform_enqueued_jobs while enqueued_jobs.any?

        expect(WebMock).to have_requested(:post, target.url).once
        expect(delivery.reload).to have_attributes(status: "success", attempts: 7)
      end
    end

    context "when the delivery does not exist" do
      it "does not retry" do
        described_class.perform_later(-1)

        expect {
          perform_enqueued_jobs while enqueued_jobs.any?
        }.not_to raise_error

        expect(performed_jobs.size).to eq(1)
        expect(enqueued_jobs).to be_empty
      end
    end
  end

  describe "logging" do
    before do
      stub_request(:post, target.url)
        .to_return(status: 200, body: "ok")
    end

    it "logs attempt number on each dispatch" do
      allow(Rails.logger).to receive(:info)

      described_class.perform_now(delivery.id)

      expect(Rails.logger).to have_received(:info)
        .with(/Delivery #{delivery.id} attempt 1\/#{Delivery::MAX_TOTAL_ATTEMPTS}/)
    end
  end
end
