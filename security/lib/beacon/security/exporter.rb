# frozen_string_literal: true

require_relative 'transport/http'

module Beacon
  module Security
    # One bounded signal queue and worker, with explicit per-event outcomes.
    class Exporter
      CAPACITY = 1024
      Entry = Struct.new(:sequence, :event, :bytes)
      attr_reader :context

      # @param signal [Symbol] findings or sbom
      # @param configuration [Configuration] independent Security settings
      # @param context [V1::ExportContext] immutable producer/resource/scope
      # @param stats [Stats] local counters, never telemetry payloads
      def initialize(signal, configuration, context, stats)
        @signal = signal
        @configuration = configuration
        @context = context
        @stats = stats
        @mutex = Mutex.new
        @condition = ConditionVariable.new
        @queue = []
        @pending = {}
        @sequence = 0
        @loss_sequence = 0
        @stopped = false
        endpoint = configuration.endpoint(signal)
        return unless endpoint

        # Each repeated protobuf field adds exactly its tagged, length-delimited size.
        @envelope_bytes = signal == :findings ? bytes([]) : 0
        @transport = if configuration.mode == 'http'
                       Transport::HTTP.new(configuration, endpoint)
                     else
                       require_relative 'transport/grpc'
                       Transport::GRPC.new(configuration, endpoint)
                     end
      rescue LoadError, StandardError
        @stats.add(:exporter, :configuration_error)
        @transport = nil
      end

      # Start only this signal's worker; no host provider is accessed.
      def start
        @worker = Thread.new { work } if @transport && !@worker
      end

      # Whether a configured transport is usable.
      def active?
        !@transport.nil?
      end

      # Build the complete uncompressed request, including its context.
      def request(events)
        if @signal == :findings
          Wire::Proto::ExportFindingsRequest.new(context: @context, findings: events)
        else
          Wire::Proto::PublishSbomRequest.new(context: @context, snapshot: events.fetch(0))
        end
      end

      # Exact envelope size used by both batch planning and SBOM partitioning.
      def bytes(events)
        value = request(events)
        value.class.encode(value).bytesize
      end

      # Prefer suspected observations over a queued unknown when capacity is exhausted.
      def enqueue(event)
        return true unless active?

        size = bytes([event])
        @mutex.synchronize do
          return false if @stopped

          if size > limit('batch.max_bytes')
            @stats.add(@signal, :oversized)
            return false
          end
          if @pending.size >= CAPACITY
            victim = @signal == :findings && event.attack_evidence.status == 'suspected' && @queue.find { |entry| entry.event.attack_evidence.status != 'suspected' }
            if victim
              @queue.delete(victim)
              settle_locked(victim, :queue_full)
            else
              @stats.add(@signal, :queue_full)
              return false
            end
          end
          @sequence += 1
          entry = Entry.new(@sequence, event, size - @envelope_bytes)
          @pending[entry.sequence] = entry
          @queue << entry
          @stats.add(@signal, :admitted)
          @condition.broadcast
          true
        end
      end

      # Wait for receiver acceptance of all preceding admissions, within one caller budget.
      def force_flush(deadline)
        return true unless active?

        @mutex.synchronize do
          target = @sequence
          @flush = true
          @condition.broadcast
          while @pending.keys.any? { |sequence| sequence <= target }
            remaining = deadline - Transport::Operation.now
            return false unless remaining.positive?

            @condition.wait(@mutex, remaining)
          end
          @loss_sequence.zero? || @loss_sequence > target
        end
      end

      # Set the same cutoff on both workers before joining either one.
      def stop_admission(deadline)
        @mutex.synchronize do
          @shutdown_deadline = [@shutdown_deadline || deadline, deadline].min
          @stopped = true
          @flush = true
          @condition.broadcast
        end
      end

      # Stop admission, allow a finite flush, then cancel and account pending events once.
      def shutdown(deadline) # rubocop:disable Naming/PredicateMethod -- Match the runtime lifecycle API.
        stop_admission(deadline)
        @worker&.join([deadline - Transport::Operation.now, 0].max)
        @mutex.synchronize do
          @operation&.cancel
          @pending.each_value { |entry| settle_locked(entry, :shutdown_abandoned) }
          @queue.clear
          @condition.broadcast
        end
        @transport.close if @transport.respond_to?(:close) && !@worker&.alive?
        !@worker&.alive?
      end

      # Strict PartialSuccess validation: only explicitly retryable rejected IDs remain pending.
      def self.partial(response, ids)
        partial = response.partial_success
        return [[], [], 0] unless partial

        rejected = partial.rejected.to_a
        values = rejected.map(&:event_id)
        raise Transport::Failure unless partial.rejected_events == rejected.size && values.uniq == values && (values - ids).empty? && partial.retry_after_ms >= 0

        [rejected.select(&:retryable).map(&:event_id), rejected.reject(&:retryable).map(&:event_id), partial.retry_after_ms / 1000.0]
      end

      private

      def limit(name)
        @configuration.limits.fetch(name)
      end

      def work
        loop do
          entries = @mutex.synchronize do
            @condition.wait(@mutex) while @queue.empty? && !@stopped
            break if @queue.empty?

            if @signal == :findings && !@flush && !@stopped && @queue.size < limit('batch.max_events')
              due = Transport::Operation.now + (limit('batch.flush_interval_ms') / 1000.0)
              while !@flush && !@stopped && @queue.size < limit('batch.max_events') && (remaining = due - Transport::Operation.now).positive?
                @condition.wait(@mutex, remaining)
              end
            end
            break if @queue.empty? || (@shutdown_deadline && Transport::Operation.now >= @shutdown_deadline)

            batch = [@queue.shift]
            size = @envelope_bytes + batch.first.bytes
            while @signal == :findings && !@queue.empty? && batch.size < limit('batch.max_events')
              size += @queue.first.bytes
              break if size > limit('batch.max_bytes')

              batch << @queue.shift
            end
            @flush = false if @queue.empty?
            @operation = Transport::Operation.new(Transport::Operation.now + (limit('retry.max_elapsed_ms') / 1000.0))
            batch
          end
          break unless entries

          deliver(entries, @operation)
        end
      ensure
        @transport.close if @transport.respond_to?(:close)
      end

      def deliver(entries, operation, attempt = 0)
        while entries.any?
          operation.remaining
          attempt += 1
          split = false
          begin
            deadline = [operation.deadline, Transport::Operation.now + (limit('timeout_ms') / 1000.0)].min
            cutoff = @mutex.synchronize { @shutdown_deadline }
            deadline = [deadline, cutoff].min if cutoff
            request_operation = Transport::Operation.new(deadline)
            request_operation.remaining
            operation.own(request_operation) { request_operation.cancel }
            response_type = @signal == :findings ? Wire::Proto::ExportFindingsResponse : Wire::Proto::PublishSbomResponse
            response, header_delay = @transport.call(request(entries.map(&:event)), response_type, request_operation)
            retry_ids, failed_ids, delay = self.class.partial(response, entries.map { |entry| entry.event.event_id })
            entries.each { |entry| settle(entry, failed_ids.include?(entry.event.event_id) ? :permanent_rejection : :accepted) unless retry_ids.include?(entry.event.event_id) }
            entries = entries.select { |entry| retry_ids.include?(entry.event.event_id) }
            delay = [delay, header_delay].max
          rescue Transport::Failure => e
            split = e.too_large && @signal == :findings && entries.size > 1
            unless split || e.retryable
              reject_entries(entries, e)
              return
            end
            delay = e.retry_after
          rescue Transport::Operation::Expired
            # An attempt expired; the outer elapsed budget still bounds retries.
            delay = 0
          end
          return if entries.empty?
          break if attempt >= limit('retry.max_attempts')

          backoff = [limit('retry.initial_backoff_ms') * (2**[attempt - 1, 30].min), limit('retry.max_backoff_ms')].min / 1000.0
          break if delay >= operation.remaining

          operation.wait([delay, backoff * (0.5 + (rand * 0.5))].max)
          next unless split

          midpoint = entries.size / 2
          deliver(entries.take(midpoint), operation, attempt)
          deliver(entries.drop(midpoint), operation, attempt)
          return
        end
        entries.each { |entry| settle(entry, :retry_exhausted) }
      rescue Transport::Operation::Expired
        entries.each { |entry| settle(entry, :retry_exhausted) }
      rescue Transport::Operation::Cancelled
        entries.each { |entry| settle(entry, :shutdown_abandoned) }
      rescue StandardError
        entries.each { |entry| settle(entry, :permanent_rejection) }
      end

      def reject_entries(entries, failure)
        outcome = failure.too_large ? :oversized : :permanent_rejection
        entries.each { |entry| settle(entry, outcome) }
      end

      def settle(entry, outcome)
        @mutex.synchronize { settle_locked(entry, outcome) }
      end

      def settle_locked(entry, outcome)
        return unless @pending.delete(entry.sequence)

        @stats.add(@signal, outcome)
        @loss_sequence = entry.sequence if outcome != :accepted && (@loss_sequence.zero? || entry.sequence < @loss_sequence)
        @condition.broadcast
      end
    end

    # Process-local counters contain only bounded signal/outcome keys, never payloads or credentials.
    class Stats
      # Initialize independent counter storage.
      def initialize
        @mutex = Mutex.new
        @values = Hash.new(0)
      end

      # Increment a local outcome.
      def add(signal, outcome, count = 1)
        @mutex.synchronize { @values[[signal, outcome]] += count }
      end

      # Return a stable snapshot for diagnostics.
      def snapshot
        @mutex.synchronize { @values.dup }
      end
    end
  end
end
