# frozen_string_literal: true

require 'etc'
require 'fileutils'
require_relative 'exporter'
module Beacon
  module Security
    # Process-local collection and independent remote/diagnostic delivery lifecycles.
    class Runtime
      MAX_EVENT_BYTES = 65_536
      MAX_DEPENDENCIES = 10_000
      attr_reader :application_id, :instance_id, :stats

      # @param configuration [Configuration] independent Security settings
      # @param resource [Hash, OpenTelemetry::SDK::Resources::Resource, nil] host Resource
      # @param diagnostics [#write, nil] explicit local diagnostic sink, receives retained v2 events
      # @param logger [Object] removed Logs injection; explicit use fails with migration guidance
      def initialize(configuration: Configuration.new, resource: nil, diagnostics: nil, logger: nil)
        raise ArgumentError, 'Security logger: was removed; configure BEACON_SECURITY_EXPORTER_MODE and ENDPOINT, or use diagnostics: with #write(event)' if logger

        @supported = supported?
        @configuration = configuration
        @pid = Process.pid
        @instance_id = SecureRandom.uuid
        @diagnostics = diagnostics
        resource ||= OpenTelemetry.tracer_provider.respond_to?(:resource) ? OpenTelemetry.tracer_provider.resource : {}
        resource = resource.attribute_enumerator.to_h if resource.respond_to?(:attribute_enumerator)
        @resource = resource.dup
        @application_id = Fingerprint.application_id(@resource)
        @mutex = Mutex.new
        @inventory_mutex = Mutex.new
        @queue = SizedQueue.new(1024)
        @condition = ConditionVariable.new
        @stopped = false
        @stats = Stats.new
        @configuration.errors.each { @stats.add(:exporter, :configuration_error) }
        @last_observed = nil
        @publications = {}
        @exporters = {}
        return unless @supported && @configuration.enabled

        begin
          require_relative 'wire'
          context = Wire.context(@resource)
          %i[findings sbom].each { |signal| @exporters[signal] = Exporter.new(signal, configuration, context, @stats) }
        rescue LoadError, StandardError
          @stats.add(:exporter, :configuration_error)
        end
      end

      # Runtime hooks are supported on Linux CRuby 3.3+; codecs are independently packaged.
      def supported?
        RUBY_ENGINE == 'ruby' && RUBY_PLATFORM.include?('linux') && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.3')
      end

      # Never take an inherited lock or reuse parent channels after fork.
      def enabled?
        @configuration.enabled && @supported && @pid == Process.pid && !@stopped
      end

      # Start once per process, after optional clients and host providers are configured.
      def start
        return self unless enabled?
        return self if @export_worker&.alive?

        @exporters.each_value(&:start)
        @export_worker = Thread.new do
          while (item = @queue.pop)
            item.is_a?(Queue) ? item.push(true) : deliver(item)
          end
        end
        return self unless @configuration.sbom_enabled

        @worker = Thread.new do
          loop do
            collect_inventory
            stop = @mutex.synchronize do
              @condition.wait(@mutex, @configuration.refresh_seconds) unless @stopped
              @stopped
            end
            break if stop
          end
        end
        self
      end

      # One caller deadline covers all workers. False means some worker did not finish.
      # @param timeout [Numeric] maximum seconds, shared by all signals
      # @return [Boolean] whether every worker stopped within the budget
      def shutdown(timeout: 1) # rubocop:disable Naming/PredicateMethod -- Preserve the existing lifecycle API.
        return true if @pid != Process.pid

        deadline = Transport::Operation.now + timeout
        @mutex.synchronize do
          @stopped = true
          @condition.broadcast
        end
        @queue.close
        # Signals drain concurrently. Cancellation and loss accounting happen even
        # when another signal consumed the remaining caller budget.
        @exporters.each_value { |exporter| exporter.stop_admission(deadline) }
        results = @exporters.values.map { |exporter| exporter.shutdown(deadline) }
        [@worker, @export_worker].compact.each { |worker| worker.join([deadline - Transport::Operation.now, 0].max) unless worker == Thread.current }
        results.all? && [@worker, @export_worker].compact.none?(&:alive?)
      end

      # Internal adapter entry point; metadata describes code, never values.
      def observe(rule, value, **sink)
        Security.current_request&.observe(rule, value, **sink) if enabled?
      rescue StandardError
        nil
      end

      # Local v2 diagnostic envelope; wire version is independently beacon.security.v1.
      def envelope(name, source)
        { 'schema_version' => SCHEMA_VERSION, 'event_name' => name, 'source' => source,
          'instance_id' => @instance_id, 'observed_at' => Time.now.utc.iso8601(9) }
      end

      # Nonblocking admission to separate bounded signal queues and local diagnostics.
      def emit(event)
        return false unless enabled?

        finding = event['event_name'] == 'beacon.security.finding'
        assessment = event.fetch('attack_evidence', { 'status' => 'unknown', 'reason' => 'analysis_unavailable' }) if finding
        if finding
          unless assessment.is_a?(Hash) && %w[unknown no_evidence suspected].include?(assessment['status'])
            @stats.add(:findings, :invalid_event)
            return false
          end
          return false if assessment['status'] == 'no_evidence' && !@configuration.export_no_evidence
        end
        signal = finding ? :findings : :sbom
        exporter = @exporters[signal]
        failed = @configuration.failed?(signal) || (@configuration.endpoint(signal) && !exporter&.active?)
        return true unless @configuration.local_output || @diagnostics || exporter&.active? || failed

        # Take an immutable occurrence snapshot; callers may clear request-local state.
        event = JSON.parse(JSON.generate(event))
        event['attack_evidence'] = assessment.dup if finding
        accepted = local_admission(event)
        if failed
          @stats.add(signal, :configuration_error)
          return false
        end
        return accepted unless exporter&.active?

        message = finding ? Wire.finding(event) : Wire.snapshot(event)
        if finding && exporter.bytes([message]) > [MAX_EVENT_BYTES, @configuration.limits['batch.max_bytes']].min
          event = event.except('sources', 'propagation', 'ranges', 'stack')
          event.merge!('evidence_sampled' => false, 'evidence_sample_reason' => 'record_byte_limit', 'truncated' => true, 'truncation_reason' => 'record_byte_limit')
          message = Wire.finding(event)
          if exporter.bytes([message]) > [MAX_EVENT_BYTES, @configuration.limits['batch.max_bytes']].min
            @stats.add(:findings, :oversized)
            return false
          end
        end
        exporter.enqueue(message) && accepted
      rescue StandardError
        @stats.add(finding ? :findings : :sbom, :invalid_event)
        false
      end

      # True means preceding remote admissions received valid acceptance and local work drained.
      # @param timeout [Numeric] one shared monotonic caller budget in seconds
      # @return [Boolean] receipt by the receiver, never backend indexing or durable delivery
      def force_flush(timeout: 1)
        return false if @pid != Process.pid

        deadline = Transport::Operation.now + timeout
        results = @exporters.values.map { |exporter| exporter.force_flush(deadline) }
        barrier = Queue.new
        @queue.push(barrier, true)
        remaining = deadline - Transport::Operation.now
        results.all? && remaining.positive? && barrier.pop(timeout: remaining) == true
      rescue ThreadError, ClosedQueueError
        false
      end

      # Local output does not depend on remote success and never calls an OTel logger.
      def deliver(event)
        if LogRecord.bind(event)['body'].bytesize > MAX_EVENT_BYTES && event['event_name'] == 'beacon.security.finding'
          event = event.except('sources', 'propagation', 'ranges', 'stack')
          event.merge!('evidence_sampled' => false, 'evidence_sample_reason' => 'record_byte_limit', 'truncated' => true, 'truncation_reason' => 'record_byte_limit')
        end
        json = LogRecord.bind(event.except('collection_id', 'event_id', 'snapshot_hash'))['body']
        return if json.bytesize > MAX_EVENT_BYTES

        begin
          write_diagnostics(json, event) if @configuration.local_output
        rescue StandardError
          @stats.add(:diagnostics, :write_error)
        end
        @diagnostics&.write(event)
      rescue StandardError
        @stats.add(:diagnostics, :write_error)
      end

      # Failed scans emit nothing. Successful empty scans are valid replacements.
      def collect_inventory
        return unless enabled? && @configuration.sbom_enabled

        @inventory_mutex.synchronize do
          collection_time = Transport::Operation.now
          timing = process_timing
          return if Gem.loaded_specs.size > MAX_DEPENDENCIES

          dependencies = Gem.loaded_specs.values.map { |spec| { 'name' => spec.name, 'version' => spec.version.to_s } }.sort_by { |dep| dep['name'] }
          return if dependencies.size > MAX_DEPENDENCIES

          now = Time.now.utc
          now = @last_observed + Rational(1, 1_000_000_000) if @last_observed && now <= @last_observed
          @last_observed = now
          base = envelope('beacon.security.sbom.inventory', 'beacon_security_sbom').merge(timing).merge('observed_at' => now.iso8601(9))
          publish_inventory(:local, base, dependencies, collection_time) if @configuration.local_output || @diagnostics
          if @exporters[:sbom]&.active?
            publish_inventory(:remote, base, dependencies, collection_time)
          elsif @configuration.failed?(:sbom) || @configuration.endpoint(:sbom)
            @stats.add(:sbom, :configuration_error)
          end
        end
      rescue StandardError
        @stats.add(:sbom, :collection_error)
      end

      private

      def local_admission(event)
        return true unless @configuration.local_output || @diagnostics

        @queue.push(event, true)
        true
      rescue ThreadError, ClosedQueueError
        @stats.add(:diagnostics, :queue_full)
        false
      end

      def process_timing
        # Linux kernel process start ticks, independent of gem/framework initialization.
        ticks = Integer(File.read('/proc/self/stat').rpartition(') ').last.split.fetch(19), 10)
        boot_now = Process.clock_gettime(Process::CLOCK_BOOTTIME, :nanosecond)
        uptime_ns = boot_now - Rational(ticks * 1_000_000_000, Etc.sysconf(Etc::SC_CLK_TCK))
        @started_at ||= (Time.now.utc - (uptime_ns / 1_000_000_000)).iso8601(9)
        { 'started_at' => @started_at, 'uptime_ms' => [(uptime_ns / 1_000_000).to_i, 0].max }
      end

      def publish_inventory(path, base, dependencies, collection_time)
        previous, published = @publications[path]
        return if dependencies == previous && collection_time - published < @configuration.resend_seconds

        # Retry after any failed part, even if the next scan returns to the previous content.
        @publications.delete(path)
        local = path == :local
        parts = inventory_parts(base, dependencies, local: local)
        accepted = parts.map do |event|
          local ? local_admission(event) : @exporters[:sbom].enqueue(Wire.snapshot(event))
        end
        @publications[path] = [dependencies, collection_time] if accepted.all?
      rescue RangeError
        @stats.add(path == :remote ? :sbom : :diagnostics, :oversized)
      rescue StandardError
        @stats.add(:sbom, :collection_error)
      end

      def inventory_parts(base, dependencies, local: !@exporters[:sbom]&.active?)
        budget = local ? MAX_EVENT_BYTES : @configuration.limits.fetch('batch.max_bytes')
        base = base.merge('collection_id' => SecureRandom.uuid, 'snapshot_hash' => Wire.snapshot_hash(dependencies))
        whole = base.merge('event_id' => SecureRandom.uuid, 'dependencies' => dependencies)
        return [whole] if inventory_bytes(whole, local) <= budget

        groups = [[]]
        dependencies.each do |dependency|
          trial = whole.merge('dependencies' => groups.last + [dependency], 'part_index' => MAX_DEPENDENCIES, 'part_count' => MAX_DEPENDENCIES + 1)
          if inventory_bytes(trial, local) > budget
            raise RangeError, 'dependency exceeds record budget' if groups.last.empty?

            groups << []
          end
          groups.last << dependency
        end
        parts = groups.each_with_index.map { |group, index| base.merge('event_id' => SecureRandom.uuid, 'dependencies' => group, 'part_index' => index, 'part_count' => groups.size) }
        raise RangeError, 'dependency exceeds record budget' if parts.any? { |part| inventory_bytes(part, local) > budget }

        parts
      end

      def inventory_bytes(event, local)
        return @exporters[:sbom].bytes([Wire.snapshot(event)]) unless local

        LogRecord.bind(event.except('collection_id', 'event_id', 'snapshot_hash'))['body'].bytesize
      end

      def write_diagnostics(json, event)
        FileUtils.mkdir_p(@configuration.output, mode: 0o700)
        path = File.join(@configuration.output, "#{@instance_id}-#{event['source']}.json")
        File.write(path, json, mode: 'w', perm: 0o600)
        evidence = @configuration.evidence_file
        File.open(evidence, 'a', 0o600) { |file| file.puts(json) } if evidence && event['source'] == 'beacon_security'
      end
    end
  end
end
