# frozen_string_literal: true

# Dispatches a webhook delivery to its target endpoint.
# Handles retries with exponential backoff for failed deliveries.
class DispatchJob < ApplicationJob
  # Raised when a client error (4xx) response is received.
  class ClientError < StandardError; end

  # Raised when the delivery failed and should be retried: a server error (5xx), a redirect (3xx) or no response.
  class ServerError < StandardError; end

  queue_as :default

  # How long a delivery holds its slot when it never gives it back. Must exceed the longest delivery (a target's timeout
  # goes up to 300 seconds and covers the whole request) plus the wait for a free thread:
  # Solid Queue takes the slot when the job becomes ready, and an expired one lets more deliveries run than the limit.
  SLOT_DURATION = 1.hour

  # Jobs queued before 1.6.0 have no target ID and share one key
  limits_concurrency to: Hookshot::Settings.target_concurrency, duration: SLOT_DURATION,
    key: ->(_delivery_id, target_id = nil) { target_id }

  retry_on StandardError, attempts: Delivery::ACTIVEJOB_MAX_ATTEMPTS, wait: lambda { |executions|
    Delivery.activejob_retry_wait(executions)
  } do |job, exception|
    # This block runs after all retry attempts are exhausted
    # A purge during the last attempt leaves no row to transition
    delivery = Delivery.find_by(id: job.arguments.first)
    next unless delivery

    # Transition to recurring job phase if we've exhausted ActiveJob attempts
    if delivery.ready_for_recurring_phase?
      delivery.transition_to_recurring_phase!
      Rails.logger.info "[DispatchJob] Transitioned delivery #{delivery.id} to recurring job phase"
    end

    # Re-raise to let the job framework handle it
    raise exception
  end

  # Declared after retry_on: the last declared matching handler wins
  discard_on ActiveRecord::RecordNotFound
  discard_on ClientError

  # Performs the webhook delivery.
  # @param delivery_id [Integer] ID of the delivery record to process
  # @param _target_id [Integer, nil] ID of the delivery's target, used only for the concurrency key
  # @return [void]
  def perform(delivery_id, _target_id = nil)
    delivery = Delivery.find(delivery_id)
    return if delivery.success? || delivery.filtered?
    # A manual retry replaced this job while it waited: only the newer job sends
    return if delivery.dispatch_job_id && delivery.dispatch_job_id != job_id

    reason = skip_reason(delivery)
    if reason
      delivery.update!(status: :failed, error_message: reason, next_retry_at: nil)
      return
    end

    delivery.increment_attempts!
    Rails.logger.info "[DispatchJob] Delivery #{delivery.id} attempt #{delivery.attempts}/#{Delivery::MAX_TOTAL_ATTEMPTS}"

    result = execute_dispatch(delivery)
    update_delivery(delivery, result)

    # Don't retry on client errors (4xx)
    if client_error?(result)
      raise ClientError, "Client error: #{result.status_code}"
    end

    return if result.success?
    # RetryFailedDeliveriesJob makes the next attempt when next_retry_at is due; retry_on would restart its own count
    return if delivery.recurring_job_phase?

    raise ServerError, result.error
  end

  private

  # Why this delivery must not be attempted: its target can be deleted or deactivated after the job is queued.
  # A delivery marked for this reason keeps no next_retry_at, so re-activating the target does not resend it.
  # @param delivery [Delivery] the delivery about to be attempted
  # @return [String, nil] the reason to mark it failed, or nil when it can be attempted
  def skip_reason(delivery)
    return "Target was deleted" if delivery.target.nil?
    return "Target was inactive" unless delivery.target.active?

    nil
  end

  # Executes the HTTP dispatch to the target.
  # @param delivery [Delivery] contains webhook data and target configuration
  # @return [HttpClient::Result] the HTTP response result
  def execute_dispatch(delivery)
    webhook = delivery.webhook
    target = delivery.target

    client = HttpClient.new(url: target.url, timeout: target.timeout)

    headers = build_headers(webhook, target, delivery)
    client.post(body: webhook.payload, headers: headers)
  end

  # Builds the request headers for the dispatch.
  # @param webhook [Webhook] the webhook being dispatched
  # @param target [Target] the target endpoint
  # @param delivery [Delivery] the delivery record
  # @return [Hash] merged headers including custom target headers
  def build_headers(webhook, target, delivery)
    base_headers = {
      "Content-Type" => webhook.content_type,
      "X-Hookshot-Webhook-Id" => webhook.id.to_s,
      "X-Hookshot-Delivery-Id" => delivery.id.to_s,
      "X-Hookshot-Attempt" => delivery.attempts.to_s,
      "User-Agent" => "Hookshot/1.0"
    }

    target.custom_headers.merge(base_headers)
  end

  # Updates the delivery record with the result.
  # @param delivery [Delivery] the delivery to update
  # @param result [HttpClient::Result] the HTTP response result
  # @return [void]
  def update_delivery(delivery, result)
    # The recurring job phase keeps the time set at the attempt start; after the last ActiveJob attempt the
    # give-up block sets the first recurring wait
    if result.success? || client_error?(result)
      # Without a next_retry_at, RetryFailedDeliveriesJob does not pick up a delivery in the recurring job phase
      delivery.next_retry_at = nil
    elsif activejob_retry_coming?(delivery)
      # The time retry_on reschedules this job for; ActiveJob counts the wait from this failure, after the request
      delivery.next_retry_at = Time.current + Delivery.activejob_retry_wait(executions)
    end

    delivery.update!(
      status: result.success? ? :success : :failed,
      status_code: result.status_code,
      response_body: result.body,
      error_message: result.error,
      dispatched_at: Time.current
    )
  end

  # Whether ActiveJob still owns the next attempt of this delivery: this job has an execution left, and the row
  # is still in the ActiveJob phase. The phase of a copy loaded in the ActiveJob phase is read from the database,
  # not from that copy: a manual retry can run its own attempt during this request and move the row to the
  # recurring job phase. Storing the ActiveJob wait then would make the recurring job and ActiveJob queue a send
  # each. A copy loaded in the recurring job phase needs no read: nothing moves a row back.
  # @param delivery [Delivery] the delivery just attempted
  # @return [Boolean] true when this job's retry_on reschedules the next attempt
  def activejob_retry_coming?(delivery)
    return false if delivery.recurring_job_phase? || executions >= Delivery::ACTIVEJOB_MAX_ATTEMPTS

    Delivery.where(id: delivery.id).pick(:retry_stage) == "activejob_phase"
  end

  # Checks whether the response is a client error.
  # @param result [HttpClient::Result] the HTTP response result
  # @return [Boolean] true for a client error (4xx) response
  def client_error?(result)
    result.status_code&.between?(400, 499) || false
  end
end
