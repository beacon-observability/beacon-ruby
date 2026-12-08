# frozen_string_literal: true

require_relative 'proto/beacon/security/v1/export_pb'
require 'digest'

module Beacon
  module Security
    # Maps retained observations to the pinned wire model, independently of JSON diagnostics.
    class Wire
      Proto = ::Beacon::Security::V1
      STATUSES = %w[unknown no_evidence suspected].freeze

      HASH_FIELDS = %w[identity_hash artifact_sha256].freeze
      SENSITIVE_ARGUMENT = /(?:beacon[._-]security.*exporter|otel[._-]exporter).*(?:header|endpoint|key|cert)/i
      COMMAND_FIELDS = %w[process.command_args process.command_line process.command].freeze

      # Exact Unix nanoseconds; never passes through a floating point timestamp.
      def self.nanos(value)
        if value.is_a?(Time)
          time = value
        else
          raise ArgumentError, 'invalid Security time' unless /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})\z/.match?(value)

          Date.iso8601(value)
          time = Time.iso8601(value)
          raise ArgumentError, 'invalid Security time' unless time.strftime('%Y-%m-%dT%H:%M:%S') == value[0, 19]
        end
        result = (time.to_r * 1_000_000_000).to_i
        raise ArgumentError, 'invalid Security time' unless (1..9_223_372_036_854_775_807).cover?(result)

        result
      end

      # Preserve value kinds, including unset array slots and binary strings.
      def self.attribute(value)
        field, mapped = case value
                        when nil then return Proto::AttributeValue.new
                        when String then [value.encoding == Encoding::BINARY ? :bytes_value : :string_value, value]
                        when true, false then [:bool_value, value]
                        when Integer then [:int_value, value]
                        when Float then [:double_value, value]
                        when Array then [:array_value, Proto::ArrayValue.new(values: value.map { |entry| attribute(entry) })]
                        when Hash then [:kvlist_value, Proto::KeyValueList.new(values: attributes(value))]
                        else raise ArgumentError, 'unsupported Security Resource value'
                        end
        Proto::AttributeValue.new(field => mapped)
      end

      # Exporter command-line settings may contain secrets; retain other value types and positions.
      def self.attributes(values)
        values.map do |key, value|
          value = redact(value) if COMMAND_FIELDS.include?(key.to_s)
          Proto::KeyValue.new(key: key.to_s, value: attribute(value))
        end
      end

      # Omit exporter arguments conservatively without serializing their credentials.
      def self.redact(value)
        case value
        when String then value.match?(SENSITIVE_ARGUMENT) ? '[REDACTED]' : value
        when Array
          pending = false
          value.map do |entry|
            redacted = pending && entry.is_a?(String) ? '[REDACTED]' : redact(entry)
            pending = entry.is_a?(String) && entry.match?(SENSITIVE_ARGUMENT) && !entry.include?('=')
            redacted
          end
        when Hash then value.transform_values { |entry| redact(entry) }
        else value
        end
      end

      # Service identity belongs exclusively to the host Resource.
      def self.context(resource)
        resource = resource.attribute_enumerator.to_h if resource.respond_to?(:attribute_enumerator)
        Proto::ExportContext.new(
          producer: Proto::ProducerInfo.new(language: 'ruby', language_version: RUBY_VERSION, implementation: 'beacon-security', implementation_version: VERSION),
          resource: Proto::Resource.new(attributes: attributes(resource)),
          scope: Proto::InstrumentationScope.new(name: 'io.beacon.security', version: VERSION)
        )
      end

      # Select only declared structural fields; values and library call arguments never enter the wire.
      def self.fields(type, values)
        values ||= {}
        type.new(values.each_with_object({}) { |(key, value), result| result[key.to_sym] = value if !value.nil? && type.descriptor.lookup(key.to_s) })
      end

      # Missing analysis is unknown; explicitly invalid input is rejected.
      def self.finding(event)
        assessment = event.fetch('attack_evidence', { 'status' => 'unknown', 'reason' => 'analysis_unavailable' })
        raise ArgumentError, 'invalid attack evidence' unless assessment.is_a?(Hash) && STATUSES.include?(assessment['status'])

        result = Proto::Finding.new(
          event_id: event.fetch('occurrence_id'), time_unix_nano: nanos(event.fetch('observed_at')), instance_id: event.fetch('instance_id'),
          finding_id: event.fetch('finding_id'), fingerprint_version: event.fetch('fingerprint_version'), rule: event.fetch('rule'), precision: event.fetch('precision', ''),
          attack_evidence: fields(Proto::AttackEvidence, assessment), sink: fields(Proto::SinkContext, event['sink']),
          coverage: fields(Proto::Coverage, event.slice('evidence_sampled', 'evidence_sample_reason', 'collection_complete', 'coverage_gaps', 'truncated', 'truncation_reason'))
        )
        result.request = fields(Proto::RequestContext, event['request']) if event.key?('request')
        result.component = component(event['component']) if event.key?('component')
        result.trace = fields(Proto::TraceContext, event.slice('trace_id', 'span_id', 'trace_flags')) if event.key?('trace_id')
        result.evidence = Proto::Evidence.new(
          sources: event.fetch('sources', []).map { |entry| fields(Proto::Source, entry) },
          propagation: event.fetch('propagation', []).map { |entry| fields(Proto::Propagation, entry) },
          ranges: event.fetch('ranges', []).map { |entry| fields(Proto::EvidenceRange, entry) }, stack: event.fetch('stack', [])
        )
        validate_finding!(result)
        result
      end

      # Metadata identity and real artifact digests have distinct meanings.
      def self.component(value)
        fields(Proto::Component, value.merge('version' => value.fetch('version', '')).tap { |entry| entry['identity_hash'] = entry['hash'] if entry.key?('hash') && !entry.key?('identity_hash') })
      end

      # Canonical unsigned UTF-8 ordering with optional-field presence and duplicates preserved.
      def self.canonical_dependencies(dependencies)
        entries = dependencies.map do |dependency|
          value = dependency.is_a?(Proto::Component) ? dependency.to_h.transform_keys(&:to_s) : dependency
          entry = { 'name' => value.fetch('name'), 'version' => value.fetch('version', '') }
          HASH_FIELDS.each { |key| entry[key] = value[key] if value.key?(key) }
          raise ArgumentError, 'invalid dependency name' if entry['name'] == ''

          entry.each_value do |text|
            raise ArgumentError, 'invalid dependency text' unless text.is_a?(String) && text.encoding != Encoding::BINARY && text.valid_encoding?

            text.encode(Encoding::UTF_8)
          end
          JSON.generate(entry.sort.to_h).encode(Encoding::UTF_8).b
        end
        "[#{entries.sort.join(',')}]"
      end

      # Hash the entire inventory, before partitioning.
      def self.snapshot_hash(dependencies)
        Digest::SHA256.hexdigest(canonical_dependencies(dependencies))
      end

      # Collection identity and exact time survive queueing and retries.
      def self.snapshot(event)
        values = { event_id: event.fetch('event_id'), collection_id: event.fetch('collection_id'), time_unix_nano: nanos(event.fetch('observed_at')),
                   instance_id: event.fetch('instance_id'), snapshot_hash: event.fetch('snapshot_hash'), dependencies: event.fetch('dependencies').map { |dep| component(dep) } }
        values[:started_at_unix_nano] = nanos(event['started_at']) if event.key?('started_at')
        %w[uptime_ms part_index part_count].each { |key| values[key.to_sym] = event[key] if event.key?(key) }
        Proto::SbomSnapshot.new(values).tap { |result| validate_snapshot!(result) }
      end

      # Validate semantics separately from proto3 parsability.
      def self.validate_finding!(event)
        valid = [event.event_id, event.instance_id, event.finding_id, event.rule].none?(&:empty?) && event.time_unix_nano.positive? && event.fingerprint_version == 1 &&
                event.sink && event.coverage && event.attack_evidence && STATUSES.include?(event.attack_evidence.status)
        raise ArgumentError, 'invalid Security finding' unless valid
      end

      # Full hash verification occurs on complete collections, never an individual multipart subset.
      def self.validate_snapshot!(event)
        valid = [event.event_id, event.instance_id, event.collection_id].none?(&:empty?) && event.time_unix_nano.positive? && /\A[0-9a-f]{64}\z/.match?(event.snapshot_hash) &&
                !event.has_part_index?.nil? == !event.has_part_count?.nil? && (!event.has_part_count? || (event.part_count >= 2 && event.part_index < event.part_count))
        valid &&= event.dependencies.none? { |dep| dep.name.empty? }
        valid &&= snapshot_hash(event.dependencies) == event.snapshot_hash unless event.has_part_count?
        raise ArgumentError, 'invalid Security snapshot' unless valid
      end

      # Validate the request-level invariants without masking mixed valid/invalid events.
      def self.validate_request!(request)
        raise ArgumentError, 'missing Security Resource' unless request.context&.resource

        if request.is_a?(Proto::ExportFindingsRequest)
          raise ArgumentError, 'invalid Security batch' if request.findings.empty? || request.findings.map(&:instance_id).uniq.size != 1

          request.findings.each { |event| validate_finding!(event) }
        else
          raise ArgumentError, 'missing Security snapshot' unless request.update == :snapshot

          validate_snapshot!(request.snapshot)
        end
      end
    end
  end
end
