# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'json'
require 'pg'
require 'redis'
require 'opentelemetry/sdk'
require 'opentelemetry-instrumentation-pg'
require 'opentelemetry-instrumentation-redis'
require 'opentelemetry-helpers-sql-processor'

# Model an application endpoint rule independently of the component mapping.
class PeerRule < OpenTelemetry::SDK::Trace::SpanProcessor
  # Resolve just one of the two loopback host names.
  def on_start(span, _parent_context)
    span['peer.service'] = 'billing-db' if span.attributes&.fetch('net.peer.name', nil) == 'localhost'
  end
end

# Repeat identical trace and span IDs across isolated startup configurations.
class TestIds
  def initialize
    @random = Random.new(42)
  end

  # @return [String] binary trace ID
  def generate_trace_id
    @random.bytes(16)
  end

  # @return [String] binary span ID
  def generate_span_id
    @random.bytes(8)
  end
end

exporter = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry::SDK.configure do |config|
  config.logger = Logger.new($stderr)
  config.service_name = 'mapping-smoke'
  config.resource = OpenTelemetry::SDK::Resources::Resource.create('process.pid' => 42)
  config.id_generator = TestIds.new
  config.add_span_processor(PeerRule.new)
  config.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
  config.use('OpenTelemetry::Instrumentation::PG', db_statement: :include) unless ARGV.include?('redis-only')
  config.use('OpenTelemetry::Instrumentation::Redis')
end
OpenTelemetry::Helpers::SqlProcessor::ServiceMapping.install if ARGV.include?('redis-only')

queries = []
OpenTelemetry.tracer_provider.tracer('mapping-smoke').in_span('request') do
  unless ARGV.include?('redis-only')
    begin
      PG.connect(host: '127.0.0.1', port: ENV.fetch('TEST_POSTGRES_PORT'), user: 'postgres',
                 password: ENV.fetch('TEST_POSTGRES_PASSWORD'), dbname: 'missing_mapping_test_database') do
        raise 'expected the test database to be absent'
      end
    rescue PG::ConnectionBad
      # Failed connections never reach PG's late connection attribute writer.
    end
  end

  %w[localhost 127.0.0.1].each do |host|
    unless ARGV.include?('redis-only')
      PG.connect(host: host, port: ENV.fetch('TEST_POSTGRES_PORT'), user: 'postgres', password: ENV.fetch('TEST_POSTGRES_PASSWORD')) do |pg|
        queries << pg.exec('SELECT current_query()').first.values.first
      end
    end
    redis = Redis.new(host: host, port: ENV.fetch('TEST_REDIS_PORT'))
    raise 'PING failed' unless redis.ping == 'PONG'

    redis.close
  end
end

spans = exporter.finished_spans.map do |span|
  raise 'resource changed' unless span.resource.equal?(OpenTelemetry.tracer_provider.resource)

  { name: span.name, kind: span.kind, status: span.status.code, attributes: span.attributes, resource: span.resource.attribute_enumerator.to_h,
    scope: span.instrumentation_scope.name, version: span.instrumentation_scope.version,
    trace: span.hex_trace_id, id: span.hex_span_id, parent: span.hex_parent_span_id, sampled: span.trace_flags.sampled?, state: span.tracestate.to_s }
end
puts JSON.generate(spans: spans, queries: queries)
