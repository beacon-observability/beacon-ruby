# frozen_string_literal: true

require 'beacon/security/wire'

# Test-only, bounded semantic peer. Each conformance scenario uses fresh state.
class SemanticReceiver
  Proto = Beacon::Security::Wire::Proto
  Wire = Beacon::Security::Wire
  attr_reader :findings, :inventory, :requests

  def initialize
    @findings = {}
    @collections = {}
    @inventory = nil
    @requests = []
  end

  def receive(request)
    @requests << request
    raise ArgumentError, 'test receiver request bound' if @requests.size > 1000

    rejected = []
    events = request.is_a?(Proto::ExportFindingsRequest) ? request.findings : [request.snapshot]
    events.each do |event|
      raise ArgumentError unless request.context&.resource

      event.is_a?(Proto::Finding) ? finding(event) : snapshot(event)
    rescue ArgumentError
      rejected << Proto::RejectedEvent.new(event_id: event&.event_id.to_s, code: 'invalid_event', retryable: false)
    end
    type = request.is_a?(Proto::ExportFindingsRequest) ? Proto::ExportFindingsResponse : Proto::PublishSbomResponse
    rejected.empty? ? type.new : type.new(partial_success: Proto::PartialSuccess.new(rejected_events: rejected.size, rejected: rejected))
  end

  private

  def finding(event)
    Wire.validate_finding!(event)
    old = @findings[event.event_id]
    raise ArgumentError if old && old != event

    @findings[event.event_id] = event
  end

  def snapshot(event)
    Wire.validate_snapshot!(event)
    key = [event.instance_id, event.collection_id]
    index = event.has_part_index? ? event.part_index : 0
    count = event.has_part_count? ? event.part_count : 1
    # Expiration and bounds cannot replace the last complete inventory.
    @collections.delete_if { |_name, collection| collection[:expires] <= Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    raise ArgumentError if !@collections.key?(key) && @collections.size >= 100

    metadata = [event.time_unix_nano, !event.has_started_at_unix_nano?.nil?, event.started_at_unix_nano,
                !event.has_uptime_ms?.nil?, event.uptime_ms, count, event.snapshot_hash]
    collection = @collections[key] ||= { metadata: metadata, parts: {}, expires: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60 }
    raise ArgumentError unless collection[:metadata] == metadata
    raise ArgumentError if collection[:parts][index] && collection[:parts][index] != event

    trial = collection[:parts].merge(index => event)
    if trial.size == count
      parts = trial.sort.map(&:last)
      dependencies = parts.flat_map { |part| part.dependencies.to_a }
      raise ArgumentError unless Wire.snapshot_hash(dependencies) == event.snapshot_hash

      if !@inventory || @inventory[:time] <= event.time_unix_nano
        @inventory = { time: event.time_unix_nano, instance_id: event.instance_id, collection_id: event.collection_id,
                       dependencies: dependencies, snapshot_hash: event.snapshot_hash, event_ids: parts.map(&:event_id) }
      end
    end
    collection[:parts] = trial
  end
end
