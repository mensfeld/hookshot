# frozen_string_literal: true

# Handles dispatching webhooks to configured targets.
# Routes a webhook to the targets of its endpoint, creating delivery records and enqueuing jobs for those that
# pass their filters.
class WebhookDispatcher
  # Initializes a new dispatcher for a webhook.
  # @param webhook [Webhook] the webhook to dispatch
  def initialize(webhook)
    @webhook = webhook
  end

  # Dispatches the webhook to the active targets of the endpoint that received it.
  # Creates a delivery record for each target and enqueues dispatch jobs for those passing their filters.
  # @param skip_routed [Boolean] skip targets that already have a delivery of this webhook (used when routing a
  #   received webhook, so a retried routing does not deliver twice; a replay leaves it off to deliver again)
  # @return [void]
  def dispatch(skip_routed: false)
    return unless @webhook.endpoint

    targets = @webhook.endpoint.targets.active
    if skip_routed
      # A delivery of a deleted target has no target_id, and a NULL in a NOT IN list makes it match nothing
      targets = targets.where.not(id: @webhook.deliveries.where.not(target_id: nil).select(:target_id))
    end

    targets.find_each do |target|
      dispatch_to_target(target)
    end
  end

  # Dispatches the webhook to a specific target.
  # @param target [Target] the target to dispatch to
  # @return [Delivery] the created delivery record
  def dispatch_to_target(target)
    delivery = @webhook.deliveries.create!(target: target, status: :pending)

    if FilterEvaluator.new(@webhook, target).passes?
      DispatchJob.perform_later(delivery.id, target.id)
    else
      delivery.update!(status: :filtered)
    end

    delivery
  end
end
