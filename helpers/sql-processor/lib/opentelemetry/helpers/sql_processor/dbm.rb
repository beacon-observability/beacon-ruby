# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require_relative 'dbm_boundary'

module OpenTelemetry
  module Helpers
    module SqlProcessor
      # Cached Beacon settings and SQLCommenter wire format.
      class DBM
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
        DYNAMIC = %w[postgresql mysql mariadb].freeze
        TRACEPARENT = /\A00-(?!0{32}-)[0-9a-f]{32}-(?!0{16}-)[0-9a-f]{16}-0[01]\z/

        attr_reader :mode, :append

        # Read configuration once when installing the first SQL driver.
        def self.current
          @current ||= begin
            provider = OpenTelemetry.tracer_provider
            resource = provider.resource.attribute_enumerator.to_h if provider.respond_to?(:resource)
            new(ENV, resource: resource || {})
          end
        end

        def initialize(env, properties: {}, logger: OpenTelemetry.logger, resource: {})
          mode = value(properties['beacon.dbm.propagation.mode']) || value(env['BEACON_DBM_PROPAGATION_MODE'])
          append = value(properties['beacon.dbm.always-append-sql-comment']) || value(env['BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT'])
          @explicit = !mode.nil?
          @mode = setting(mode, %w[disabled service full], logger, 'BEACON_DBM_PROPAGATION_MODE')
          @append = setting(append, %w[false true], logger, 'BEACON_DBM_ALWAYS_APPEND_SQL_COMMENT') == 'true'
          @environment = pair('deployment.environment.name', value(resource['deployment.environment.name']) || resource['deployment.environment'])
          @service = pair('service.name', resource['service.name'])
          @version = pair('service.version', resource['service.version'])
        end

        # Explicit disablement also supersedes upstream propagators.
        def explicit?
          @explicit
        end

        # @return [Boolean] whether to enable the driver rewrite path
        def enabled?
          mode != 'disabled'
        end

        # Both drivers expose the handshake version without a server round trip.
        def inject_mysql(client, sql, attributes, span = nil, parent = nil)
          attributes = attributes.merge('db.system.name' => 'mariadb') if system_name(attributes) == 'mysql' && client.server_info[:version].include?('MariaDB')
          inject(sql, attributes, span, parent, prepared: span.nil?)
        rescue StandardError
          sql
        end

        # A no-op tracer may reuse the parent's context instead of creating a database span.
        def inject(sql, attributes, span, parent, prepared: false)
          context = span&.context
          if mode == 'full' && !prepared && context&.valid? && context.span_id != parent.span_id
            flags = context.trace_flags.sampled? ? '01' : '00'
            traceparent = "00-#{context.hex_trace_id}-#{context.hex_span_id}-#{flags}"
          end
          rewrite(sql, attributes, prepared: prepared, traceparent: traceparent)
        rescue StandardError
          sql
        end

        # Only synchronous CLIENT operations (or static propagation without a span) qualify.
        def rewrite(sql, attributes, prepared: false, traceparent: nil, operation: nil)
          return sql if operation && !operation.fetch('supported')

          kind = operation ? operation['span_kind'] : 'CLIENT'
          return sql unless enabled? && (kind.nil? || kind == 'CLIENT') && sql.is_a?(String)

          system = system_name(attributes)
          return sql unless system

          position = DBMBoundary.new(sql, system).position(append, prepared)
          return sql unless position

          marker = comment(attributes, prepared || kind.nil? ? nil : traceparent, system)
          before = sql.byteslice(0, position)
          after = sql.byteslice(position..)
          separator = before.empty? || before.end_with?(' ', "\t", "\r", "\n", "\v", "\f") ? '' : ' '
          suffix = after.empty? || after.start_with?(';') ? '' : ' '
          "#{before}#{separator}#{marker}#{suffix}#{after}"
        end

        # Serialize only contract keys, in wire order.
        def comment(attrs, traceparent, system = system_name(attrs))
          pairs = [
            pair('db.namespace', value(attrs['db.namespace']) || attrs['db.name']),
            pair('db.system.alias', attrs['db.system.alias']),
            pair('db.system.name', system),
            @environment,
            pair('server.address', value(attrs['server.address']) || attrs['net.peer.name']),
            @service, @version
          ].compact
          pairs << "traceparent='#{traceparent}'" if mode == 'full' && DYNAMIC.include?(system) && TRACEPARENT.match?(traceparent)
          pairs.empty? ? '' : "/*#{pairs.join(',')}*/"
        end

        private

        def system_name(attrs)
          name = value(attrs['db.system.name']) || value(attrs['db.system'])
          return unless name

          name = name.downcase(:ascii)
          SYSTEM_ALIASES.fetch(name, name)
        end

        def setting(raw, allowed, logger, name)
          return allowed.first unless raw

          parsed = raw.downcase(:ascii)
          return parsed if allowed.include?(parsed)

          logger.warn("Invalid #{name}, using #{allowed.first}")
          allowed.first
        end

        def value(raw)
          return unless raw.is_a?(String)

          trimmed = raw.sub(/\A\s+/, '').sub(/\s+\z/, '')
          trimmed unless trimmed.empty?
        end

        def pair(key, raw)
          return unless value(raw)

          encoded = raw.encode(Encoding::UTF_8).b.gsub(/[^a-zA-Z0-9._~-]/) { |byte| format('%%%02X', byte.ord) }
          "#{key}='#{encoded}'"
        end
      end
    end
  end
end
