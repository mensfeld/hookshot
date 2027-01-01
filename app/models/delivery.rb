# frozen_string_literal: true

# Represents a delivery attempt of a webhook to a specific target.
# Tracks the status, response, and retry attempts for each delivery.
class Delivery < ApplicationRecord
  belongs_to :webhook
  # Optional: deleting a target keeps its deliveries as history, without a target
  belongs_to :target, optional: true

  enum :status, { pending: 0, success: 1, failed: 2, filtered: 3 }
  enum :retry_stage, { activejob_phase: 0, recurring_job_phase: 1 }

  # Retry schedule: 10 attempts over ~40 hours. Each entry is the wait before the next attempt:
  # - Attempts 1-5: ActiveJob phase, waits before attempts 2-5 (30s, 2m, 5m, 15m)
  # - Attempts 6-10: recurring job phase, waits before attempts 6-10 (1h, 2h, 4h, 8h, 24h)
  # The 30 minute entry is never waited: after attempt 5 the recurring job phase takes over with the 1 hour wait.
  RETRY_SCHEDULE = [
    30.seconds,    # Before attempt 2
    2.minutes,     # Before attempt 3
    5.minutes,     # Before attempt 4
    15.minutes,    # Before attempt 5
    30.minutes,    # Never waited
    1.hour,        # Before attempt 6
    2.hours,       # Before attempt 7
    4.hours,       # Before attempt 8
    8.hours,       # Before attempt 9
    24.hours       # Before attempt 10
  ].freeze

  # Maximum number of retry attempts before giving up
  MAX_TOTAL_ATTEMPTS = 10

  # Maximum number of retries in the ActiveJob phase before transitioning to recurring job phase
  ACTIVEJOB_MAX_ATTEMPTS = 5

  scope :recent_24h, -> { where("created_at >= ?", 24.hours.ago) }
  # A NULL target_id never matches the IN subquery, so deliveries of deleted targets stay out
  scope :retryable, -> { failed.where(target_id: Target.active.select(:id)).where("attempts < ?", MAX_TOTAL_ATTEMPTS) }
  scope :ready_for_retry, lambda {
    where(status: :failed, retry_stage: :recurring_job_phase)
      .where.not(target_id: nil)
      .where("next_retry_at <= ?", Time.current)
      .where("attempts < ?", MAX_TOTAL_ATTEMPTS)
  }

  class << self
    # The wait ActiveJob applies after an execution of the ActiveJob phase.
    # @param executions [Integer] the number of executions so far, 1 to ACTIVEJOB_MAX_ATTEMPTS - 1
    # @return [ActiveSupport::Duration] the wait before the next attempt
    def activejob_retry_wait(executions)
      RETRY_SCHEDULE[executions - 1]
    end
  end

  # Increments the delivery attempt counter and schedules the next retry.
  # In the ActiveJob phase the job stores the real wait after the attempt, from its own execution count.
  # @return [Boolean] true if the record was saved successfully
  def increment_attempts!
    self.attempts += 1
    self.last_retry_at = Time.current
    if recurring_job_phase?
      calculate_next_retry!
    else
      self.next_retry_at = nil
    end
    save!
  end

  # Calculates and sets the next retry timestamp based on current attempts.
  # @return [Time, nil] the next retry time, nil when no retry is coming
  def calculate_next_retry!
    self.next_retry_at = attempts < MAX_TOTAL_ATTEMPTS ? Time.current + RETRY_SCHEDULE[attempts] : nil
  end

  # Checks if the delivery can be retried.
  # @return [Boolean] true if delivery failed, its target is active and it has fewer than MAX_TOTAL_ATTEMPTS
  def retryable?
    failed? && target.present? && target.active? && attempts < MAX_TOTAL_ATTEMPTS
  end

  # Checks if the delivery is ready to transition to recurring job phase.
  # @return [Boolean] true if delivery has completed ActiveJob phase
  def ready_for_recurring_phase?
    attempts >= ACTIVEJOB_MAX_ATTEMPTS && activejob_phase?
  end

  # Transitions the delivery to recurring job phase management.
  # This is called after ActiveJob exhausts its retry attempts.
  # @return [Boolean] true if transition was successful
  def transition_to_recurring_phase!
    return false unless ready_for_recurring_phase?

    self.retry_stage = :recurring_job_phase
    calculate_next_retry!
    save!
  end

  # Resets a delivery that is still due for the recurring job to pending, and frees it from the job of an
  # earlier manual retry. The reset is a conditional claim: a delivery a manual retry already handled while
  # the recurring job worked through its batch is left alone.
  # @return [Boolean] true if reset was successful
  def reset_for_retry!
    claimed = self.class.ready_for_retry.where(id: id)
      .update_all(status: self.class.statuses[:pending], dispatch_job_id: nil, updated_at: Time.current)
    claimed.positive?
  end

  # Queues a manual retry of a failed delivery. The delivery is claimed with a conditional update, so concurrent
  # retries (a double click, overlapping bulk retries) queue it only once. The claim also stores the new job's ID, so
  # a job still waiting for an automatic retry stops instead of sending the delivery too.
  # @return [Boolean] true if the retry was queued, false if the delivery is not (or no longer) retryable,
  #   or the queue did not take the job
  def retry!
    return false unless retryable?

    job = DispatchJob.new(id, target_id)
    previous = dispatch_job_id
    claimed = self.class.retryable.where(id: id)
      .update_all(status: self.class.statuses[:pending], dispatch_job_id: job.job_id, updated_at: Time.current)
    return false if claimed.zero?

    self.status = :pending
    self.dispatch_job_id = job.job_id
    clear_attribute_changes(%i[status dispatch_job_id])
    enqueued = false
    begin
      enqueued = true if job.enqueue
    ensure
      unless enqueued
        # The queue did not take the job: put the row back as it was, so the job that waited before the
        # retry still sends the delivery and a new click is possible
        self.class.pending.where(id: id, dispatch_job_id: job.job_id)
          .update_all(status: self.class.statuses[:failed], dispatch_job_id: previous)
        self.status = :failed
        self.dispatch_job_id = previous
        clear_attribute_changes(%i[status dispatch_job_id])
      end
    end
    enqueued
  end
end
