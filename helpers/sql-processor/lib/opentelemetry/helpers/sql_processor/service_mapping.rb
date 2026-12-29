# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

module OpenTelemetry
  module Helpers
    module SqlProcessor
      # Process-wide Beacon database component aliases, independent of SQL propagation.
      class ServiceMapping
        SYSTEM_ALIASES = {
          'adabas' => 'softwareag.adabas',
          'cosmosdb' => 'azure.cosmosdb',
          'db2' => 'ibm.db2',
          'dynamodb' => 'aws.dynamodb',
          'firebird' => 'firebirdsql',
          'h2' => 'h2database',
          'hanadb' => 'sap.hana',
          'informix' => 'ibm.informix',
          'ingres' => 'actian.ingres',
          'intersystems_cache' => 'intersystems.cache',
          'maxdb' => 'sap.maxdb',
          'mssql' => 'microsoft.sql_server',
          'netezza' => 'ibm.netezza',
          'oracle' => 'oracle.db',
          'postgres' => 'postgresql',
          'redshift' => 'aws.redshift',
          'spanner' => 'gcp.spanner'
        }.freeze

        # Install after SDK configuration so the default exporter is retained.
        # @return [ServiceMapping] the same rules used by SQL comments
        def self.install(provider = OpenTelemetry.tracer_provider)
          @current ||= new(ENV.fetch('BEACON_SERVICE_MAPPING', nil))
          if !@current.empty? && provider.respond_to?(:add_span_processor) && !provider.equal?(@provider)
            provider.add_span_processor(ServiceMappingProcessor.new(@current))
            @provider = provider
          end
          @current
        end

        # @return [String, nil] the first nonblank string, normalized once
        def self.system_name(attrs)
          normalize(attrs['db.system.name']) || normalize(attrs['db.system'])
        end

        # @return [String, nil] canonical system key
        def self.normalize(raw)
          return unless raw.is_a?(String) && raw.valid_encoding?

          key = raw.sub(/\A\s+/, '').sub(/\s+\z/, '').downcase(:ascii)
          SYSTEM_ALIASES.fetch(key, key) unless key.empty?
        end

        def initialize(config, logger: OpenTelemetry.logger)
          @aliases = {}
          invalid = false
          config.to_s.b.split(',').each do |entry|
            unless entry.force_encoding(Encoding::UTF_8).valid_encoding?
              invalid = true
              next
            end

            next if entry.match?(/\A\s*\z/)

            raw, _, value = entry.partition('=')
            key = self.class.normalize(raw)
            component = value.sub(/\A\s+/, '').sub(/\s+\z/, '')
            if !key&.match?(/\A[a-z][a-z0-9._-]*\z/) || component.empty? || component.match?(/[=\x00-\x1f\x7f]/)
              invalid = true
            elsif @aliases.key?(key) && @aliases[key] != component
              invalid = true
              @aliases[key] = nil # Keep conflicts excluded even if a later entry repeats the first.
            else
              @aliases[key] = component.freeze
            end
          end
          @aliases.compact!
          @aliases.freeze
          logger.warn('Ignoring invalid or conflicting BEACON_SERVICE_MAPPING entries') if invalid
        end

        # @return [Boolean] whether no valid rules remain
        def empty?
          @aliases.empty?
        end

        # @return [String, nil] configured alias for a normalized system
        def [](system)
          @aliases[system]
        end
      end

      # SDK-compatible SpanProcessor without a runtime dependency on the SDK.
      class ServiceMappingProcessor
        SCOPES = %w[PG Mysql2 Trilogy Redis Mongo Dalli LMDB].map { |name| "OpenTelemetry::Instrumentation::#{name}" }.freeze

        DYNAMODB_HANDLERS = {
          'OpenTelemetry::Instrumentation::AwsSdk' => 'Aws::Plugins::AwsSdk',
          'aws.dynamodb.client' => 'Aws::Plugins::Telemetry'
        }.freeze

        # SDK 1.13.1 holds a non-reentrant mutex in on_finishing, and on_finish
        # is immutable. Wrap only eligible instances so PG connect and other
        # late attributes are visible before the SDK acquires its finish lock.
        module BeforeFinish
          attr_writer :beacon_service_mapping

          # Resolve immediately before the SDK freezes the span.
          def finish(...)
            @beacon_service_mapping.apply(self) if recording?
            super
          end
        end

        def initialize(mapping)
          @mapping = mapping
        end

        # Attach only to database clients from the supported source gems.
        def on_start(span, _parent_context)
          return unless span.kind == :client

          scope = span.instrumentation_scope.name
          return unless SCOPES.include?(scope) || (DYNAMODB_HANDLERS.key?(scope) && dynamodb?(scope, span.attributes))

          span.extend(BeforeFinish).beacon_service_mapping = self
        end

        # Never interrupt SDK finalization for an incompatible attribute encoding.
        def apply(span)
          attrs = span.attributes || {}
          system = ServiceMapping.system_name(attrs)
          scope = span.instrumentation_scope.name
          return if DYNAMODB_HANDLERS.key?(scope) && (system != 'aws.dynamodb' || !dynamodb?(scope, attrs))

          component = @mapping[system]
          span.set_attribute('db.system.alias', component) if component
        rescue StandardError
          nil
        end

        # Export is handled by the existing processors.
        def on_finish(_span); end

        # This processor has no pending work.
        def force_flush(timeout: nil)
          OpenTelemetry::SDK::Trace::Export::SUCCESS
        end

        alias shutdown force_flush

        private

        # The legacy AWS scope is shared by all services, including S3.
        def dynamodb?(scope, attrs)
          attrs && attrs['rpc.service'] == 'DynamoDB' && attrs['rpc.system'] == 'aws-api' &&
            attrs['code.namespace'] == DYNAMODB_HANDLERS.fetch(scope)
        end
      end
    end
  end
end
